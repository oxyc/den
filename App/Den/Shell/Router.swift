import DenKit
import Foundation
import Observation
import SwiftUI
// swiftlint:disable file_length

/// Drives tab selection + deep links so XCUITests can jump straight to a state
/// without focus-walking (TESTING §1, §6). Supported links:
///   `den://tab/<home|movies|series|search|watchlist|settings>`
///   `den://media/<movie|tv>/<tmdbId>`   → opens detail in the Home tab
/// Selection is a string tag so the Settings gear sits alongside the five `AppTab`s.
@MainActor
@Observable
final class Router { // swiftlint:disable:this type_body_length
    /// Read the live config at every admission; the observed setter below also retires existing playback.
    var permitsContent: @MainActor () -> Bool = { true }
    private var hardUpdateRequired = false
    private(set) var contentGeneration: UInt64 = 0
    var contentAllowed: Bool { !hardUpdateRequired && permitsContent() }

    @discardableResult
    func setHardUpdateRequired(_ required: Bool) -> Bool {
        guard hardUpdateRequired != required else { return false }
        hardUpdateRequired = required
        contentGeneration &+= 1
        if required {
            prepareForProfileSwitch()
        }
        return true
    }

    static let settingsTag = "settings"
    static let profilesTag = "profiles"

    var selection: String = AppTab.home.rawValue {
        didSet {
            if selection != oldValue { settingsPresentationGeneration &+= 1 }
            if selection != Self.settingsTag { cancelPendingSettingsRoute() }
        }
    }
    // Per-tab navigation paths so a UIKit poster cell (V2-30) can push onto the
    // stack that's currently showing.
    var homePath = NavigationPath()
    var moviesPath = NavigationPath()
    var seriesPath = NavigationPath()
    var searchPath = NavigationPath()
    var watchlistPath = NavigationPath()
    var settingsPath = NavigationPath() {
        didSet {
            if !preservesSettingsPresentationGeneration { settingsPresentationGeneration &+= 1 }
        }
    }
    /// Independent identity for the currently presented Settings route. Profile reconciliation may replace the
    /// active session and rebuild the stack without changing this identity, but Menu/back, a tab change, a new
    /// route, or any other navigation mutation always retires work captured by the previous presentation.
    @ObservationIgnored private(set) var settingsPresentationGeneration: UInt64 = 0
    @ObservationIgnored private var preservesSettingsPresentationGeneration = false
    /// The last card a title page was opened from (`push(_: MediaItem)`). Not observed: the page reads it once,
    /// as it appears.
    @ObservationIgnored private var openedCard: MediaItem?
    /// A query pushed by `den://search/<query>` for the Search screen to pick up.
    var pendingSearch: String?
    /// The active player presentation (a fullScreenCover over the tabs), or nil.
    var playRoute: PlayRoute?
    private(set) var dismissedProgressRecoveryPresented = false
    @ObservationIgnored private var dismissedProgressReceipt: DismissedPlaybackReceipt?
    @ObservationIgnored private var finalProgressTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var finalProgressSequences: [UUID: UInt64] = [:]
    @ObservationIgnored private var latestFinalProgressSequence: UInt64 = 0
    @ObservationIgnored private var nextFinalProgressSequence: UInt64 = 0
    @ObservationIgnored private var progressRecoveryGeneration: UInt64 = 0
    /// The exact playback presentation allowed to resolve/continue. `playRoute` can become nil before the cover's
    /// `onDisappear`, so the independent generation is what fences late lookup callbacks from that interval.
    struct PlaybackClaim: Equatable {
        fileprivate let routeID: UUID
        fileprivate let generation: UInt64
    }
    @ObservationIgnored private var playbackClaimGeneration: UInt64 = 0
    @ObservationIgnored private var activePlaybackRouteID: UUID?
    /// Fences a next episode after its receipt is released but while its asynchronous parental decision is pending.
    /// A newer manual intent invalidates that decision before it can publish the abandoned continuation.
    @ObservationIgnored private var nextAdmissionGeneration: UInt64 = 0
    private struct FinalProgressHandoff {
        let source: PlaybackClaim
        let receipt: DismissedPlaybackReceipt
        let next: PlayRoute
        var sourceClosed = false
        var approved = false
    }
    @ObservationIgnored private var finalProgressHandoff: FinalProgressHandoff?
    var dismissedProgressRetryAvailable: Bool { dismissedProgressReceipt?.canRetry == true }
    var dismissedProgressAttemptsInFlight: Int { finalProgressTasks.count } // lifecycle regression visibility
    /// The live player's transport seam; route/content checks below authorize each sealed companion command.
    @ObservationIgnored private var remotePlayback: RemotePlayback?
    private struct RemotePlayback {
        let routeID: UUID, mediaID: MediaIdentifier
        let season: Int?, episode: Int?
        let apply: @MainActor (PlaybackTransportPush) -> Void
    }
    /// The next episode to present once the current player cover finishes dismissing (VX-08 seamless
    /// auto-advance). `fullScreenCover(item:)` won't swap a live presentation, so the player stashes the
    /// prefetched next route here on a natural end and `advanceIfPending()` re-presents after teardown.
    private var pendingNext: PlayRoute?
    /// A manual play asked for while a player was already up, presented by `advanceIfPending()` once that
    /// cover has torn down. Unlike `pendingNext` it doesn't count toward the binge streak.
    private var pendingManual: PlayRoute?
    /// Episodes auto-advanced back-to-back with no remote input; feeds the "Still watching?" check. Reset by
    /// a manual play and by any remote press (`noteRemoteInput`). tvOS reports no HDMI input switch, so input
    /// is the only sign that anyone is still in the room.
    private(set) var consecutiveAutoAdvances = 0
    /// The next episode held behind the "Still watching?" prompt instead of starting on its own. Nil when no
    /// prompt is up. Only `continueWatching()` starts it.
    private(set) var stillWatchingNext: PlayRoute?
    /// Whether the parental limit stops a play of this title. Every play of a title passes it here, so no entry point — an
    /// episode row, the Sources screen, a deep link, Play on TV — can start playback around the limit. nil (tests, previews) checks nothing.
    var parentalGate: (@MainActor (MediaIdentifier) async -> Bool)?
    private(set) var gateCheck: Task<Void, Never>?   // the last parental check started, for tests to await
    /// A play the parental limit stopped, waiting for the PIN (`resumeBlockedPlay`) or Cancel.
    private(set) var blockedPlay: PlayRoute?
    /// A deep link to a title the profile's policy refuses, held with what opening it would do. It is shown as the
    /// same blocked prompt as `blockedPlay` (the Owner PIN's approval on a Kid) instead of being dropped without a word.
    private(set) var blockedOpen: BlockedOpen?

