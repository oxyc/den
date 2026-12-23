import DenKit
import Foundation
import Observation

/// Drains the phone's companion pushes into the TV (EPIC-companion-phone / COMP-07). Called on
/// launch + when the app returns to the foreground: it fetches whatever the paired phone queued at
/// den-edge `/inbox` and applies it — addons into `AddonStore`, watchlist adds into `LibraryModel`
/// — then surfaces a brief confirmation. Single-use drain server-side, so applying is idempotent.
@MainActor
@Observable
final class CompanionInbox {
    /// One presentation of an inbox/assistant result. The identity is deliberately fresh even when
    /// the text repeats: SwiftUI's toast task must give every received result its own display window.
    struct Confirmation: Equatable, Identifiable {
        let id = UUID()
        let message: String
    }

    /// The most recent "added from your phone" confirmation, shown as a toast then cleared.
    private(set) var confirmation: Confirmation?
    var lastConfirmation: String? { confirmation?.message }

    private let client: InboxClient
    private let now: () -> Date
    /// Sealed messages already applied, so den-edge handing one over twice gets it applied once.
    private let replay: InboxReplayGuard
    private var isDraining = false

    /// How old a "Play on TV" may be and still play: it's a request for now, and the queue can hold one for a
    /// week while the TV is off. Either side of now, for clocks that disagree.
    static let playFreshness: TimeInterval = 120

    init(client: InboxClient, now: @escaping () -> Date = { Date() }, replay: InboxReplayGuard = InboxReplayGuard()) {
        self.client = client
        self.now = now
        self.replay = replay
    }

    /// Production wiring: the configured den-edge.
    convenience init(http: any HTTPClient) {
        self.init(client: InboxClient(http: http, baseURL: DenEdge.baseURL()))
    }

    /// Drain every linked device's inbox (COMP-09: multiple phones can be linked). `onPlay` resolves
    /// + presents the player for a "Play on TV" push (false → no source); it lives in the caller
    /// (RootView) because it needs the sources provider + router. `blocksPlay` says whether the parental limit
    /// stops the title: nobody at the TV asked for it, so there's no PIN prompt, and the play is refused.
    /// `onDevice` gets a device's inbox key and the name it gave itself. `sealKeys` holds each paired device's
    /// link key, by its inbox key: those links take only sealed messages (den-spec inbox-v1). `playbackOnly` names
    /// this TV's household command queue (inbox-v1 §5), which takes only play and transport; legacy link queues take
    /// neither, so playback authority comes only from the household. `wait` lets den-edge hold the drain until a
    /// message lands (`HeldPoll`). `.changed` when a message arrived; `.unheld` when there was nothing to drain or a
    /// drain was already running; otherwise what the drain was (`InboxClient.poll`).
    @discardableResult
    func drain(keys: [String], sealKeys: [String: Data] = [:], playbackOnly: Set<String> = [],
               addonStore: AddonStore, library: LibraryModel,
               wait: Int? = nil,
               canApply: @escaping () -> Bool = { true },
               allowsPlayback: @escaping () -> Bool = { true },
               onBlockedPlay: @escaping (PlayPush) -> Void = { _ in },
               allowsHouseholdKeys: @escaping () -> Bool = { false },
               onPlay: @escaping (PlayPush) async -> Bool = { _ in false },
               onTransport: @escaping (PlaybackTransportPush) -> Bool = { _ in false },
               blocksPlay: @escaping (PlayPush) async -> Bool = { _ in false },
               results: PlayResults? = nil,
               onTMDBKey: @escaping (String) -> Void = { _ in },
               onAPIKey: @escaping (_ service: String, _ key: String) -> Void = { _, _ in },
               onDevice: @escaping (_ inboxKey: String, _ name: String, _ deviceID: String?) -> Void = { _, _, _ in })
        async -> HeldPoll.Outcome {
        let live = keys.filter { !$0.isEmpty }
        guard !live.isEmpty, !isDraining else { return .unheld }
        isDraining = true
        defer { isDraining = false }

        let targets = DrainTargets(addonStore: addonStore, library: library)
        let handlers = DrainHandlers(canApply: canApply, allowsPlayback: allowsPlayback, onBlockedPlay: onBlockedPlay,
                                     allowsHouseholdKeys: allowsHouseholdKeys, onPlay: onPlay,
                                     onTransport: onTransport,
                                     blocksPlay: blocksPlay, onTMDBKey: onTMDBKey, onAPIKey: onAPIKey,
                                     onDevice: onDevice, results: results)
        var outcome = DrainOutcome()
        // Every device's inbox in one request (a drain per device against an older den-edge); then apply
        // serially — order across devices doesn't matter, every apply is idempotent.
        let links = live.map { InboxLink(inboxKey: $0, sealKey: sealKeys[$0].map(Pairing.linkEncryptionKey)) }
        let (queues, drained) = await client.poll(links: links, replay: replay, now: now(), wait: wait)
        outcome.newestPlay = newestFreshPlay(in: zip(live, queues).filter { playbackOnly.contains($0.0) }.flatMap(\.1))
        for (key, messages) in zip(live, queues) {
            for message in messages {
                guard canApply(), !Task.isCancelled else { return .cancelled }
                if playbackOnly.contains(key) {
                    switch message {
                    case .play, .transport: break
                    default:
                        DenLog.shared.notice(.pairing, "inbox: dropped a non-playback message on the household queue")
                        continue
                    }
                } else {
                    switch message {
                    case .play, .transport:
                        DenLog.shared.notice(.pairing, "inbox: dropped a playback message on a legacy link queue")
                        continue
                    default: break
                    }
                }
                await apply(message, from: key, to: &outcome, targets: targets, handlers: handlers)
            }
        }
        guard canApply(), !Task.isCancelled else { return .cancelled }
        announceIfPresent(confirmation(for: outcome))
        return drained
    }

