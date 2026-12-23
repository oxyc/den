import DenKit
import SwiftUI

enum NaturalNextEpisodeRecovery: Equatable {
    case lookupFailed
    case noSources(season: Int, episode: Int)

    init?(_ outcome: BingeCoordinator.NextUp) {
        switch outcome {
        case .lookupFailed: self = .lookupFailed
        case .noSources(let season, let episode): self = .noSources(season: season, episode: episode)
        case .ready, .finale, .unaired: return nil
        }
    }
}

/// The end of an episode, and the "Still watching?" check in front of the next one. tvOS tells the app
/// nothing when the TV switches HDMI input, so a series left running carries on into an empty room. After
/// `BingePlan.shouldAutoAdvance`'s run of unattended episodes (no remote input in between) the next one waits
/// for an answer instead of starting; `Router` holds it and keeps the count.
extension PlayerView {
    /// How long the prompt waits before it stops, leaving the player at the end so the TV's own
    /// screensaver and sleep take over.
    static let stillWatchingTimeout: Duration = .seconds(60)

    /// Natural end of the stream → auto-advance to the prefetched next episode (VX-08) if one is ready,
    /// else leave the player instead of sitting on a black frame. The queued route is presented from
    /// `onDisappear`, once this cover has finished tearing down.
    func handleNaturalEnd() {
        persistProgress(final: true)
        finishPlaybackActivity(completed: true)
        // The ended picture and compact final receipt are sufficient for the decision below. Retire the decoder,
        // source pump and performance recorder before lookup/recovery so neither a prompt nor a slow store holds them.
        model?.stop()
        guard let claim = routeID.flatMap(router.claimPlaybackForNextEpisode) else {
            dismiss()
            return
        }
        if let next = binge?.nextRoute {
            DenLog.shared.info(.player, "natural end: play[\(playTraceID)] automatic next episode, "
                               + "using prefetched route")
            advanceUnattended(to: next, receipt: finalProgressReceipt, claim: claim)
            return
        }
        // The halfway prefetch had nothing in hand. That is not the same as there being no next
        // episode: the prefetch can fail, and on a short episode it can still be resolving when the
        // end arrives. Leaving on that used to end the binge over a lookup that would have answered a
        // second later, so ask now — the same resolve the manual "Next Episode" button makes.
        DenLog.shared.info(.player, "natural end: play[\(playTraceID)] automatic next episode, resolving on demand")
        resolveNaturalNextEpisode(owning: claim)
    }

    private func resolveNaturalNextEpisode(owning claim: Router.PlaybackClaim) {
        let started = nextEpisodeRequest.start(
            resolve: { await binge?.nextUpNow() ?? .finale },
            receive: { outcome in
                guard router.ownsPlayback(claim) else { return }
                resolvingNextEpisode = false
                switch outcome {
                case .ready(let route):
                    advanceUnattended(to: route, receipt: finalProgressReceipt, claim: claim)
                case .lookupFailed:
                    naturalNextEpisodeRecovery = .lookupFailed
                case .noSources(let season, let episode):
                    naturalNextEpisodeRecovery = .noSources(season: season, episode: episode)
                case .finale:
                    // A confirmed finale deliberately returns to the destination beneath the player.
                    dismiss()
                case .unaired:
                    // The next episode is known but cannot play yet; retain the existing dismissal policy.
                    dismiss()
                }
            }
        )
        if started {
            naturalNextEpisodeRecovery = nil
            resolvingNextEpisode = true
        }
    }

    var naturalNextEpisodeRecoveryBinding: Binding<Bool> {
        Binding(
            get: { naturalNextEpisodeRecovery != nil },
            set: { if !$0 { naturalNextEpisodeRecovery = nil } }
        )
    }

    var naturalNextEpisodeRecoveryMessage: String {
        switch naturalNextEpisodeRecovery {
        case .lookupFailed:
            AppLocalization.string("Den couldn’t verify whether another episode follows. Try again.", locale: locale)
        case .noSources(_, let episode):
            AppLocalization.format("No sources for episode %lld", locale: locale, arguments: [Int64(episode)])
        case nil:
            ""
        }
    }

    func retryNaturalNextEpisode() {
        guard let claim = routeID.flatMap(router.claimPlaybackForNextEpisode) else { return }
        resolveNaturalNextEpisode(owning: claim)
    }

    func openNaturalNextEpisodeSources() {
        guard case .noSources(let season, let episode) = naturalNextEpisodeRecovery,
              let mediaID,
              routeID.flatMap(router.claimPlaybackForNextEpisode) != nil else { return }
        naturalNextEpisodeRecovery = nil
        nextEpisodeRequest.cancel()
        binge?.cancel()
        dismiss()
        router.push(SourcesRoute(identifier: mediaID, season: season, episode: episode))
    }

    func leaveNaturalNextEpisodeRecovery() {
        guard routeID.flatMap(router.claimPlaybackForNextEpisode) != nil else { return }
        naturalNextEpisodeRecovery = nil
        nextEpisodeRequest.cancel()
        binge?.cancel()
        dismiss()
    }

    /// Start the next episode on its own, or hold it behind the prompt once the run without input is long
    /// enough. Both the prefetched and the on-demand route come through here, so neither can skip the check.
    private func advanceUnattended(to next: PlayRoute, receipt: DismissedPlaybackReceipt?,
                                   claim: Router.PlaybackClaim) {
        if router.needsStillWatchingCheck {
            router.askStillWatching(next)
            return
        }
        router.queueAutoAdvance(next, after: receipt, owning: claim)
        dismiss()
    }

    var stillWatchingBinding: Binding<Bool> {
        // Read-only: each button (and Menu, through the cancel role) answers through the router, and the
        // timeout clears it there too, so the alert's own dismissal has nothing left to do.
        Binding(get: { router.stillWatchingNext != nil }, set: { _ in })
    }

    var stillWatchingMessage: String {
        guard let next = router.stillWatchingNext else { return "" }
        let code = next.seasonNumber.flatMap { s in next.episodeNumber.map { "S\(s)E\($0)" } }
        let upNext = [code, next.episodeTitle].compactMap { $0 }.joined(separator: " · ")
        let count = router.consecutiveAutoAdvances
        let lead = AppLocalization.format(
            "The last %lld episodes started on their own.", locale: locale, arguments: [Int64(count)]
        )
        guard !upNext.isEmpty else { return lead }
        return lead + "\n" + AppLocalization.format("Next: %@", locale: locale, arguments: [upNext])
    }

    func continueAfterPrompt() {
        guard let claim = routeID.flatMap(router.claimPlaybackForNextEpisode) else { return }
        router.continueWatching(after: finalProgressReceipt, owning: claim)
        model?.stop()
        dismiss()
    }

    /// Back goes to the title's page, the same way the Info panel's details button does.
    func leaveAfterPrompt() {
        nextEpisodeRequest.cancel()
        router.stopWatching(answered: true)
        binge?.cancel()
        persistProgress(final: true); model?.stop(); dismiss()
        if let mediaID { router.push(mediaID) }
    }

    /// No answer in time: drop the held episode and stay at the end. Nothing more streams, and the next
    /// episode never starts, so it is neither marked nor sent anywhere.
    func stopIfUnanswered() async {
        guard router.stillWatchingNext != nil else { return }
        try? await Task.sleep(for: Self.stillWatchingTimeout)
        guard !Task.isCancelled, router.stillWatchingNext != nil else { return }
        router.stopWatching(answered: false)
        binge?.cancel()
    }
}