    struct BlockedOpen {
        let id: MediaIdentifier
        let open: @MainActor () -> Void
    }

    /// Hold something the policy stopped - a Play on TV from a linked device, say - behind the same prompt.
    func holdBlockedOpen(_ id: MediaIdentifier, open: @escaping @MainActor () -> Void) {
        guard contentAllowed else { return }
        blockedOpen = BlockedOpen(id: id, open: open)
    }

    /// Open the destination the policy stopped, after the Owner PIN allowed the title.
    func resumeBlockedOpen() {
        guard contentAllowed else { return }
        guard let held = blockedOpen else { return }
        blockedOpen = nil
        held.open()
    }

    func cancelBlockedOpen() {
        blockedOpen = nil
    }
    /// Whether a Kid's sitting has had its episodes (`EpisodeLimit`). Every episode passes it here before it starts,
    /// whoever started it. nil (tests, previews) limits nothing.
    var episodeLimitReached: (@MainActor () -> Bool)?
    /// The episode that limit stopped, behind its message (`EpisodeLimitView`) until that is answered.
    private(set) var limitedPlay: PlayRoute?
    /// Titles whose parental check is running. The check is asynchronous, so a second press of Play meanwhile would
    /// otherwise start a second check and present the player twice.
    private var checking: Set<MediaIdentifier> = []
    /// Invalidates async parental checks when a profile switch clears the visible routing state.
    private var profileGeneration: UInt64 = 0

    func installRemotePlayback(routeID: UUID, mediaID: MediaIdentifier, season: Int?, episode: Int?,
                               apply: @escaping @MainActor (PlaybackTransportPush) -> Void) {
        remotePlayback = RemotePlayback(routeID: routeID, mediaID: mediaID, season: season, episode: episode,
                                        apply: apply)
    }
    func removeRemotePlayback(routeID: UUID) { if remotePlayback?.routeID == routeID { remotePlayback = nil } }

    /// Own a final position independently of the presentation that captured it. Duplicate teardown callbacks share
    /// one receipt attempt; a refusal retains only the compact receipt and publishes recovery from the shell.
    func submitFinalProgress(_ receipt: DismissedPlaybackReceipt) {
        guard finalProgressTasks[receipt.id] == nil else { return }
        let sequence: UInt64
        if let admitted = finalProgressSequences[receipt.id] {
            sequence = admitted
        } else {
            nextFinalProgressSequence &+= 1
            sequence = nextFinalProgressSequence
            finalProgressSequences[receipt.id] = sequence
            latestFinalProgressSequence = sequence
            // A later playback owns recovery. Keeping an older alert visible here would let its Retry action
            // save the wrong title while the replacement receipt is deciding its durable outcome.
            dismissedProgressReceipt = nil
            dismissedProgressRecoveryPresented = false
        }
        let generation = progressRecoveryGeneration
        let task = Task { @MainActor [weak self] in
            let outcome = await receipt.attempt()
            guard let self else { return }
            self.finalProgressTasks[receipt.id] = nil
            guard generation == self.progressRecoveryGeneration,
                  self.finalProgressSequences[receipt.id] == sequence,
                  sequence == self.latestFinalProgressSequence else {
                if self.finalProgressSequences[receipt.id] == sequence {
                    self.finalProgressSequences[receipt.id] = nil
                }
                return
            }
            switch outcome {
            case .accepted, .superseded, .authorityLost:
                self.finalProgressSequences[receipt.id] = nil
                if self.dismissedProgressReceipt === receipt {
                    self.dismissedProgressReceipt = nil
                    self.dismissedProgressRecoveryPresented = false
                }
            case .rejected:
                self.dismissedProgressReceipt = receipt
                self.dismissedProgressRecoveryPresented = true
            }
            self.settleFinalProgressHandoff(receipt: receipt, outcome: outcome)
        }
        finalProgressTasks[receipt.id] = task
    }

