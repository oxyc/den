import DenKit
import SwiftUI

extension DetailView {
    /// The one effective numeric-or-legacy answer resolved for this page. nil is deliberately fail-closed UI:
    /// actions remain unavailable while the answer is pending or after its profile generation is invalidated.
    func policyBlocks(_ detail: MediaDetail) -> Bool? {
        currentPolicyDecision(for: detail)?.blocked
    }

    func currentPolicyDecision(for detail: MediaDetail) -> ProfilePolicyDecision? {
        guard let policyDecision, policyDecision.subject == detail.identifier, policyDecision.isCurrent else {
            return nil
        }
        return policyDecision
    }

    func refreshPolicyDecision(for id: MediaIdentifier) async {
        let decision = await app.contentPolicyDecision(id)
        decision.commit {
            policyDecision = decision
            policyRevision &+= 1
        }
    }

    /// The quiet line that says why Play isn't there.
    func parentalBlockedNote() -> some View {
        Label("Blocked by parental controls", systemImage: "lock.fill")
            .font(.callout).foregroundStyle(.secondary)
            .accessibilityIdentifier("detail_parental_blocked")
    }

    /// The actions row's first slot: Play, or, while the policy blocks this title for a Kid, the Owner PIN that
    /// allows it.
    @ViewBuilder
    func playOrUnlock(_ bundle: DetailBundle, noStreams: Bool, isSeries: Bool) -> some View {
        if policyBlocks(bundle.detail) == true {
            if app.offersOwnerTitleApproval { parentalUnlock(bundle.detail) }
        } else if policyBlocks(bundle.detail) == false {
            primaryButton(bundle, noStreams: noStreams, isSeries: isSeries)
        } else {
            ProgressView().accessibilityLabel("Checking age limit")
        }
    }

    /// The Owner PIN field and Allow: a correct PIN writes an Owner approval of this title for the active Kid, the
    /// same approval every device honours (`AppModel.approveBlockedTitle`).
    @ViewBuilder
    func parentalUnlock(_ detail: MediaDetail) -> some View {
        SecureInputRow(prompt: "Owner PIN", text: $unlockPIN)
            .frame(width: 320)
            .accessibilityIdentifier("detail_unlock_pin")
        Button {
            let pin = unlockPIN
            unlockPIN = ""
            Task {
                switch await app.approveBlockedTitle(detail.identifier, pin: pin) {
                case .approved: await refreshPolicyDecision(for: detail.identifier)
                case .incorrectPIN: notice = String(localized: "Wrong PIN.")
                case .failed:
                    notice = String(localized: "Couldn’t allow this title. Check your connection and try again.")
                }
            }
        } label: {
            Label("Allow", systemImage: "lock.open")
        }
        .accessibilityIdentifier("detail_unlock")
    }

    /// Direct-URL trailer plays INLINE (App-Store-safe); else hand off to the YouTube app. One retained policy
    /// decision protects resolution, inline presentation and the external handoff alike.
    func playTrailer(_ bundle: DetailBundle, decision retained: ProfilePolicyDecision? = nil) async {
        guard let decision = retained ?? currentPolicyDecision(for: bundle.detail), decision.allows,
              decision.subject == bundle.detail.identifier else {
            notice = String(localized: "This trailer is blocked by the active profile’s age limit.")
            return
        }
        let answer = await app.trailers.answer(bundle.detail.identifier, tmdbKey: bundle.trailerKey)
        guard decision.isCurrent else { return }
        let resolved = answer.trailer
        trailerResolved = resolved
        switch resolved {
        case .inline(let urls):
            DenLog.shared.info(.player, "trailer INLINE for \(bundle.detail.title): \(urls.count) candidate(s)")
            presentInlineTrailer(urls, youtubeFallback: answer.youtubeFallback, decision: decision)
        case .youtube(let key):
            DenLog.shared.info(.player, "trailer YOUTUBE for \(bundle.detail.title): \(key)")
            guard let url = YouTube.watchURL(key: key) else { return }
            switch await ProfileExternalURL.open(url, decision: decision) {
            case .opened:
                DenLog.shared.info(.player, "trailer handed off to YouTube: \(key)")
                trailerFailed = false
            case .failed:
                notice = String(localized: "Couldn’t open the trailer. Choose Retry trailer to try again.")
                trailerFailed = true
            case .stale:
                return
            }
        case .none:
            DenLog.shared.warning(.player, "trailer NONE for \(bundle.detail.title) — no addon meta + no TMDB key")
            notice = String(localized: "No trailer available for this title.")
        case .unreachable:
            DenLog.shared.warning(.player, "trailer UNREACHABLE for \(bundle.detail.title) — discovery incomplete")
            notice = String(localized: "Couldn’t load the trailer. Choose Retry trailer to try again.")
        }
    }

