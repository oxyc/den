@preconcurrency import ActivityKit
import DenKit
import DenLibraryClient
import Foundation
import MediaPlayer
import UIKit
// System command adapters live together so their authority transitions remain auditable.
// swiftlint:disable file_length

@MainActor
final class MobileAppRuntime {
    static let shared = MobileAppRuntime()
    private let initialState: MobileAppState?
    private(set) var hasMaterializedState = false
    lazy var state: MobileAppState = {
        hasMaterializedState = true
        let state = initialState ?? MobileAppState()
        state.onCommandSearchAuthorityWillChange = { [weak commandSearches] in
            commandSearches?.invalidateAll()
        }
        return state
    }()
    private var pendingURL: URL?
    private let commandSearches = MobileCommandSearchOwner()
#if DEBUG
    var commandDidResolve: (() async -> Void)?
    var commandSearchWaiterCount: Int { commandSearches.inFlightWaiterCount }
    func onCommandSearchCompletion(_ callback: (() async -> Void)?) { commandSearches.flightDidComplete = callback }
#endif
    init(state: MobileAppState? = nil) {
        initialState = state
        let mayMaterializeState = state != nil || !TestRunEdgeGuard.isTestRun(
            arguments: ProcessInfo.processInfo.arguments, environment: ProcessInfo.processInfo.environment
        )
        DenSystemCommandCenter.handler = { [weak self] command in
            guard mayMaterializeState else { return false }
            return await self?.perform(command) ?? false
        }
    }

    private func perform(_ command: DenSystemCommand) async -> Bool {
        if !state.didStart { await state.start() }
        guard let session = state.pairedLibrarySession, let library = session.library,
              session.status == .ready, !Task.isCancelled else { return false }
        let commandContext = MobileCommandContext(state: state, session: session, library: library)
        let isCurrent = commandContext.isCurrent
        guard isCurrent() else { return false }
        switch command {
        case .openRemote:
            route(URL(string: "den://remote")!)
            return session.remotePlayback != nil
        case .search(let query):
            openSearch(query)
            return true
        case .addToWatchlist(let title):
            return await addToWatchlist(title, library: library, context: commandContext)
        case .playTitle(let title, let target):
            return await playTitle(title, target: target, session: session, library: library, context: commandContext)
        case .setRemotePlayback, .skipRemoteBackward, .skipRemoteForward:
            return await performTransport(command, session: session, library: library, isCurrent: isCurrent)
        }
    }

    private func addToWatchlist(_ title: String, library: LibraryModel, context: MobileCommandContext) async -> Bool {
        let item = await resolve(title, library: library, context: context)
        guard context.isCurrent() else { return false }
        guard let item else { openSearch(title); return false }
#if DEBUG
        await commandDidResolve?()
#endif
        guard context.isCurrent(), let presentation = library.presentationLease(for: item.identifier) else {
            return false
        }
        let saved = await library.setWatchlist(
            item, listed: true, whilePresenting: presentation
        )
        guard context.isCurrent() else { return false }
        openSearch(title)
        return saved
    }

    private func playTitle(_ title: String, target requestedTarget: String?, session: PairedLibrarySession,
                           library: LibraryModel, context: MobileCommandContext) async -> Bool {
        let item = await resolve(title, library: library, context: context)
        guard context.isCurrent() else { return false }
        guard let item, item.mediaType == .movie else { openSearch(title); return false }
        let targets = session.playTargets
        let target = requestedTarget.flatMap { requested in
            targets.first { ($0.name ?? "").localizedCaseInsensitiveContains(requested) }
        } ?? (targets.count == 1 ? targets.first : nil)
        guard let target, let presentation = library.presentationLease(for: item.identifier) else {
            openSearch(title)
            return false
        }
        let result = await session.sendPlay(
            PlayPush(tmdbId: item.tmdbID.rawValue, mediaType: item.mediaType, title: item.title,
                     season: nil, episode: nil),
            to: target.id, from: library, whilePresenting: presentation
        )
        return context.isCurrent() && result == .sent
    }