    func retryDismissedProgress() {
        guard let receipt = dismissedProgressReceipt, receipt.canRetry,
              finalProgressTasks[receipt.id] == nil else { return }
        dismissedProgressRecoveryPresented = false
        submitFinalProgress(receipt)
    }

    func abandonDismissedProgress() {
        if let receipt = dismissedProgressReceipt {
            finalProgressSequences[receipt.id] = nil
            settleFinalProgressHandoff(receipt: receipt, outcome: .accepted)
        }
        dismissedProgressReceipt = nil
        dismissedProgressRecoveryPresented = false
    }

    /// A claim is issued only while the named cover still owns playback. It survives that cover's dismissal just
    /// long enough for `playerClosed` to settle its receipt-gated route, and no newer play can recreate it.
    func claimPlaybackForNextEpisode(_ routeID: UUID) -> PlaybackClaim? {
        guard contentAllowed, activePlaybackRouteID == routeID, playRoute?.id == routeID else { return nil }
        return PlaybackClaim(routeID: routeID, generation: playbackClaimGeneration)
    }

    func ownsPlayback(_ claim: PlaybackClaim) -> Bool {
        contentAllowed && activePlaybackRouteID == claim.routeID
            && playbackClaimGeneration == claim.generation && playRoute?.id == claim.routeID
    }

    private func settleFinalProgressHandoff(receipt: DismissedPlaybackReceipt,
                                            outcome: DismissedPlaybackReceipt.Outcome) {
        guard var handoff = finalProgressHandoff, handoff.receipt === receipt else { return }
        switch outcome {
        case .accepted, .superseded:
            handoff.approved = true
            finalProgressHandoff = handoff
            releaseFinalProgressHandoffIfReady()
        case .authorityLost:
            finalProgressHandoff = nil
        case .rejected:
            break
        }
    }

    private func releaseFinalProgressHandoffIfReady() {
        guard let handoff = finalProgressHandoff, handoff.approved, handoff.sourceClosed else { return }
        finalProgressHandoff = nil
        guard contentAllowed else {
            DenLog.shared.info(.player, "advance: dropped settled next episode because content is no longer admitted")
            return
        }
        pendingNext = handoff.next
        DenLog.shared.info(.player, "advance: final progress settled; releasing the owned next episode")
        advanceIfPending()
    }

    private func invalidateFinalProgressHandoff(reason: String) {
        guard finalProgressHandoff != nil else { return }
        finalProgressHandoff = nil
        DenLog.shared.info(.player, "advance: dropped receipt-gated next episode (\(reason))")
    }
    /// Apply only to the named playback, so a queued command cannot affect its replacement.
    @discardableResult
    func applyRemotePlayback(_ push: PlaybackTransportPush) -> Bool {
        guard contentAllowed else { return false }
        guard let remotePlayback, playRoute?.id == remotePlayback.routeID,
              push.identifier == remotePlayback.mediaID, push.season == remotePlayback.season,
              push.episode == remotePlayback.episode else { return false }
        remotePlayback.apply(push)
        return true
    }
    /// One profile/session decision for visible Settings navigation, startup/live URLs and programmatic opens.
    /// nil fails closed until the shell installs the resolved profile runtime.
    private var settingsAuthority: SettingsRouteAuthority?
    private(set) var pendingSettingsRoute: SettingsRoute?
    @ObservationIgnored private var pendingSettingsAuthorityID: String?