    private func presentInlineTrailer(_ urls: [URL], youtubeFallback: String?,
                                      decision: ProfilePolicyDecision) {
        // The ambient player this replaces (Play on a title with no source) would otherwise keep its item.
        trailerPlayer?.teardown()
        let player = TrailerPlayerModel(candidates: urls, startAt: 0)
        installTrailer(player, youtubeFallback: youtubeFallback, decision: decision)
        guard trailerPlayer === player, !player.failed else { return }
        player.expand { trailerExpanded = false }
        trailerExpanded = true
    }

    /// The page's ambient trailer, under the player-cover rule: one built while the player is already up waits for the
    /// player to go before it plays.
    func installTrailer(_ player: TrailerPlayerModel, youtubeFallback: String? = nil,
                        decision: ProfilePolicyDecision? = nil) {
        BillboardBackgroundWork.apply(allowed: backgroundWorkAllowed, to: player)
        trailerPlayer = player
        player.onExhausted = { [weak player] in
            guard let player, trailerPlayer === player, decision?.isCurrent != false else { return }
            // A failed fullscreen must not remain as a black cover. With an external fallback, discard the failed
            // wrapper so the ordinary Trailer action becomes the current YouTube handoff; without one, retain its
            // `.failed` state so the action truthfully becomes Retry.
            trailerExpanded = false
            guard let youtubeFallback else { return }
            player.teardown()
            trailerPlayer = nil
            setTrailerResolved(.youtube(youtubeFallback))
        }
    }

    func setTrailerResolved(_ resolved: ResolvedTrailer?) {
        if trailerResolved != resolved { trailerResolved = resolved }
    }

    /// Resolve up front regardless of Autoplay so the action has an honest state. Only instantiate AVFoundation
    /// when ambient playback is allowed; the exact policy fence is checked again after the shared lookup.
    func resolveAmbientTrailer(_ bundle: DetailBundle, decision: ProfilePolicyDecision) async {
        let answer = await app.trailers.answer(bundle.detail.identifier, tmdbKey: bundle.trailerKey)
        guard decision.isCurrent else { return }
        setTrailerResolved(answer.trailer)
        guard app.preferences.autoplayTrailers, !reduceMotion,
              case .inline(let urls) = answer.trailer, !urls.isEmpty else { return }
        installTrailer(
            TrailerPlayerModel(candidates: urls, startAt: 10),
            youtubeFallback: answer.youtubeFallback, decision: decision
        )
    }

    /// Retry after a discovery, delivery or hand-off failure: retire the failed player, forget the remembered
    /// answer so the capability is re-resolved, then run the explicit Trailer path once.
    func retryTrailer(_ bundle: DetailBundle) async {
        busy = "trailer"
        defer { busy = nil }
        trailerPlayer?.teardown()
        trailerPlayer = nil
        trailerFailed = false
        trailerResolved = nil
        await app.trailers.forget(bundle.detail.identifier)
        await playTrailer(bundle)
    }

    /// The spoken reason a Retry is offered, by bounded category. Empty when nothing failed.
    func trailerFailureHint(_ state: TrailerSurfaceState) -> String {
        guard case .failed(let failure) = state else { return "" }
        switch failure {
        case .discovery: return String(localized: "The trailer couldn’t be loaded.")
        case .delivery: return String(localized: "The trailer couldn’t be played.")
        case .handoff: return String(localized: "The trailer couldn’t be opened.")
        }
    }
}