    /// The stores a drain writes into (bundled so `apply` stays within the parameter budget).
    private struct DrainTargets {
        let addonStore: AddonStore
        let library: LibraryModel
    }

    /// The caller's side-effect handlers (play / TMDB key / other API keys / device names) — bundled likewise.
    private struct DrainHandlers {
        let canApply: () -> Bool
        let allowsPlayback: () -> Bool
        let onBlockedPlay: (PlayPush) -> Void
        /// False while a restricted profile is active: API keys are household credentials, so a push that would
        /// replace one is refused rather than applied under Kid or Visitor.
        let allowsHouseholdKeys: () -> Bool
        let onPlay: (PlayPush) async -> Bool
        let onTransport: (PlaybackTransportPush) -> Bool
        let blocksPlay: (PlayPush) async -> Bool
        let onTMDBKey: (String) -> Void
        let onAPIKey: (String, String) -> Void
        let onDevice: (String, String, String?) -> Void
        /// Where a play reports what became of it (den-spec play-results-v1); nil sends none.
        let results: PlayResults?
    }

    /// Accumulated across a drain: the human-readable names added, whether the TMDB key was set, and a
    /// pending play toast (which outranks the rest — a play result is the actionable confirmation).
    private struct DrainOutcome {
        var added: [String] = []
        var offered: [String] = []
        var keyUpdated = false
        var keysRefused = false
        var playToast: String?
        /// The newest fresh play this drain brought; a fresh play before it is replaced without starting.
        var newestPlay: PlayPush?
    }

    private func isFresh(_ sentAt: Date?) -> Bool {
        guard let sentAt else { return false }
        return abs(sentAt.timeIntervalSince(now())) <= Self.playFreshness
    }

    /// The newest fresh play of the household queue wins the TV: each fresh one before it is replaced unstarted.
    private func newestFreshPlay(in messages: [CompanionMessage]) -> PlayPush? {
        messages.compactMap { message -> PlayPush? in
            guard case .play(let push) = message, isFresh(push.sentAt) else { return nil }
            return push
        }.last
    }

    /// Apply one companion message from the device with inbox `key`: install the addon / add to the watchlist /
    /// start playback / set the key / name the device, recording what happened in `outcome` for the closing
    /// confirmation.
    private func apply(_ message: CompanionMessage, from key: String, to outcome: inout DrainOutcome,
                       targets: DrainTargets, handlers: DrainHandlers) async {
        guard handlers.canApply(), !Task.isCancelled else { return }
        switch message {
        case .addon(let url):
            // Offered, not installed: it waits for approval on this TV (see `AddonStore`).
            if targets.addonStore.offer(url) { outcome.offered.append(url.host ?? "plugin") }
        case .watchlist(let push):
            await targets.library.addToWatchlist(mediaItem(from: push))
            guard handlers.canApply(), !Task.isCancelled else { return }
            outcome.added.append(push.title)
        case .play(let push):
            await applyPlay(push, to: &outcome, handlers: handlers)
        case .transport(let push):
            applyTransport(push, handlers: handlers)
        case .tmdbKey(let key):
            applyHouseholdKey(to: &outcome, handlers) { handlers.onTMDBKey(key) }
        case .apiKey(let service, let apiKey):
            applyHouseholdKey(to: &outcome, handlers) { handlers.onAPIKey(service, apiKey) }
        case .device(let name, let deviceID):
            handlers.onDevice(key, name, deviceID)   // no toast: it's housekeeping, not something the user did
        }
    }

    /// Replaces a household key through `store` when the active profile may; otherwise records the refusal for the
    /// closing toast.
    private func applyHouseholdKey(to outcome: inout DrainOutcome, _ handlers: DrainHandlers, store: () -> Void) {
        guard handlers.allowsHouseholdKeys() else {
            DenLog.shared.notice(.pairing, "companion: refused a key push — household credentials need the Owner profile")
            outcome.keysRefused = true
            return
        }
        store()
        outcome.keyUpdated = true
    }