    /// Present the immersive player, once the parental limit allows the title. A play of no title (the bundled
    /// sample, a trailer) isn't checked; a second play of a title while its check runs is ignored.
    func play(_ route: PlayRoute) {
        guard contentAllowed else { return }
        DenLog.shared.notice(.player, "play[\(route.logID)] router received: active=\(playRoute != nil) "
                             + "gate=\(parentalGate != nil)")
        if playRoute?.targetsSamePlayback(as: route) != true {
            invalidateContinuationForManualPlay()
        }
        guard let id = route.policySubjectID, let parentalGate else { present(route); return }
        guard checking.insert(id).inserted else {
            DenLog.shared.warning(.player, "play[\(route.logID)] ignored while parental check already runs")
            return
        }
        let generation = profileGeneration
        gateCheck = Task {
            DenLog.shared.info(.player, "play[\(route.logID)] parental check started")
            let blocked = await parentalGate(id)
            guard generation == profileGeneration, contentAllowed, !Task.isCancelled else { return }
            checking.remove(id)
            DenLog.shared.info(.player, "play[\(route.logID)] parental check completed: blocked=\(blocked)")
            if blocked {
                blockedPlay = route
            } else {
                present(route)
            }
        }
    }

    /// Play the route the parental limit stopped, after the Owner PIN allowed the title.
    func resumeBlockedPlay() {
        guard contentAllowed else { return }
        guard let route = blockedPlay else { return }
        blockedPlay = nil
        present(route)
    }

    /// Drop the route the parental limit stopped.
    func cancelBlockedPlay() {
        blockedPlay = nil
    }

    /// A manual play resets the auto-advance streak (fresh attention).
    ///
    /// A play that arrives while a player is up — Play on TV from a linked device mid-episode — can't simply
    /// replace the route: `fullScreenCover(item:)` won't swap a live presentation, so assigning it left the
    /// old player on screen or dropped the new one. Close the current player instead and present the new
    /// route from `advanceIfPending()`, which the closing player calls from its `onDisappear`.
    private func present(_ route: PlayRoute) {
        guard contentAllowed else { return }
        DenLog.shared.notice(.player, "play[\(route.logID)] present entered: active=\(playRoute != nil) "
                             + "pendingManual=\(pendingManual != nil)")
        consecutiveAutoAdvances = 0
        if playRoute?.targetsSamePlayback(as: route) == true {
            DenLog.shared.warning(.player, "play[\(route.logID)] ignored duplicate active playback request")
            return
        }
        // A new deliberate play invalidates an unresolved continuation even during the small interval after the old
        // cover cleared its binding and before `playerClosed` arrived. Its rejected receipt can still be retried, but
        // neither Retry nor Leave Unsaved may resurrect the abandoned episode behind this play.
        invalidateContinuationForManualPlay()
        guard !stoppedByEpisodeLimit(route) else { return }
        if limitedPlay != nil {
            // The limit's message is a cover too: this play starts once that has closed (`advanceIfPending`).
            limitedPlay = nil
            pendingManual = route
            return
        }
        guard playRoute != nil else {
            publish(route)
            DenLog.shared.notice(.player, "play[\(route.logID)] published full-screen cover route")
            return
        }
        // Some indirect remotes can emit the same Select twice. Treating the duplicate as a new manual play
        // tears down a fullScreenCover while SwiftUI is still presenting it; besides looking like a crash,
        // that can trip UIKit presentation assertions. A genuinely different route still replaces normally.
        // A manual play arriving over a live player throws away whatever auto-advance was queued. Worth
        // saying: from outside it is indistinguishable from an advance that was never queued at all.
        if pendingNext != nil {
            DenLog.shared.info(.player, "advance: dropped the queued next episode for a manual play")
        }
        // A play replaced before it started tells its sender so; one already playing keeps its `playing`, and the
        // player closing under it must not turn it into a failure (`PlayResultReporter` ignores both).
        pendingManual?.results?.failed(.superseded)
        playRoute?.results?.failed(.superseded)
        pendingManual = route
        pendingNext = nil
        playRoute = nil
        DenLog.shared.notice(.player, "play[\(route.logID)] queued replacement and dismissed active cover")
    }

    private func invalidateContinuationForManualPlay() {
        nextAdmissionGeneration &+= 1
        invalidateFinalProgressHandoff(reason: "a newer manual play took ownership")
        pendingNext = nil
        stillWatchingNext = nil
        blockedPlay = nil
    }

    /// Queue the next episode to auto-advance into; the current cover then dismisses itself. Presented by
    /// `advanceIfPending()` from the dismissing player's `onDisappear`.
    func queueAutoAdvance(_ route: PlayRoute) {
        guard contentAllowed else { return }
        DenLog.shared.info(.player, "advance: queued the next episode, waiting for the player to tear down")
        pendingNext = route
    }

    /// Hold the exact next route until the outgoing immutable receipt is durably accepted (or the viewer explicitly
    /// leaves it unsaved). The player may close immediately; only this route + receipt survive its resource teardown.
    func queueAutoAdvance(_ route: PlayRoute, after receipt: DismissedPlaybackReceipt?,
                          owning claim: PlaybackClaim) {
        guard ownsPlayback(claim) else { return }
        guard let receipt else {
            queueAutoAdvance(route)
            return
        }
        finalProgressHandoff = FinalProgressHandoff(
            source: claim, receipt: receipt, next: route
        )
        DenLog.shared.info(.player, "advance: holding the next episode for final progress acceptance")
        submitFinalProgress(receipt)
    }