    private func performTransport(_ command: DenSystemCommand, session: PairedLibrarySession,
                                  library: LibraryModel, isCurrent: @escaping @MainActor () -> Bool) async -> Bool {
        // A Live Activity intent can wake an app whose visible presentation (and therefore its five-second pull)
        // has been suspended for minutes. Refresh before routing against the exact title/episode receipt, or the
        // retained-receipt guard fails even while the TV is actively writing positions.
        await MobileRemoteActivityCoordinator.shared.wake(state: state, reason: "intent")
        guard isCurrent(), let transport = MobileRemoteTransport(command),
              let currentLibrary = session.library, currentLibrary === library,
              let playback = session.remotePlayback, playback.isControllable(),
              let presentation = library.presentationLease(for: playback.identifier) else { return false }
        let result = await session.sendTransport(transport.action, offsetSeconds: transport.offsetSeconds,
                                                 for: playback, from: currentLibrary,
                                                 whilePresenting: presentation)
        guard isCurrent() else { return false }
        // The card shows the command as pending (no running clock) at once, or the TV as unanswered.
        await MobileRemoteActivityCoordinator.shared.synchronize(state: state)
        guard isCurrent(), result == .sent else { return false }
        // iOS may suspend the app as soon as the intent returns, leaving the card as last written. Wait here, inside
        // the intent's run, for the TV's write (or the deadline), so the card shows the TV's answer.
        await session.transportConfirmed(
            within: .seconds(PairedLibrarySession.RemotePlayback.wakingConfirmation + 2)
        )
        guard isCurrent() else { return false }
        await MobileRemoteActivityCoordinator.shared.synchronize(state: state)
        guard isCurrent() else { return false }
        return session.remotePlayback.map { $0.confirmation == nil } ?? false
    }

    private func resolve(_ title: String, library: LibraryModel, context: MobileCommandContext) async -> MediaItem? {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let access = state.searchAccess(for: library)
        let answers = await commandSearches.results(
            for: title, authority: context.searchAuthority, authorityIsCurrent: context.authorityIsCurrent
        ) { [state] in
            try await state.search(title, scope: .all, access: access, isCurrent: context.authorityIsCurrent)
        }
        guard context.isCurrent() else { return nil }
        let media = answers?.compactMap { result -> MediaItem? in
            if case .media(let item) = result { return item }
            return nil
        } ?? []
        return SpokenTitleMatch.best(title, in: media)
    }

    private func openSearch(_ query: String) {
        if let url = DenContentLink.searchURL(query) { route(url) }
    }

    func route(_ url: URL) {
        pendingURL = url
        NotificationCenter.default.post(name: .denOpenURL, object: url)
    }

    func consumePendingURL() -> URL? {
        defer { pendingURL = nil }
        return pendingURL
    }
}

extension Notification.Name {
    static let denOpenRemote = Notification.Name("fi.oxy.den.openRemote")
    static let denOpenURL = Notification.Name("fi.oxy.den.openURL")
}

/// Mirrors only remote linked-device playback into ActivityKit. Playback hosted by this process is represented by
/// MPNowPlayingInfoCenter instead, so iOS never mistakes a TV remote for local media.
@MainActor
final class MobileRemoteActivityCoordinator {
    static let shared = MobileRemoteActivityCoordinator()
    private var activity: Activity<DenRemotePlaybackAttributes>?
    private var task: Task<Void, Never>?
    /// The last decision written to the device log. The loop runs every five seconds, so a line is written only
    /// when the outcome (or the session facts explaining a skip) changes.
    private var loggedDecision: String?