    private func applyPlay(_ push: PlayPush, to outcome: inout DrainOutcome, handlers: DrainHandlers) async {
        // What this request reports back to its sender (den-spec play-results-v1); nil when nothing reads results.
        let report = handlers.results?.reporter(for: push.requestID)
        guard handlers.allowsPlayback() else {
            if handlers.canApply() { report?.failed(.notAllowed) }
            return
        }
        // A play that waited in the queue — sent while the TV was off, or replayed — never starts on its own
        // later (issue #8, N4). One with no time is from a page too old to say, and is treated the same.
        guard isFresh(push.sentAt) else {
            DenLog.shared.info(.pairing, "companion: ignored a stale Play on TV")
            outcome.playToast = "Ignored an old “Play on TV” for “\(push.title)”"
            report?.failed(.expired)
            return
        }
        // A newer fresh play in the same drain is the one the TV starts; this one is replaced before it began.
        if let newest = outcome.newestPlay, newest != push {
            DenLog.shared.info(.pairing, "companion: a newer Play on TV in the same drain replaced this one")
            report?.failed(.superseded)
            return
        }
        await startPlay(push, reporting: report, to: &outcome, handlers: handlers)
    }

    /// A fresh play nothing replaced: the parental check, then the play path, reporting what became of it.
    private func startPlay(_ push: PlayPush, reporting report: PlayResultReporter?, to outcome: inout DrainOutcome,
                           handlers: DrainHandlers) async {
        let blocked = await handlers.blocksPlay(push)
        guard handlers.canApply(), !Task.isCancelled else { return }
        guard handlers.allowsPlayback() else { report?.failed(.notAllowed); return }
        if blocked {
            handlers.onBlockedPlay(push)
            DenLog.shared.notice(.pairing, "companion: refused Play on TV — over the parental limit")
            outcome.playToast = "“\(push.title)” can't play under this TV's parental limit. Unlock it on the TV to play."
            report?.failed(.notAllowed)
            return
        }
        outcome.playToast = "Starting “\(push.title)” on your TV…"
        guard handlers.canApply(), !Task.isCancelled else { return }
        report?.preparing()
        let played = await handlers.onPlay(push)
        guard handlers.canApply(), !Task.isCancelled else { return }
        guard handlers.allowsPlayback() else { outcome.playToast = nil; report?.failed(.notAllowed); return }
        if !played {
            outcome.playToast = "No playable source for “\(push.title)”"
            report?.failed(.noSource)
        }
    }

    private func applyTransport(_ push: PlaybackTransportPush, handlers: DrainHandlers) {
        guard handlers.allowsPlayback() else { return }
        guard let sentAt = push.sentAt, abs(sentAt.timeIntervalSince(now())) <= Self.playFreshness else {
            DenLog.shared.info(.pairing, "companion: ignored a stale playback control")
            return
        }
        guard handlers.onTransport(push) else {
            DenLog.shared.info(.pairing, "companion: ignored playback control for an inactive title")
            return
        }
        DenLog.shared.info(.pairing, "companion: applied remote playback control \(push.action.rawValue)")
    }

    /// The single toast for a drain. Play wins (its failure is actionable); otherwise compose the adds + key
    /// so "Sync to TV" (key + addons in one drain) confirms both instead of one hiding the other. nil ⇒ nothing
    /// applied, so the prior confirmation stands.
    private func confirmation(for outcome: DrainOutcome) -> String? {
        if let playToast = outcome.playToast {
            return playToast
        } else if !outcome.offered.isEmpty {
            let plugins = outcome.offered.count == 1 ? "“\(outcome.offered[0])”" : "\(outcome.offered.count) plugins"
            return "\(plugins) from your phone is waiting for your approval in Settings › Plugins"
        } else if outcome.added.isEmpty, outcome.keyUpdated {
            return "Keys synced from your phone"
        } else if !outcome.added.isEmpty {
            let items = outcome.added.count == 1 ? "“\(outcome.added[0])”" : "\(outcome.added.count) items"
            return "Added \(items)\(outcome.keyUpdated ? " + your keys" : "") from your phone"
        } else if outcome.keysRefused {
            return "Keys from your phone were not applied. Switch to the Owner profile and send them again."
        }
        return nil
    }

    /// Clear only the presentation whose timer expired. A superseded task may resume after cancellation;
    /// its identity can never erase the replacement notice.
    func clearConfirmation(ownedBy id: Confirmation.ID) {
        guard confirmation?.id == id else { return }
        confirmation = nil
    }

    /// Show `message` in the same toast a companion push uses (an assistant's applied request).
    func announce(_ message: String) { confirmation = Confirmation(message: message) }

    private func announceIfPresent(_ message: String?) {
        guard let message else { return }
        announce(message)
    }

    /// Seed a `MediaItem` from the push's display fields (no TMDB re-fetch needed to add it).
    private func mediaItem(from push: WatchlistPush) -> MediaItem {
        var releaseDate: Date?
        if let year = push.year {
            releaseDate = Calendar(identifier: .gregorian)
                .date(from: DateComponents(year: year, month: 1, day: 1))
        }
        return MediaItem(identifier: push.identifier, title: push.title, overview: "",
                         posterPath: push.posterPath, backdropPath: nil, voteAverage: 0, releaseDate: releaseDate)
    }
}