    /// The player cover presented for `routeID` has torn down; present whatever is queued behind it.
    ///
    /// A dismissal clears `playRoute` itself, but a cover can also go because its presenter left the hierarchy:
    /// the shell swaps the tabs out for the profile unlock screen. The route then stays set, and when the tabs
    /// come back the cover presents it again — a new player from the route's own start position and candidate
    /// order, not the release and position the ended session had reached. That session is over (its progress
    /// is saved and Continue Watching resumes it), so its route goes with it. Matched by id, so a route
    /// published after this cover was dismissed is left alone.
    func playerClosed(_ routeID: UUID) {
        if playRoute?.id == routeID {
            DenLog.shared.info(.player, "play: the cover went with its presenter — not presenting it again")
            playRoute = nil
        }
        if activePlaybackRouteID == routeID {
            activePlaybackRouteID = nil
            playbackClaimGeneration &+= 1
        }
        if var handoff = finalProgressHandoff, handoff.source.routeID == routeID {
            handoff.sourceClosed = true
            finalProgressHandoff = handoff
        }
        // A prompt belongs to the player that asked it; whatever closed that player, its episode doesn't start.
        if stillWatchingNext != nil {
            stillWatchingNext = nil
            DenLog.shared.info(.player, "advance: the player closed with \"Still watching?\" up — next episode not started")
        }
        releaseFinalProgressHandoffIfReady()
        advanceIfPending()
    }

    /// Present any queued auto-advance episode once the previous cover has torn down. No-op otherwise, so
    /// a normal exit (Menu / Back) leaves the player closed.
    func advanceIfPending() {
        guard contentAllowed else { return }
        if let manual = pendingManual {
            pendingManual = nil
            DenLog.shared.info(.player, "advance: presenting a manual play held behind the closing player")
            publish(manual)
            return
        }
        // The last step of an auto-advance, and the one that leaves no trace when it fails: an episode queued
        // and never presented looks the same from outside as one that was never queued at all.
        guard let next = pendingNext else {
            DenLog.shared.debug(.player, "advance: nothing queued — the player closed without a next episode")
            return
        }
        pendingNext = nil
        // The next episode passes the parental limit as any play does: a ceiling may have been set since the last
        // episode started.
        guard let id = next.policySubjectID, let parentalGate else { presentNext(next); return }
        let generation = profileGeneration
        nextAdmissionGeneration &+= 1
        let admissionGeneration = nextAdmissionGeneration
        gateCheck = Task {
            if await parentalGate(id) {
                guard generation == profileGeneration, admissionGeneration == nextAdmissionGeneration,
                      contentAllowed, !Task.isCancelled else { return }
                DenLog.shared.notice(.player, "advance: the next episode is over the parental limit — waiting for Unlock")
                blockedPlay = next
            } else {
                guard generation == profileGeneration, admissionGeneration == nextAdmissionGeneration,
                      contentAllowed, !Task.isCancelled else { return }
                presentNext(next)
            }
        }
    }

    /// A deliberate next episode (the transport's "Next Episode", or Continue on the prompt) starts a new streak
    /// the same way any manual play does; only an unattended one counts toward the prompt.
    private func presentNext(_ next: PlayRoute) {
        guard contentAllowed else { return }
        consecutiveAutoAdvances = next.isAutoAdvance ? consecutiveAutoAdvances + 1 : 0
        DenLog.shared.info(.player, "advance: presenting the next episode (\(consecutiveAutoAdvances) in a row "
                           + "without input)")
        publish(next)
    }

    private func publish(_ route: PlayRoute) {
        guard !stoppedByEpisodeLimit(route) else { return }
        playbackClaimGeneration &+= 1
        activePlaybackRouteID = route.id
        playRoute = route
    }

    /// Whether the limit stops this play; its message then takes the episode's place. An episode sent from another
    /// device while something plays is only refused, so the limit never cuts off what is on screen.
    private func stoppedByEpisodeLimit(_ route: PlayRoute) -> Bool {
        guard EpisodeLimit.isEpisode(route.mediaID, addon: route.addonVideo, isLive: route.addonIsLive),
              episodeLimitReached?() == true else { return false }
        DenLog.shared.notice(.player, "play[\(route.logID)] stopped by the episode limit: active=\(playRoute != nil)")
        route.results?.failed(.notAllowed)
        if playRoute == nil { limitedPlay = route }
        return true
    }

    /// Play the episode the limit stopped, after the Owner PIN allowed more.
    func resumeLimitedPlay() {
        guard let route = limitedPlay else { return }
        present(route)
    }