    func start(state: MobileAppState) {
        guard task == nil else { return }
        // Reattach after a process restart instead of requesting a duplicate for the same playback. An activity
        // the system already ended can no longer be updated, so it must not stand in for a live one.
        let existing = Activity<DenRemotePlaybackAttributes>.activities
        activity = existing.first { MobileRemoteActivityPlan.isLive($0.activityState) }
        DenLog.shared.info(.player, "remote Live Activity: coordinator started (existing=\(existing.count) "
                           + "reattached=\(activity != nil))")
        task = Task { [weak self, weak state] in
            while let self, let state, !Task.isCancelled {
                // Only while in front, where the session keeps the receipt current. Out of it the receipt is as old
                // as the suspension, and every pass then runs through `wake`, which pulls first.
                if UIApplication.shared.applicationState == .active { await self.synchronize(state: state) }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// One pull, then one pass: for each time the app comes to the front or iOS wakes it (background refresh, a Live
    /// Activity or widget intent). Without a personal-team APNs push these are the only updates a backgrounded
    /// activity gets, and a pass must never judge the receipt from before the suspension. Coming to the front, the
    /// session already started that pass when presentation became active (`foreground`), so the wake joins it.
    func wake(state: MobileAppState, reason: String, foreground: Bool = false) async {
        if !state.didStart { await state.start() }
        if foreground {
            await state.pairedLibrarySession?.synchronizeWithForeground()
        } else {
            await state.pairedLibrarySession?.synchronize()
        }
        await synchronize(state: state)
        let playback = state.pairedLibrarySession?.remotePlayback
        DenLog.shared.info(.player, "remote Live Activity woke (\(reason)): "
                           + (playback.map { $0.moving ? "TV playing" : "TV paused" } ?? "no TV receipt")
                           + " activity=\(activity != nil)")
    }

    func synchronize(state: MobileAppState) async {
        // A background refresh or intent can launch the process without `start`; reattach rather than request.
        if activity == nil {
            activity = Activity<DenRemotePlaybackAttributes>.activities.first {
                MobileRemoteActivityPlan.isLive($0.activityState)
            }
        }
        let session = state.pairedLibrarySession
        // A Dynamic Island remote must be backed by the same single, capability-authorized TV receipt as visible
        // transport controls. `remoteActivity` also includes browsers and non-controllable writers.
        let playback = session?.remotePlayback
        let plan = MobileRemoteActivityPlan.decide(
            activitiesEnabled: ActivityAuthorizationInfo().areActivitiesEnabled,
            hasSession: session != nil,
            playbackID: playback.map(playbackID),
            controllable: playback?.isControllable() ?? false,
            current: activity.map { .init(playbackID: $0.attributes.playbackID, state: $0.activityState) }
        )
        switch plan {
        case .skip(let reason):
            note("skipped: \(reason.rawValue)" + (reason == .noReceipt ? " (\(Self.receiptFacts(session)))" : ""))
            if reason != .dismissed, let activity {
                await activity.end(nil, dismissalPolicy: .immediate)
                self.activity = nil
            }
        case .update:
            guard let playback, let activity else { return }
            await activity.update(content(playback, session: session))
        case .request(let id):
            guard let playback else { return }
            if let activity { await activity.end(nil, dismissalPolicy: .immediate) }
            activity = nil
            do {
                activity = try Activity.request(
                    attributes: DenRemotePlaybackAttributes(playbackID: id),
                    content: content(playback, session: session), pushType: nil
                )
                note("requested for \(playback.identifier.mediaType.rawValue) on target \(playback.target.id)")
            } catch {
                note("request failed: \(error.localizedDescription)", warning: true)
            }
        }
    }

    private func note(_ decision: String, warning: Bool = false) {
        guard decision != loggedDecision else { return }
        loggedDecision = decision
        if warning {
            DenLog.shared.warning(.player, "remote Live Activity \(decision)")
        } else {
            DenLog.shared.info(.player, "remote Live Activity \(decision)")
        }
    }

    /// Display-safe session facts that explain why no controllable receipt exists.
    private static func receiptFacts(_ session: PairedLibrarySession?) -> String {
        guard let session else { return "no session" }
        let live = session.remoteActivity.filter { $0.isLive() }.count
        let transport = session.playTargets.filter { ($0.controlVersion ?? 0) >= 1 }.count
        return "status=\(session.status) playTargets=\(session.playTargets.count) transportTargets=\(transport) "
            + "remoteActivity=\(session.remoteActivity.count) live=\(live)"
    }

    private func content(_ playback: PairedLibrarySession.RemotePlayback, session: PairedLibrarySession?)
        -> ActivityContent<DenRemotePlaybackAttributes.ContentState> {
        let language = session?.presentationInterfaceLanguage ?? .english
        let state = contentState(playback, language: language)
        return ActivityContent(state: state, staleDate: MobileRemoteActivityContent.staleDate(for: state, now: .now))
    }

    private func playbackID(_ playback: PairedLibrarySession.RemotePlayback) -> String {
        [playback.target.id, playback.identifier.mediaType.rawValue,
         String(playback.identifier.id.rawValue), playback.season.map(String.init) ?? "-",
         playback.episode.map(String.init) ?? "-"].joined(separator: ":")
    }

    private func contentState(_ playback: PairedLibrarySession.RemotePlayback, language: InterfaceLanguage)
        -> DenRemotePlaybackAttributes.ContentState {
        let duration: Double? = {
            guard let seconds = playback.seconds, let fraction = playback.fraction,
                  fraction > 0.001 else { return nil }
            return seconds / fraction
        }()
        let episode = playback.season.flatMap { season in
            playback.episode.map { "S\(season) · E\($0)" }
        }
        let notices = MobileRemoteActivityContent.notices(
            for: playback.confirmation, locale: Locale(identifier: language.localeIdentifier)
        )
        return .init(
            title: playback.title, episode: episode,
            targetName: MobilePlaybackModel.name(for: playback.target), fraction: playback.fraction,
            elapsedSeconds: playback.seconds, durationSeconds: duration,
            isPlaying: MobileRemoteActivityContent.isPlaying(
                moving: playback.moving, seconds: playback.seconds, confirmation: playback.confirmation
            ),
            observedAt: playback.lastObservedAt, interfaceLanguage: language.rawValue,
            pending: playback.requestedPlaying.flatMap { playing in
                playback.confirmationDeadline.map { .init(playing: playing, until: $0) }
            },
            notice: notices.notice, staleNotice: notices.stale
        )
    }
}

/// What the remote-TV Live Activity shows between the app's updates, which stop while iOS suspends Den.
enum MobileRemoteActivityContent {
    /// The longest a playing card goes without being marked stale, for a title with no known duration or a very long
    /// one.
    static let longestPlayingWindow: TimeInterval = 4 * 60 * 60
    /// The shortest window, so a card is never stale the moment it is written.
    static let shortestWindow: TimeInterval = 60

    /// The TV's last reported transport. Deliberately not `RemotePlayback.isPlaying()`, whose inclusive 75-second
    /// liveness still turns a receipt read after a longer suspension into "paused" while the TV plays on; the card's
    /// own clock advances from `observedAt`, and the control-window rule ends the card once the TV has gone quiet. A
    /// command the TV has not confirmed, or never answered, is never a play.
    static func isPlaying(moving: Bool, seconds: Double?,
                          confirmation: PairedLibrarySession.RemotePlayback.Confirmation?) -> Bool {
        confirmation == nil && moving && seconds != nil
    }

    /// The card's line for a command the TV has not confirmed, and the line it falls back to once stale: the app was
    /// suspended before it could write the TV's answer, so by then the TV has not answered in time.
    static func notices(for confirmation: PairedLibrarySession.RemotePlayback.Confirmation?, locale: Locale)
        -> (notice: String?, stale: String?) {
        let unanswered = MobileLocalization.string("Your TV didn’t respond", locale: locale)
        switch confirmation {
        case nil: return (nil, nil)
        case .awaiting: return (MobileLocalization.string("Waiting for your TV…", locale: locale), unanswered)
        case .waking: return (MobileLocalization.string("Waking your TV…", locale: locale), unanswered)
        case .unanswered: return (unanswered, unanswered)
        }
    }

    /// Pending: when the app stops waiting for the TV, so a card the app could not update says the TV did not answer.
    /// Playing: when the title would end, so the self-advancing clock is trusted until then. Paused: when the receipt
    /// leaves the control window, the point at which the app ends the card.
    static func staleDate(for state: DenRemotePlaybackAttributes.ContentState, now: Date) -> Date {
        if let pending = state.pending { return max(now, pending.until) }
        let earliest = now.addingTimeInterval(shortestWindow)
        guard state.isPlaying else {
            return max(earliest, state.observedAt.addingTimeInterval(RemotePlays.controlRetention))
        }
        let latest = now.addingTimeInterval(longestPlayingWindow)
        guard let ends = state.playbackInterval?.upperBound else { return latest }
        return min(latest, max(earliest, ends))
    }
}

/// The transport a system command sends. Play and Pause come from what the card showed, never from the session's
/// receipt, which can predate the TV's last pause or play when the intent wakes the app.
struct MobileRemoteTransport: Equatable {
    let action: PlaybackTransportPush.Action
    let offsetSeconds: Double?
}

extension MobileRemoteTransport {
    init?(_ command: DenSystemCommand) {
        switch command {
        case .setRemotePlayback(let playing): self.init(action: playing ? .play : .pause, offsetSeconds: nil)
        case .skipRemoteBackward: self.init(action: .skip, offsetSeconds: -10)
        case .skipRemoteForward: self.init(action: .skip, offsetSeconds: 10)
        case .openRemote, .search, .playTitle, .addToWatchlist: return nil
        }
    }
}

/// One coordinator pass's decision for the remote-TV Live Activity, kept free of ActivityKit calls so every branch
/// is unit-testable.
enum MobileRemoteActivityPlan: Equatable {
    enum Skip: String, Equatable {
        case activitiesDisabled = "Live Activities are turned off for Den"
        case noSession = "no paired household session"
        case noReceipt = "no controllable TV playback receipt"
        case staleReceipt = "the TV playback receipt is older than the control window"
        case dismissed = "dismissed on the Lock Screen for this playback"
    }

    struct Current: Equatable {
        let playbackID: String
        let state: ActivityState
    }

    case skip(Skip)
    case update
    case request(playbackID: String)

    static func decide(activitiesEnabled: Bool, hasSession: Bool, playbackID: String?, controllable: Bool,
                       current: Current?) -> Self {
        guard activitiesEnabled else { return .skip(.activitiesDisabled) }
        guard hasSession else { return .skip(.noSession) }
        guard let playbackID else { return .skip(.noReceipt) }
        guard controllable else { return .skip(.staleReceipt) }
        guard let current, current.playbackID == playbackID else { return .request(playbackID: playbackID) }
        // A person who swiped this playback away keeps it away until the TV plays something else.
        if current.state == .dismissed { return .skip(.dismissed) }
        // Updating an ended activity is silently ignored by ActivityKit, so it must be replaced, not updated.
        return isLive(current.state) ? .update : .request(playbackID: playbackID)
    }

    static func isLive(_ state: ActivityState) -> Bool {
        state == .active || state == .stale
    }
}

/// Genuine local iPhone/iPad playback integration: Lock Screen, Control Center, headset controls and CarPlay all
/// operate the player in this process. This is intentionally unrelated to the remote-TV Live Activity.
@MainActor
final class MobileNowPlayingCenter {
    static let shared = MobileNowPlayingCenter()
    private weak var session: MobileNativePlayerSession?
    private var installed = false
    private var publication: MobileNowPlayingPublication?

    func update(session: MobileNativePlayerSession, now: Date = .now) {
        self.session = session
        installCommandsIfNeeded()
        let candidate = MobileNowPlayingPublication(
            sessionID: session.id,
            elapsed: session.progress.time, duration: session.progress.duration,
            isPlaying: session.phase == .playing, at: now
        )
        guard candidate.shouldPublish(after: publication) else { return }
        publication = candidate
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: session.item.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: session.progress.time,
            MPMediaItemPropertyPlaybackDuration: session.progress.duration,
            MPNowPlayingInfoPropertyPlaybackRate: session.phase == .playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
        ]
        if let episode = session.episode {
            info[MPMediaItemPropertyAlbumTitle] = "Season \(episode.season) · Episode \(episode.episode)"
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = session.phase == .playing ? .playing : .paused
    }

    func clear(session: MobileNativePlayerSession) {
        guard self.session === session else { return }
        self.session = nil
        publication = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }

    private func installCommandsIfNeeded() {
        guard !installed else { return }
        installed = true
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { [weak self] _ in self?.setPlaying(true) ?? .commandFailed }
        commands.pauseCommand.addTarget { [weak self] _ in self?.setPlaying(false) ?? .commandFailed }
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let session = self?.session else { return .noSuchContent }
            session.togglePlayback()
            self?.update(session: session)
            return .success
        }
        commands.skipForwardCommand.preferredIntervals = [10]
        commands.skipBackwardCommand.preferredIntervals = [10]
        commands.skipForwardCommand.addTarget { [weak self] _ in self?.seek(by: 10) ?? .commandFailed }
        commands.skipBackwardCommand.addTarget { [weak self] _ in self?.seek(by: -10) ?? .commandFailed }
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let session = self?.session,
                  let event = event as? MPChangePlaybackPositionCommandEvent else { return .noSuchContent }
            session.seek(to: event.positionTime)
            return .success
        }
    }

    private func setPlaying(_ playing: Bool) -> MPRemoteCommandHandlerStatus {
        guard let session else { return .noSuchContent }
        if (session.phase == .playing) != playing { session.togglePlayback() }
        update(session: session)
        return .success
    }

    private func seek(by seconds: Double) -> MPRemoteCommandHandlerStatus {
        guard let session else { return .noSuchContent }
        session.seek(to: session.progress.time + seconds)
        return .success
    }
}

/// MediaPlayer extrapolates a playing clock. Republish only on first install, transport/duration changes, or a
/// real seek; rebuilding its dictionary four times a second was measurable main-thread chrome work.
struct MobileNowPlayingPublication: Equatable {
    let sessionID: UUID
    let elapsed: Double
    let duration: Double
    let isPlaying: Bool
    let at: Date

    func shouldPublish(after previous: Self?, seekTolerance: Double = 2) -> Bool {
        guard let previous else { return true }
        guard sessionID == previous.sessionID,
              isPlaying == previous.isPlaying,
              abs(duration - previous.duration) < 0.5 else { return true }
        let expected = previous.elapsed + (previous.isPlaying ? max(0, at.timeIntervalSince(previous.at)) : 0)
        return abs(elapsed - expected) > seekTolerance
    }
}