    /// Drop the episode the limit stopped and go to Home.
    func leaveLimitedPlay() {
        limitedPlay = nil
        resetPath(for: .home)
        selection = AppTab.home.rawValue
    }

    /// The viewer pressed something on the remote: someone is watching, so the streak starts over.
    func noteRemoteInput() {
        guard consecutiveAutoAdvances != 0 else { return }
        DenLog.shared.info(.player, "advance: remote input — streak of \(consecutiveAutoAdvances) reset")
        consecutiveAutoAdvances = 0
    }

    /// Whether the episode ending now may start the next one on its own, or has to ask "Still watching?" first.
    var needsStillWatchingCheck: Bool {
        !BingePlan.shouldAutoAdvance(consecutiveAutoAdvances: consecutiveAutoAdvances)
    }

    /// Hold the next episode behind the "Still watching?" prompt instead of queueing it.
    func askStillWatching(_ next: PlayRoute) {
        guard contentAllowed else { return }
        DenLog.shared.notice(.player, "advance: \(consecutiveAutoAdvances) episodes in a row without input — "
                             + "asking \"Still watching?\" before the next one")
        stillWatchingNext = next
    }

    /// Continue on the prompt: queue the held episode as a deliberate play. The player then dismisses itself and
    /// `advanceIfPending()` presents it.
    func continueWatching() {
        guard contentAllowed else { return }
        guard var next = stillWatchingNext else { return }
        stillWatchingNext = nil
        next.isAutoAdvance = false
        DenLog.shared.info(.player, "advance: \"Still watching?\" answered Continue")
        queueAutoAdvance(next)
    }

    /// Continue with the prompt's exact route under the same final-progress barrier as unattended/manual Next.
    func continueWatching(after receipt: DismissedPlaybackReceipt?, owning claim: PlaybackClaim) {
        guard contentAllowed, ownsPlayback(claim), var next = stillWatchingNext else { return }
        stillWatchingNext = nil
        next.isAutoAdvance = false
        DenLog.shared.info(.player, "advance: \"Still watching?\" answered Continue")
        queueAutoAdvance(next, after: receipt, owning: claim)
    }

    /// Back on the prompt, or no answer in time: the held episode is dropped and never starts, so nothing about
    /// it is recorded.
    func stopWatching(answered: Bool) {
        guard stillWatchingNext != nil else { return }
        stillWatchingNext = nil
        DenLog.shared.notice(.player, answered
            ? "advance: \"Still watching?\" answered Back — not starting the next episode"
            : "advance: \"Still watching?\" got no answer — stopped, the next episode was not started")
    }

    var selectedTab: AppTab? { AppTab(rawValue: selection) }

    /// Reset a tab's navigation stack to its root. Called when you switch **away** from a tab (VX-15 §B),
    /// so returning to it shows the tab's root screen instead of a stale pushed detail — the classic tvOS
    /// "Search still shows the series I opened" bug. Only the departed tab is reset, so a deep link that
    /// navigates *into* a different tab is never clobbered.
    func resetPath(for tab: AppTab) {
        switch tab {
        case .home: homePath = NavigationPath()
        case .movies: moviesPath = NavigationPath()
        case .series: seriesPath = NavigationPath()
        case .search: searchPath = NavigationPath()
        case .watchlist: watchlistPath = NavigationPath()
        }
    }

    // swiftlint:disable cyclomatic_complexity
    /// Pop the visible content stack explicitly. tvOS does not always synthesize NavigationStack's default
    /// Menu handling when a URL replaces Settings with a programmatically-pushed destination, so the shell uses
    /// this rather than leaving the remote's Back action as a no-op.
    func popSelectedPath() {
        if selection == Self.settingsTag {
            if !settingsPath.isEmpty { settingsPath.removeLast() }
            return
        }
        switch selectedTab {
        case .home: if !homePath.isEmpty { homePath.removeLast() }
        case .movies: if !moviesPath.isEmpty { moviesPath.removeLast() }
        case .series: if !seriesPath.isEmpty { seriesPath.removeLast() }
        case .search: if !searchPath.isEmpty { searchPath.removeLast() }
        case .watchlist: if !watchlistPath.isEmpty { watchlistPath.removeLast() }
        case nil: break
        }
    }
    // swiftlint:enable cyclomatic_complexity

    /// Tear down every route owned by the current profile while keeping the switcher visible. The coordinator
    /// calls this only after authorization and before it fences/deletes the active Visitor, so a cleanup error can
    /// still be shown without ever letting the target profile inherit playback or navigation work.
    func prepareForProfileSwitch() {
        gateCheck?.cancel()
        gateCheck = nil
        profileGeneration &+= 1
        homePath = NavigationPath()
        moviesPath = NavigationPath()
        seriesPath = NavigationPath()
        searchPath = NavigationPath()
        watchlistPath = NavigationPath()
        settingsPath = NavigationPath()
        pendingSettingsRoute = nil
        pendingSettingsAuthorityID = nil
        playRoute = nil
        activePlaybackRouteID = nil
        playbackClaimGeneration &+= 1
        nextAdmissionGeneration &+= 1
        remotePlayback = nil
        pendingNext = nil
        pendingManual = nil
        finalProgressHandoff = nil
        stillWatchingNext = nil
        progressRecoveryGeneration &+= 1
        finalProgressTasks.values.forEach { $0.cancel() }
        finalProgressTasks.removeAll(keepingCapacity: true)
        finalProgressSequences.removeAll(keepingCapacity: true)
        dismissedProgressReceipt = nil
        dismissedProgressRecoveryPresented = false
        blockedPlay = nil
        blockedOpen = nil
        limitedPlay = nil
        checking.removeAll()
        pendingSearch = nil
        consecutiveAutoAdvances = 0
    }

    /// Complete a prepared switch by returning to Home. Kept as the all-in-one entry point for non-coordinator
    /// callers and tests; the profile switcher uses prepare/complete around the transactional activation.
    func resetForProfileSwitch() {
        prepareForProfileSwitch()
        completeProfileSwitch()
    }

    func completeProfileSwitch() {
        selection = AppTab.home.rawValue
    }

    /// Install the shell's current profile authority before accepting startup routes, and again whenever its exact
    /// runtime or Kid PIN authorization changes. A held route is released only for the same uninterrupted runtime.
    func setSettingsAuthority(_ authority: SettingsRouteAuthority) {
        let previous = settingsAuthority
        settingsAuthority = authority
        if previous?.runtimeAuthorityID != authority.runtimeAuthorityID {
            replaceSettingsPathForProfileReconciliation()
            pendingSettingsRoute = nil
            pendingSettingsAuthorityID = nil
            return
        }
        if authority.mode == .kid, !authority.kidSettingsAuthorized {
            settingsPath = NavigationPath()
        }
        guard let pendingSettingsRoute,
              pendingSettingsAuthorityID == authority.runtimeAuthorityID,
              authority.decision(for: pendingSettingsRoute) == .allow,
              selection == Self.settingsTag else { return }
        self.pendingSettingsRoute = nil
        pendingSettingsAuthorityID = nil
        settingsPath.append(pendingSettingsRoute)
    }

    private func replaceSettingsPathForProfileReconciliation() {
        preservesSettingsPresentationGeneration = true
        settingsPath = NavigationPath()
        preservesSettingsPresentationGeneration = false
    }

    func settingsDecision(for route: SettingsRoute) -> SettingsRouteDecision {
        settingsAuthority?.decision(for: route) ?? .refuse(.unavailable)
    }

    /// Wrong PIN, cancellation/backgrounding and navigation away retire the held intent without affecting the
    /// existing per-session unlock itself.
    func cancelPendingSettingsRoute() {
        pendingSettingsRoute = nil
        pendingSettingsAuthorityID = nil
    }

    /// Open a Settings sub-screen programmatically (e.g. from an empty-state action button).
    func openSettings(_ route: SettingsRoute) {
        _ = routeSettings(route)
    }

    /// Push a destination onto the currently-active tab's stack.
    func push(_ value: any Hashable) {
        push(value, onto: selectedTab ?? .home)
    }

    /// Push a title's page from the card that was pressed. The page draws that card's artwork and name while
    /// the title itself loads; a title opened any other way (a link, the player, an intent) has no card.
    func push(_ item: MediaItem) {
        openedCard = item
        push(item.identifier)
    }

    /// The card `identifier`'s page was opened from, if it was the last card pressed.
    func openedCard(for identifier: MediaIdentifier) -> MediaItem? {
        openedCard?.identifier == identifier ? openedCard : nil
    }

    private func push(_ value: any Hashable, onto tab: AppTab) {
        switch tab {
        case .home: homePath.append(value)
        case .movies: moviesPath.append(value)
        case .series: seriesPath.append(value)
        case .search: searchPath.append(value)
        case .watchlist: watchlistPath.append(value)
        }
    }

    /// Foreground system intents enter through the same state mutation as a `den://search/…` link without
    /// round-tripping arbitrary spoken text through URL path encoding.
    func search(_ query: String) {
        guard contentAllowed else { return }
        selection = AppTab.search.rawValue
        pendingSearch = query
    }

    /// Open a title through the direct-navigation policy gate. Used by system intents when no playable source
    /// resolves, so the viewer still gets the title (or the existing parental unlock prompt) rather than silence.
    func open(_ identifier: MediaIdentifier) {
        guard contentAllowed else { return }
        _ = openMedia(identifier)
    }

    /// Parse + apply a deep link. Returns true if it was understood.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard contentAllowed else { return false }
        guard let link = DenContentLink.parse(url) else { return false }
        return openScreen(link) ?? openTitle(link)
    }

    /// Links that select a tab or a standalone screen. nil = a link that addresses a title.
    private func openScreen(_ link: DenContentLink) -> Bool? {
        switch link {
        case .search(let query):
            search(query)
            return true
        case .tab(let tab): return openTab(tab)
        case .settings(let name): return openSettings(name)
        case .service(let id): return openService(id)
        case .samplePlayback(let mkv): return openPlay(mkv: mkv)
        // The remote-control surface is an iPhone screen.
        case .remote: return false
        case .media, .person, .sources, .season: return nil
        }
    }

    /// Links that address a title, or a person or release list belonging to one.
    private func openTitle(_ link: DenContentLink) -> Bool {
        switch link {
        case .media(let identifier, _): return openMedia(identifier)
        case .person(let id): return openPerson(id)
        case .sources(let identifier): return openSources(identifier)
        case .season(let identifier, let season): return openSeason(identifier, season: season)
        case .search, .tab, .settings, .service, .samplePlayback, .remote: return false
        }
    }

    private func openSettings(_ name: String?) -> Bool {
        // A sub-route, if given, must be valid; den://settings (no sub-route) opens the root.
        if let name {
            guard let route = SettingsRoute(rawValue: name) else { return false }
            return routeSettings(route)
        }
        selection = Self.settingsTag
        return true
    }

    @discardableResult
    private func routeSettings(_ route: SettingsRoute) -> Bool {
        switch settingsDecision(for: route) {
        case .allow, .refuse:
            pendingSettingsRoute = nil
            pendingSettingsAuthorityID = nil
            selection = Self.settingsTag
            settingsPath.append(route)
        case .holdForKidUnlock:
            pendingSettingsRoute = route
            pendingSettingsAuthorityID = settingsAuthority?.runtimeAuthorityID
            settingsPath = NavigationPath()
            selection = Self.settingsTag
        }
        return true
    }

    private func openSeason(_ identifier: MediaIdentifier, season: Int) -> Bool {
        admitDirectNavigation(identifier) {
            self.selection = AppTab.home.rawValue
            self.homePath.append(SeasonRoute(seriesID: identifier, season: season))
        }
    }

    /// `den://service/<providerID>` — the service's catalog. Only the id travels; the screen resolves the name
    /// and logo from the region directory (so a UI test can jump straight here without focus-walking).
    private func openService(_ id: Int) -> Bool {
        // Land on a content tab first: `push` targets the CURRENT tab's stack, so firing this from Settings
        // would push onto Home's path while Settings stayed on screen (nothing appears to happen).
        selection = AppTab.home.rawValue
        homePath.append(ServiceRoute(id: id))
        return true
    }

    private func openSources(_ identifier: MediaIdentifier) -> Bool {
        // Own the destination when the link arrives, before its asynchronous parental decision. Settings and the
        // profile switcher have no content stack, so their standalone Sources route belongs to Home. Selecting the
        // captured stack before appending keeps the route visible and gives Menu a real root to pop back to.
        let destination = selectedTab ?? .home
        return admitDirectNavigation(identifier) {
            self.selection = destination.rawValue
            self.push(SourcesRoute(identifier: identifier), onto: destination)
        }
    }

    private func openTab(_ tab: DenContentLink.Tab) -> Bool {
        selection = tab.rawValue
        return true
    }

    private func openMedia(_ identifier: MediaIdentifier) -> Bool {
        admitDirectNavigation(identifier) {
            self.selection = AppTab.home.rawValue
            self.homePath.append(identifier)
        }
    }

    private func openPerson(_ id: TMDBID) -> Bool {
        selection = AppTab.home.rawValue
        homePath.append(PersonRoute(id: id))
        return true
    }

    private func openPlay(mkv wantsMKV: Bool) -> Bool {
        // The bundled sample (QA/tests). mkv → AetherEngine (the universal-route engine).
        guard let sample = wantsMKV ? SampleMedia.mkv : SampleMedia.mp4 else { return false }
        play(PlayRoute(candidates: [sample]))
        return true
    }

    /// Direct links bypass Atlas-filtered shelves, so validate their title before publishing a destination. A valid
    /// link is considered handled immediately; the async policy answer decides whether anything becomes visible.
    private func admitDirectNavigation(_ id: MediaIdentifier, open: @escaping @MainActor () -> Void) -> Bool {
        guard contentAllowed else { return false }
        guard let parentalGate else { open(); return true }
        let generation = profileGeneration
        gateCheck = Task {
            let blocked = await parentalGate(id)
            guard generation == profileGeneration, contentAllowed, !Task.isCancelled else { return }
            if blocked {
                DenLog.shared.notice(.app, "deep link: \(id) blocked by the active profile policy")
                blockedOpen = BlockedOpen(id: id, open: open)
            } else {
                open()
            }
        }
        return true
    }
}
