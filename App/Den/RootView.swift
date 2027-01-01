import DenKit
import SwiftUI
// swiftlint:disable file_length
extension Color {
    /// The app's page background — the ONE source of truth so surfaces (and the billboard's fade target)
    /// match exactly instead of relying on the implicit system tone. Pure black under the OLED option
    /// (`den.oledBlack`); otherwise a dark gray. Set on the shell; the featured hero fades to this same value.
    static func denPageBackground(oled: Bool) -> Color { oled ? .black : Color(white: 0.12) }
}

/// The app shell: the five top-level tabs + a Settings gear.
/// Each tab is its own `NavigationStack` with Den's shared
/// destinations registered, so any poster pushes detail → person.
struct RootView: View { // swiftlint:disable:this type_body_length
    @State private var model = AppModel.shared
    /// When a tracker pull last ran from a foreground trigger (opening Watchlist), for rate-limiting.
    @State private var lastForegroundPull: [ProfileIdentity: Date] = [:]
    /// Named at launch when a credential verifies as broken — see `ConnectionNotice`.
    @State private var connectionNotice: String?
    private static let watchlistPullInterval: TimeInterval = 30
    @State private var router = Router()
    @State private var systemIntents = DenSystemIntentCenter.shared
    @State private var sharePlay = DenSharePlayCenter.shared
    @State private var network = OfflineMonitor()
    @State private var companion: CompanionInbox?
    @State private var companionLinks = CompanionLinks(
        store: AppEnvironment.current.isTestRun ? InMemorySecureStore() : AppSecrets.secureStore
    )
    /// Drains the inbox while Den is in front — see `startInboxPoll`.
    @State private var inboxPoll: Task<Void, Never>?
    /// Keeps the shared library log and connected trackers converged while the TV is left open.
    @State private var reconciliationPoll: Task<Void, Never>?
    /// Looks for new episodes of followed series while Den is in front — see `startNewEpisodePoll`.
    @State private var newEpisodePoll: Task<Void, Never>?
    /// Each drain is held by den-edge until a message lands; 10 s is the cadence when it isn't held.
    private static let inboxPolling = HeldPoll(interval: .seconds(10))
    /// Drains what a connected assistant queued for the library while Den is in front — see `startAssistantPoll`.
    @State private var assistantPoll: Task<Void, Never>?
    /// Drains opaque managed-playback completions independently of assistant consent.
    @State private var playbackReceiptPoll: Task<Void, Never>?
    /// Presentation ownership is authority-scoped separately from cooperative task cancellation. It also retires
    /// the notice synchronously when a profile/runtime generation is replaced.
    @State private var playbackReceiptRecovery = TVPlaybackReceiptRecoveryHost()
    /// The same for the TV's queue of requests that play — see `startAssistantTVPoll`.
    @State private var assistantTVPoll: Task<Void, Never>?
    /// The assistant queue is held by den-edge like the inbox; 30 s is the cadence when it isn't, and the pause
    /// between looks at a den-edge that has no queue or a library not open yet.
    private static let assistantPolling = HeldPoll(interval: .seconds(30))
    /// Publishes the library's lists for the assistants that may read them — see `startAssistantPublishing`.
    @State private var assistantPublishing: Task<Void, Never>?
    /// Poll only the inexpensive shared log, held by den-edge until another device writes to it; 30 s is the cadence
    /// when it isn't held. Provider reads happen for new/due work or UI refreshes, not on an unconditional SIMKL timer.
    private static let reconciliationPolling = HeldPoll(interval: .seconds(30))
    /// Remote config is cheap and signed. Refresh on every foreground plus this quiet cadence so a mandatory update
    /// can retire a player while the TV is left open, without turning config into another high-frequency poll.
    private static let configRefreshInterval: Duration = .seconds(15 * 60)
    @State private var configRefreshPoll: Task<Void, Never>?
    /// The launch task owns the first request. Scene activation may arrive while it is in flight; it must not
    /// create a duplicate request or cancel the launch owner before the initial config has been admitted.
    @State private var initialConfigRefreshComplete = false
    @State private var hasObservedActiveScene = false
    @State private var foregroundConfigRefreshArmed = false
    @Environment(\.scenePhase) private var scenePhase
    // VX-14: a pure-black background layer for OLED displays (off by default). Sits behind the
    // tabs (ignoring the safe area) so it doesn't affect tab-bar layout or focus.
    @AppStorage("den.oledBlack") private var oledBlack = false
    /// A route to open once the shell is up: where first launch's "Add a source plugin" leads.
    private let openOnAppear: URL?
    // The current Owner keeps the legacy per-tracker keys; later sessions add their profile identity so one
    // viewer's delta window cannot advance another's.

    init(openOnAppear: URL? = nil) {
        self.openOnAppear = openOnAppear
    }

    private var profileLocale: Locale {
        Locale(identifier: model.preferences.interfaceLanguage.localeIdentifier)
    }

    private var requiresHardUpdate: Bool {
        model.config.updateRequirement == .hard
            || model.downloads.jobsUpdateRequired != nil
            || model.addonActivity.updateRequired
    }

    var body: some View {
        libraryCompatibleContent
            .environment(\.locale, profileLocale)
            // Explicit page background (the ONE definition) so the billboard fade blends into a KNOWN colour
            // rather than the implicit system tone. Pure black under OLED, a dark gray otherwise.
            .background { Color.denPageBackground(oled: oledBlack).ignoresSafeArea() }
            // Bottom, not top — tvOS puts the tab bar at the top, so a top banner covered it.
            .overlay(alignment: .bottom) {
                if !requiresHardUpdate, !network.isOnline {
                    Label("You’re offline", systemImage: "wifi.slash")
                        .padding(.horizontal, 24).padding(.vertical, 12)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 40)
                        .accessibilityIdentifier("offline_banner")
                }
            }
            // Download news — "…is ready to play" when a queued release lands, and what a season sweep
            // ended up doing. Shown wherever the user happens to be, because both arrive after they have
            // moved on: a sweep takes minutes and they are told to leave, and a finish is the moment they
            // are least likely to be watching for it. A fullscreen player covers this overlay, which is
            // the right outcome — a banner over the picture is worse than hearing about it afterwards.
            .overlay(alignment: .bottom) {
                if !requiresHardUpdate,
                   model.canManageDownloads, let message = model.downloads.announcement {
                    Label(message, systemImage: "arrow.down.circle.fill")
                        .padding(.horizontal, 24).padding(.vertical, 12)
                        .background(.ultraThinMaterial, in: Capsule())
                        // Above the offline banner (40) and the companion toast (110), so the three stack
                        // instead of drawing on top of each other.
                        .padding(.bottom, 180)
                        .transition(.opacity)
                        .accessibilityIdentifier("download_ready_toast")
                        .task(id: message) {
                            // Announced as well as drawn: it self-dismisses, so a VoiceOver user who isn't
                            // focused on it would otherwise never learn their download had landed.
                            AccessibilityNotification.Announcement(message).post()
                            try? await Task.sleep(for: .seconds(4))
                            // `.task(id:)` cancels this when the text changes, which is exactly what a
                            // season landing does: each episode replaces the banner with a wider count.
                            // `try?` swallows the cancellation, so without this guard the cancelled task
                            // cleared the banner the new one had just put up, and the batched message
                            // ("3 downloads are ready to play.") flashed and vanished.
                            guard !Task.isCancelled else { return }
                            model.downloads.clearAnnouncement()
                        }
                }
            }
            // "Added from your phone" confirmation when a companion push lands (COMP-07).
            .overlay(alignment: .bottom) {
                if !requiresHardUpdate,
                   let inbox = companion, let confirmation = inbox.confirmation {
                    Label(confirmation.message, systemImage: "checkmark.circle.fill")
                        .padding(.horizontal, 24).padding(.vertical, 12)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 110)
                        .transition(.opacity)
                        .accessibilityIdentifier("companion_toast")
                        .task(id: confirmation.id) {
                            await CompanionToastLifecycle.present(confirmation, in: inbox)
                        }
                }
            }
            // Standing recovery controls share one vertical lane above transient toasts. A VStack makes collision
            // impossible regardless of localized text height; order is stable for focus and VoiceOver traversal.
            .overlay(alignment: .bottom) {
                if !requiresHardUpdate {
                    VStack(spacing: TVStandingNoticeLayout.spacing) {
                        TopShelfRecoveryNotice(bottomClearance: 0)
                        PlaybackReceiptRecoveryNotice(
                            state: playbackReceiptRecovery.visibleState(authority: profileRuntimeTaskID),
                            locale: Locale(identifier: model.preferences.interfaceLanguage.localeIdentifier),
                            taskID: "\(profileRuntimeTaskID):\(playbackReceiptRecovery.noticeGeneration):"
                                + "\(playbackReceiptRecovery.state)",
                            bottomClearance: 0
                        ) {
                            startPlaybackReceiptPoll(retry: true)
                        } dismiss: {
                            playbackReceiptRecovery.dismissRecovered(authority: profileRuntimeTaskID)
                        }
                        if ProfileApprovalRefreshNotice.isVisible(
                            updateRequirement: model.config.updateRequirement,
                            refreshFailed: model.profileCoordinator?.presentationAuthorityRefreshFailed == true
                        ) {
                            ProfileApprovalRefreshNotice(bottomClearance: 0) {
                                Task { await model.syncProfileLibraries(model.activeProfile) }
                            }
                        }
                    }
                    .padding(.bottom, TVStandingNoticeLayout.bottomClearance)
                }
            }
            .libraryFormatNotices(model.libraryFormat, updated: $model.libraryNotice,
                                  visible: !requiresHardUpdate)
            // Feed reachability down so every LoadableView can auto-retry its failed state on reconnect.
            .environment(\.networkOnline, network.isOnline)
            .onChange(of: network.isOnline, initial: true) { _, online in
                model.setNetworkOnline(online)
            }
            // Profile resolution must live outside `tabs`: a remembered Visitor renders ProfileOpeningView until
            // this completes, so attaching the bootstrap to the hidden tab subtree deadlocks launch forever.
            .task {
                // The shell's first appearance: launch up to the first frame, pre-main included.
                DenLog.shared.info(.perf, "launch: shell on screen at \(Perf.sinceProcessStartText)")
                PerformanceAudit.report(journey: .launch, stage: .shell, durationMs: Perf.sinceProcessStart)
                KeyboardWarmup.start()
                router.permitsContent = { !requiresHardUpdate }
                let admission = ConfigRefreshAdmission(
                    config: model.config, router: router,
                    additionalHardRequired: { model.downloads.jobsUpdateRequired != nil || model.addonActivity.updateRequired }
                )
                // The last accepted config applies now, so a profile household opens without waiting on the
                // network; the fresh answer below replaces it, and a hard gate in either takes effect at once.
                if model.config.startedFromSavedConfig {
                    admission.apply(
                        model.config.updateRequirement, onHard: stopContentRuntimeForHardUpdate,
                        onAllowed: { model.activateProfilesAfterConfigRefresh() })
                    if !requiresHardUpdate { model.activateProfilesAfterConfigRefresh() }
                }
                if let requirement = await model.config.refresh() {
                    admission.apply(
                        requirement, onHard: stopContentRuntimeForHardUpdate,
                        onAllowed: { model.activateProfilesAfterConfigRefresh() })
                }
                guard !Task.isCancelled else { return }
                model.activateProfilesAfterConfigRefresh()
                initialConfigRefreshComplete = true
                if scenePhase == .active {
                    hasObservedActiveScene = true
                    startConfigRefreshPolling(refreshImmediately: false)
                }
            }
            .task(id: profileRuntimeTaskID) {
                let receiptPresentationAuthority = profileRuntimeTaskID
                playbackReceiptRecovery.activate(authority: receiptPresentationAuthority)
                guard profileRuntimeReady, router.contentAllowed else { return }
                // This allowed epoch is the freshness boundary for queued TV-assistant playback. Anything received
                // while a hard gate was visible predates it and is rejected instead of reviving on recovery.
                model.awakeSince = Date()
                handlePendingSystemIntent()
                if let activity = sharePlay.activity { playSharePlayActivity(activity) }
                let profile = model.activeProfile
                let fence = profile.runtime.fence
                // Watched history, Continue Watching and the posters' "watching" badges come from here.
                profile.watchedProjection.start()
                // Folded into the existing launch task rather than a second `.task` on the same view: a
                // sibling `.task` here silently never ran, which is what left the Home service shelf empty.
                // Non-blocking — the store spawns its own Task and serves its per-region cache immediately.
                model.refreshServiceCatalog()
                // Downloads started before the last launch are still running on the debrid; pick their
                // figures back up so the shelf is truthful on arrival rather than after the first change.
                if model.canManageDownloads {
                    model.downloads.startPolling()
                } else {
                    model.downloads.stopPolling()
                }
                Task { await model.hydrateOptionalKeys() }   // BYO TMDB/OMDb/DTDD flags, off the launch critical path
                await drainCompanion(profile: profile, fence: fence)
                guard fence.isCurrent, router.contentAllowed else { return }
                guard !model.libraryFormat.blocksContent else {
                    model.downloads.stopPolling()
                    return
                }
                startInboxPoll()
                startAssistantPoll()
                startPlaybackReceiptPoll(profile: profile, authority: receiptPresentationAuthority)
                startAssistantTVPoll()
                startAssistantPublishing()
                await model.retireSixCharacterLinks(companionLinks)
                // Name any watch state that arrived without display — every launch, not only when a log
                // merge happens to change something. `mergeFromLog` was the sole trigger, so a mark that
                // missed its one attempt stayed nameless for the life of the install: its progress intact,
                // its resume point correct, and Continue Watching showing nothing, because that row can't
                // render a series it has no name for.
                profile.runtime.launch { fence in
                    await refreshContinueMetadata(profile)
                    guard fence.isCurrent else { return }
                    // Say why each started series is or is not in the row. It is assembled from the episode
                    // store and the library, a series can be dropped at either, and until now the log could
                    // only say how many were named — never why a named one still did not appear. Read from the
                    // projection the row is built by, off the main thread, so it reuses the row's own answers.
                    let report = await profile.watchedProjection.continueWatchingReport()
                    DenLog.shared.info(.library, "continue watching: \(report)")
                }
                // Airing dates are disk-cached for an hour, so start the new-episode pass without waiting behind
                // the 3-second Settings/tracker delay.
                startNewEpisodePoll()
                // Credential checks and the tracker pull only feed Settings and the library's background
                // state, so give the first screen's own requests the link first.
                try? await Task.sleep(for: .seconds(3))
                guard fence.isCurrent, router.contentAllowed else { return }
                await verifyConnections()       // prove each credential works before Settings claims it does
                guard fence.isCurrent, router.contentAllowed else { return }
                await syncTrackers(profile)      // pull tracker watched + watchlist into the library (TRACK-01 P4)
                // A tracker pull writes bare watched flags and no marks, so the series it just learned about
                // have neither display nor season layout. Without this they wait for the next launch to
                // become visible.
                guard fence.isCurrent, router.contentAllowed else { return }
                await refreshContinueMetadata(profile)
                guard fence.isCurrent, router.contentAllowed else { return }
                startReconciliationPoll()
                await model.publishCurrentTopShelf()
            }
            .onChange(of: model.config.updateRequirement) { _, requirement in
                ConfigRefreshAdmission(
                    config: model.config, router: router,
                    additionalHardRequired: { model.downloads.jobsUpdateRequired != nil || model.addonActivity.updateRequired }
                ).apply(
                    requirement, onHard: stopContentRuntimeForHardUpdate,
                    onAllowed: { model.activateProfilesAfterConfigRefresh() })
            }
            .onChange(of: model.downloads.jobsUpdateRequired != nil) { _, required in
                guard required else { return }
                router.setHardUpdateRequired(true)
                stopContentRuntimeForHardUpdate()
            }
            .onChange(of: model.addonActivity.updateRequired) { _, required in
                guard required else { return }
                router.setHardUpdateRequired(true)
                stopContentRuntimeForHardUpdate()
            }
            .onChange(of: profileRuntimeTaskID, initial: true) { _, authority in
                playbackReceiptRecovery.activate(authority: authority)
            }
            .onChange(of: systemIntents.pending) { _, _ in handlePendingSystemIntent() }
            .onChange(of: sharePlay.activity) { _, activity in
                if let activity, profileRuntimeReady { playSharePlayActivity(activity) }
                if activity == nil { model.activeProfile.runtime.cancelTask(named: "command.shareplay") }
            }
            // A new region, or a pick from a new country, is a different directory, so re-resolve.
            .onChange(of: model.serviceCatalogKey) { _, _ in
                if router.contentAllowed { model.refreshServiceCatalog() }
            }
            // Re-drain + re-pull trackers on each return to the foreground (the initial run is sequenced above).
            // The download queue's poll runs only while the app is in front: the debrid fetches whether Den
            // is open or not, so polling in the background would buy nothing and cost the addon requests.
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    hasObservedActiveScene = true
                    guard initialConfigRefreshComplete else { return }
                    let refreshImmediately = foregroundConfigRefreshArmed
                    foregroundConfigRefreshArmed = false
                    startConfigRefreshPolling(refreshImmediately: refreshImmediately)
                } else {
                    router.cancelPendingSettingsRoute()
                    if initialConfigRefreshComplete, hasObservedActiveScene {
                        foregroundConfigRefreshArmed = true
                    }
                    // Capture the last projected row without rebuilding it; authorization/staging finish asynchronously.
                    if profileRuntimeReady, router.contentAllowed {
                        let profile = model.activeProfile
                        let items = profile.watchedProjection.lastContinueItems()
                        profile.runtime.replaceTask(named: "top-shelf.background") { fence in
                            guard fence.isCurrent else { return }
                            await model.publishCurrentTopShelf(continuing: items)
                        }
                    }
                    configRefreshPoll?.cancel()
                    configRefreshPoll = nil
                    stopForegroundContentRuntime()
                }
            }
            // The download poll waits behind the player: nothing on screen shows its figures (`pausedForPlayback`).
            .onChange(of: router.playRoute != nil) { _, shown in
                model.downloads.setPlayerShown(shown)
                // An episode just started is no longer new: the pass clears it before Home shows again.
                if !shown, profileRuntimeReady, router.contentAllowed { Task { await model.checkNewEpisodes() } }
            }
            .onChange(of: model.libraryFormat.blocksContent) { _, blocked in
                guard blocked else { return }
                TopShelfSnapshotStore.shared.clear()
                model.downloads.stopPolling()
                inboxPoll?.cancel()
                assistantPoll?.cancel()
                playbackReceiptPoll?.cancel()
                playbackReceiptRecovery.retire()
                assistantTVPoll?.cancel()
                assistantPublishing?.cancel()
                reconciliationPoll?.cancel()
            }
            .onChange(of: model.library.presentationRevision) { _, _ in
                // Approval and policy replacement must revoke the old external projection synchronously. The
                // replacement can then perform its bounded evidence work without leaving removed titles visible.
                TopShelfSnapshotStore.shared.clear()
                guard profileRuntimeReady, router.contentAllowed else { return }
                let profile = model.activeProfile
                profile.runtime.replaceTask(named: "top-shelf.presentation") { fence in
                    guard fence.isCurrent else { return }
                    await model.publishCurrentTopShelf()
                }
            }
            // On a fresh connect, pull the FULL history+watchlist once (not just a delta) — the payoff.
            .onChange(of: model.simklAccount.isConnected) { _, connected in
                if connected, router.contentAllowed { launchFullTrackerPull() }
            }
            // Leaving a tab resets it to root, so returning shows the tab's root screen, not a stale pushed
            // detail (VX-15 §B — "Search still shows the series I opened"). Resets only the departed tab, so
            // a deep link navigating into another tab is untouched. Settings keeps its state (stateful flows).
            .onChange(of: router.selection) { oldValue, newValue in
                DenLog.shared.debug(.ui, "tab: \(newValue)")
                if let tab = AppTab(rawValue: oldValue) { router.resetPath(for: tab) }
                // Opening Watchlist is exactly when the user expects their tracker list to be current — and
                // until now nothing pulled while the app stayed foregrounded, so a title added on the tracker from
                // the phone didn't appear until the app was backgrounded and reopened. On a TV the app is
                // usually just left open, so that could be days.
                if AppTab(rawValue: newValue) == .watchlist, router.contentAllowed {
                    let profile = model.activeProfile
                    profile.runtime.launch { _ in await pullTrackersIfStale(profile) }
                }
            }
    }

    @ViewBuilder
    private var libraryCompatibleContent: some View {
        ZStack {
            Group {
                if requiresHardUpdate {
                    UpdateGateView().accessibilityIdentifier("update_gate")
                } else if model.profileActivationPending {
                    Color.clear
                } else if model.profileCoordinator?.runtimeReady == false {
                    ProfileOwnerUnlockView().environment(model)
                } else if model.libraryFormat.blocksContent {
                    LibraryUpdateRequiredView()
                } else {
                    tabs
                }
            }
            if !requiresHardUpdate, model.profileActivationPending {
                ProfileOpeningView()
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .animation(.easeOut(duration: 0.35), value: model.profileActivationPending)
    }

    /// One owner for foreground and periodic config refresh prevents overlapping poll tasks. ConfigModel itself
    /// rejects a superseded response, so a provider that ignores cancellation still cannot reopen stale content.
    private func startConfigRefreshPolling(refreshImmediately: Bool) {
        configRefreshPoll?.cancel()
        configRefreshPoll = Task {
            let admission = ConfigRefreshAdmission(
                config: model.config, router: router,
                additionalHardRequired: { model.downloads.jobsUpdateRequired != nil || model.addonActivity.updateRequired }
            )
            if refreshImmediately {
                let admittedGeneration = router.contentGeneration
                _ = await admission.refresh(
                    onHard: stopContentRuntimeForHardUpdate,
                    onAllowed: { model.activateProfilesAfterConfigRefresh() })
                guard !Task.isCancelled else { return }
                // An allowed→allowed refresh has no transition callback, but foreground work was stopped when the
                // scene resigned active and must still restart under the current profile. A hard→allowed transition
                // changes the generation below and reruns the complete profile task instead of duplicating it here.
                if !requiresHardUpdate, router.contentGeneration == admittedGeneration {
                    resumeAllowedContentRuntime()
                }
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.configRefreshInterval) } catch { return }
                _ = await admission.refresh(
                    onHard: stopContentRuntimeForHardUpdate,
                    onAllowed: { model.activateProfilesAfterConfigRefresh() })
            }
        }
    }

    /// Stop hidden work as soon as the scene leaves the foreground or a hard update arrives. The config owner is
    /// deliberately separate: its low-frequency refresh is what can observe recovery from a remotely corrected gate.
    private func stopForegroundContentRuntime() {
        model.downloads.stopPolling()
        inboxPoll?.cancel()
        inboxPoll = nil
        assistantPoll?.cancel()
        assistantPoll = nil
        playbackReceiptPoll?.cancel()
        playbackReceiptPoll = nil
        playbackReceiptRecovery.retire()
        assistantTVPoll?.cancel()
        assistantTVPoll = nil
        assistantPublishing?.cancel()
        assistantPublishing = nil
        reconciliationPoll?.cancel()
        reconciliationPoll = nil
        newEpisodePoll?.cancel()
        newEpisodePoll = nil
        model.activeProfile.runtime.cancelTask(named: "foreground.resume")
    }

    private func stopContentRuntimeForHardUpdate() {
        model.retireProfileActivation()
        stopForegroundContentRuntime()
        let runtime = model.activeProfile.runtime
        runtime.cancelTask(named: "command.system-intent")
        runtime.cancelTask(named: "command.shareplay")
        runtime.cancelTask(named: "top-shelf.background")
        runtime.cancelTask(named: "top-shelf.presentation")
        // The system shelf is an external content entry point. Revoke it synchronously with the in-app gate;
        // a failed clear retains its recovery flag, whose control is shown only after content is allowed again.
        TopShelfSnapshotStore.shared.clear()
    }

    /// Resume only the session that is current after the refresh. Resetting `awakeSince` makes assistant plays
    /// queued while the mandatory gate was up stale; a new command sent after recovery still works normally.
    private func resumeAllowedContentRuntime() {
        guard scenePhase == .active, profileRuntimeReady, router.contentAllowed else { return }
        model.awakeSince = Date()
        handlePendingSystemIntent()
        if let activity = sharePlay.activity { playSharePlayActivity(activity) }
        if model.canManageDownloads { model.downloads.startPolling() } else { model.downloads.stopPolling() }
        let profile = model.activeProfile
        let receiptPresentationAuthority = profileRuntimeTaskID
        profile.runtime.replaceTask(named: "foreground.resume") { fence in
            await verifyConnections()
            guard fence.isCurrent, router.contentAllowed else { return }
            await drainCompanion(profile: profile, fence: fence)
            guard fence.isCurrent, router.contentAllowed, !model.libraryFormat.blocksContent else { return }
            await syncTrackers(profile)
            guard fence.isCurrent, router.contentAllowed else { return }
            startInboxPoll()
            startAssistantPoll()
            startPlaybackReceiptPoll(profile: profile, authority: receiptPresentationAuthority)
            startAssistantTVPoll()
            startAssistantPublishing()
            startReconciliationPoll()
            startNewEpisodePoll()
        }
    }

    /// On a device with no local settings yet, pull + apply the encrypted config backup (SYNC-04d).
    /// Only runs on a truly fresh device (the service guards on `hasLocalSettings`), so it can't
    /// clobber a configured TV. Skipped under UI testing.
    /// Prove every stored credential actually works. Runs before the tracker pull so a dead connection is
    /// already named by the time the pull it would have fed comes back empty.
    private func verifyConnections() async {
        guard !AppEnvironment.current.isTestRun else { return }
        async let simkl: Void = model.simklAccount.verify()
        async let keys: Void = KeyHealthModel.shared.verifyAll(http: model.http)
        _ = await (simkl, keys)
        connectionNotice = ConnectionNotice.message(
            simkl: model.simklAccount.health,
            tmdb: KeyHealthModel.shared.tmdb, omdb: KeyHealthModel.shared.omdb,
            contentWarnings: KeyHealthModel.shared.contentWarnings)
    }

    /// Pull watched history, watchlist and ratings from every connected tracker (TRACK-01 P4/P5).
    /// A delta since the last pull (full the first time / after connecting). A no-op when nothing's
    /// connected (the trackers self-gate). Skipped under UI testing.
    private func syncTrackers(_ profile: ProfileSession) async {
        guard !AppEnvironment.current.isTestRun else { return }
        // Persistent profile logs can sync before their tracker transport is profile-scoped. Never let the
        // root's household credentials turn that storage seam into an implicit Owner/Kid tracker writer.
        guard profile.capabilities.writesTrackers else {
            await model.syncProfileLibraries(profile)
            return
        }
        await pullTrackers(profile, fullPull: false)
        await model.syncProfileLibraries(profile) // re-evaluate queued commands against the newly merged state
        await profile.pushOutbox.drain()
    }

    /// Pull one authoritative snapshot per tracker. Movies, shows, watchlist and ratings merge into the
    /// library; watched episodes merge into the episode store, where series progress is keyed.
    ///
    /// PER-TRACKER watermarks: the delta `since` is the EARLIEST connected tracker's watermark, so a tracker
    /// that was down still re-checks its window on the next pull — and each tracker's watermark advances only
    /// when THAT tracker answered. A single global cursor advanced by "any reachable" skipped a down tracker's
    /// window whenever a different tracker was up (one tracker's delta lost while another was fine).
    private func pullTrackers(_ profile: ProfileSession, fullPull: Bool) async {
        guard profile.capabilities.writesTrackers else { return }
        let started = Date().timeIntervalSince1970
        // `since` = min watermark across CONNECTED trackers; nil (full pull) if any connected tracker has
        // never synced (a disconnected tracker's 0 must NOT force full pulls forever, so it's excluded).
        let connectedWatermarks = TrackerID.allCases
            .filter { trackerConnected($0) }
            .map { trackerWatermark($0, profile: profile) }
        // The local library can be lost while the watermarks survive: they live in UserDefaults, the records
        // live in a store tvOS may purge (Caches) or a reinstall may replace. A delta pull then asks "what
        // changed since?", is correctly told "nothing", and leaves the watchlist empty forever even though
        // the tracker still holds every title. Nothing local + a watermark already set IS that state, so re-pull
        // in full — the tracker is the durable copy, and this is what makes it one.
        let lostLocalLibrary = profile.library.allActiveRecords.isEmpty && !connectedWatermarks.isEmpty
        let since: Date? = (fullPull || lostLocalLibrary || connectedWatermarks.isEmpty
                            || connectedWatermarks.contains(0))
            ? nil
            : connectedWatermarks.min().map { Date(timeIntervalSince1970: $0) }
        if lostLocalLibrary && !connectedWatermarks.contains(0) {
            DenLog.shared.error(.library, "local library is empty but trackers have synced before — "
                                + "recovering with a FULL pull instead of a delta")
        }
        let pull = await profile.library.syncFromTrackers(since: since)
        guard !Task.isCancelled else { return }
        let connected = TrackerID.allCases.filter { trackerConnected($0) }.map(\.rawValue).sorted()
        DenLog.shared.info(.library, "tracker pull (\(since == nil ? "FULL" : "delta")): "
            + "connected [\(connected.joined(separator: ", "))], "
            + "successful [\(pull.successfulTrackers.map(\.rawValue).sorted().joined(separator: ", "))], "
            + "failed [\(pull.failedTrackers.map(\.rawValue).sorted().joined(separator: ", "))] "
            + "→ watchlist now \(profile.library.watchlist.count)")
        let pulledEpisodes = pull.watchedEpisodes
            .compactMap { mark -> (series: MediaIdentifier, coord: EpisodeCoord)? in
                // SIMKL lists episodes under an anime film too; only a series has episodes here.
                guard mark.item.id.mediaType == .tv, let season = mark.item.season,
                      let episode = mark.item.episode else { return nil }
                return (mark.item.id, EpisodeCoord(season: season, episode: episode))
            }
        profile.episodeProgress.noteWatchedFromTracker(pulledEpisodes)
        // A successful authoritative snapshot proves both reachability and that every required category
        // answered. A failed provider keeps its old watermark, so its window is retried next time.
        for id in pull.successfulTrackers { setTrackerWatermark(id, started, profile: profile) }
    }

    /// A tracker pull triggered by opening Watchlist, rate-limited so flipping between tabs can't hammer the
    /// API. The window is short enough that "add on phone, switch to Watchlist" feels immediate, and long
    /// enough that idly moving around the tab bar costs nothing.
    private func pullTrackersIfStale(_ profile: ProfileSession) async {
        guard !AppEnvironment.current.isTestRun else { return }
        let now = Date()
        if let last = lastForegroundPull[profile.identity],
           now.timeIntervalSince(last) < Self.watchlistPullInterval { return }
        lastForegroundPull[profile.identity] = now
        await pullTrackers(profile, fullPull: false)
    }

    /// Consume a foreground system search/play request only after the active profile is ready. A cold launch can
    /// deliver the intent before profile activation finishes; leaving it in the mailbox makes the profile task
    /// pick it up rather than accidentally routing through the provisional Owner session.
    private func handlePendingSystemIntent() {
        guard profileRuntimeReady, model.config.updateRequirement != .hard, let request = systemIntents.pending,
              let action = systemIntents.take(request.id) else { return }
        switch action {
        case .search(let term):
            router.search(term)
        case .play(let term):
            let profile = model.activeProfile
            let generation = model.config.playbackGeneration
            profile.runtime.replaceTask(named: "command.system-intent") { fence in
                await playSystemIntent(term, fence: fence, generation: generation)
            }
        }
    }

    /// Resolve Siri's free-form video term through the same profile-scoped discovery and source pipeline as the
    /// UI. The first ranked exact title wins; otherwise the provider's first media result does. If playback cannot
    /// resolve (ambiguous/no source/policy), land on the result or search screen instead of failing invisibly.
    private func playSystemIntent(_ term: String, fence: ProfileRuntimeFence, generation: UInt64) async {
        guard fence.isCurrent, model.config.permitsPlayback(generation: generation) else { return }
        do {
            var media: [MediaItem] = []
            for try await batch in model.discovery.searchStream(term) {
                media = batch.compactMap { if case .media(let item) = $0 { item } else { nil } }
                if !media.isEmpty { break }
            }
            guard fence.isCurrent, model.config.permitsPlayback(generation: generation) else { return }
            guard let match = SpokenTitleMatch.best(term, in: media) else {
                router.search(term)
                return
            }
            let push = PlayPush(tmdbId: match.tmdbID.rawValue, mediaType: match.mediaType,
                                title: match.title, season: nil, episode: nil)
            let route = await model.remotePlayRoute(for: push)
            guard fence.isCurrent, model.config.permitsPlayback(generation: generation) else { return }
            if let route { router.play(route) } else { router.open(match.identifier) }
        } catch {
            guard fence.isCurrent, model.config.permitsPlayback(generation: generation) else { return }
            DenLog.shared.warning(.app, "Siri play lookup failed for \(term): \(error.localizedDescription)")
            router.search(term)
        }
    }

    private func playSharePlayActivity(_ activity: DenWatchActivity) {
        guard model.config.updateRequirement != .hard,
              let type = MediaType(rawValue: activity.mediaType) else { return }
        let profile = model.activeProfile
        let generation = model.config.playbackGeneration
        profile.runtime.replaceTask(named: "command.shareplay") { fence in
            let push = PlayPush(tmdbId: activity.tmdbID, mediaType: type, title: activity.title,
                                season: activity.season, episode: activity.episode)
            guard fence.isCurrent, model.config.permitsPlayback(generation: generation) else { return }
            let route = await model.remotePlayRoute(for: push)
            guard fence.isCurrent, model.config.permitsPlayback(generation: generation) else { return }
            if let route { router.play(route) } else if let identifier = activity.identifier {
                router.open(identifier)
            }
        }
    }

    /// A full pull, run once when a tracker connects — brings over the whole watched history + watchlist
    /// (not just a delta), which is the durability payoff.
    private func fullTrackerPull(_ profile: ProfileSession) async {
        guard !AppEnvironment.current.isTestRun else { return }
        await pullTrackers(profile, fullPull: true)
    }

    private func launchFullTrackerPull() {
        let profile = model.activeProfile
        profile.runtime.launch { fence in
            guard fence.isCurrent else { return }
            await fullTrackerPull(profile)
        }
    }
    private func trackerConnected(_ id: TrackerID) -> Bool {
        id == .simkl && model.simklAccount.isConnected
    }
    private func trackerWatermark(_ id: TrackerID, profile: ProfileSession) -> Double {
        UserDefaults.standard.double(forKey: profile.identity.defaultsKey("den.lastTrackerSync.\(id.rawValue)"))
    }
    private func setTrackerWatermark(_ id: TrackerID, _ value: Double, profile: ProfileSession) {
        UserDefaults.standard.set(value,
                                  forKey: profile.identity.defaultsKey("den.lastTrackerSync.\(id.rawValue)"))
    }
    /// Name the started series that have no display, then fetch the season layouts Continue Watching needs. Which
    /// series those are is worked out off the main thread by the projection.
    private func refreshContinueMetadata(_ profile: ProfileSession) async {
        await profile.episodeProgress.hydrateMissingContinueDisplay(await profile.watchedProjection.seriesNeedingDisplay())
        await profile.episodeProgress.refreshSeriesShapes(await profile.watchedProjection.seriesNeedingLayout())
    }

    /// A foreground's companion pull. Read the library first: its 426 wire fence must be known before an inbox
    /// request can play or apply activity to the profile stores. A compatible run drains the inbox, then syncs the
    /// resulting local changes as before.
    private func drainCompanion(profile: ProfileSession, fence: ProfileRuntimeFence) async {
        guard fence.isCurrent else { return }
        await pullCompanion(profile)
        guard fence.isCurrent, !model.libraryFormat.blocksContent else { return }
        if let devices = model.libraryDevices {
            let client = InboxClient(http: model.http, baseURL: DenEdge.baseURL())
            await companionLinks.syncOutgoingIdentities(using: client, name: devices.selfName,
                                                         deviceID: devices.ensureSelfID())
            await registerWakeController(devices)
        }
        if DenEdge.isConfigured() { await drainInbox(profile: profile, fence: fence) }
        guard fence.isCurrent else { return }
        await pullCompanion(profile)
    }

    /// Give this household's Hearth install only the public queue names it needs to wake this physical TV. The
    /// configured addon path is Hearth's existing install capability; old Hearth versions refuse the new route and
    /// are retried on a later foreground. Pairing and choosing the physical Apple TV remain controller setup tasks.
    private func registerWakeController(_ devices: LibraryDevices) async {
        #if os(tvOS)
        guard let playKey = devices.selfPlayKey else { return }
        let credential = Pairing.linkCredential(playKey)
        guard let wakeInbox = Pairing.wakeInboxID(credential) else { return }
        let target = WakeControllerTarget(
            deviceId: devices.ensureSelfID(),
            name: devices.selfName,
            householdInbox: wakeInbox,
            assistantLane: Pairing.assistantLane(playKey),
            bundleId: Bundle.main.bundleIdentifier ?? DenBuildIdentity.bundleIdentifier
        )
        for manifestURL in model.addonStore.manifestURLs {
            guard await model.addonRegistry.manifest(for: manifestURL)?.supports(.wakeController) == true else {
                continue
            }
            _ = await model.addonClients.control(manifestURL).registerWakeTarget(target)
        }
        #endif
    }

    /// While Den is in front, the inbox is drained continuously, each drain held by den-edge until a message lands:
    /// a Play on TV is now-or-never (two minutes), so waiting for the next foreground would miss it. Only the inbox —
    /// the rest stays on foreground.
    private func startInboxPoll() {
        inboxPoll?.cancel()
        // The inbox lives on den-edge: a build with no server has nothing to hold a drain open.
        guard DenEdge.isConfigured() else { return }
        let profile = model.activeProfile
        inboxPoll = profile.runtime.replaceTask(named: "poll.companion") { fence in
            await Self.inboxPolling.run(poll: {
                guard fence.isCurrent else { return .cancelled }
                guard companionLinks.isLinked || model.libraryDevices?.selfPlayKey != nil else { return .unheld }
                return await drainInbox(profile: profile, fence: fence, wait: HeldPoll.wait)
            })
        }
    }

    /// While Den is in front, the library's assistant queue is drained continuously: a request an
    /// assistant sealed to the library is applied here, through the same path a tap on that title takes, and the queue
    /// is acknowledged. Each drain is held by den-edge until a request lands. A TV with no library open, or a den-edge
    /// without the queue, just waits out the poll's cadence.
    private func startAssistantPoll() {
        assistantPoll?.cancel()
        let profile = model.activeProfile
        guard profile.capabilities.acceptsAssistantWrites else { return }
        assistantPoll = profile.runtime.replaceTask(named: "poll.assistant.library") { fence in
            await Self.assistantPolling.run(poll: {
                guard fence.isCurrent else { return .cancelled }
                // A household split into profiles keeps its connections and queue in the household log; Owner's
                // library takes the requests.
                let drainer = if let sessions = model.profileLibrarySessions {
                    await sessions.assistantDrainer(authority: profile.runtimeAuthorityID,
                                                    isCurrent: { fence.isCurrent })
                } else {
                    await profile.librarySync?.assistantDrainer(authority: profile.runtimeAuthorityID,
                                                               isCurrent: { fence.isCurrent })
                }
                guard fence.isCurrent else { return .cancelled }
                guard let drainer else { return .unheld }
                drainer.onApplied = { applied in
                    guard fence.isCurrent else { return }
                    announceAssistant(applied)
                }
                return await drainer.poll(wait: HeldPoll.wait)
            })
        }
    }

    private func startPlaybackReceiptPoll(retry: Bool = false, profile suppliedProfile: ProfileSession? = nil,
                                          authority suppliedAuthority: String? = nil) {
        // UI journeys use deterministic, offline fixture state and exercise this presentation separately in
        // PlaybackReceiptRecoveryNoticeTests. Without a receipt backend, the startup poll resolves as a local-read
        // failure and its global Retry notice steals focus from whichever screen the UI test is driving.
        guard !AppEnvironment.current.isUITesting else { return }
        // Receipts are kept on den-edge; a build with no server has none to drain and nothing to retry.
        guard DenEdge.isConfigured() else { return }
        let profile = suppliedProfile ?? model.activeProfile
        let authority = suppliedAuthority ?? profileRuntimeTaskID
        guard let attempt = playbackReceiptRecovery.begin(authority: authority) else { return }
        playbackReceiptPoll?.cancel()
        guard profile.capabilities.syncsLibrary else {
            playbackReceiptRecovery.resolve(.unavailable, retry: retry, for: attempt)
            return
        }
        playbackReceiptPoll = profile.runtime.replaceTask(named: "poll.playback.receipts") { fence in
            guard fence.isCurrent else { return }
            let outcome = if let sessions = model.profileLibrarySessions {
                await sessions.drainPlaybackReceipts(
                    authority: profile.runtimeAuthorityID, isCurrent: { fence.isCurrent }, retry: retry
                )
            } else {
                await profile.librarySync?.drainPlaybackReceipts(
                    authority: profile.runtimeAuthorityID, isCurrent: { fence.isCurrent }, retry: retry
                ) ?? .pending(.localRead)
            }
            guard fence.isCurrent else { return }
            playbackReceiptRecovery.resolve(outcome, retry: retry, for: attempt)
        }
    }

    /// The TV's own queue, the requests that play (den-spec assistant-v1 §16), drained only while Den is in front and
    /// a play record is live, beside the library's. A play made before Den last came to the foreground is stale.
    private func startAssistantTVPoll() {
        assistantTVPoll?.cancel()
        let profile = model.activeProfile
        guard let authorization = ProfileAssistantWriteAuthorization(profile: profile) else { return }
        assistantTVPoll = profile.runtime.replaceTask(named: "poll.assistant.tv") { fence in
            guard fence.isCurrent, authorization.isCurrent else { return }
            let awake: () -> Date = { [model] in model.awakeSince }
            // This TV's own lane, from its household play key and named as the other devices list it (§16 TV lanes);
            // with no play key yet, the shared TV queue.
            let lane: () -> AssistantLane? = { [model] in
                guard let devices = model.libraryDevices, let key = devices.selfPlayKey else { return nil }
                return AssistantLane(id: Pairing.assistantLane(key), name: devices.selfName)
            }
            let effects = AssistantPlayPath(model: model, router: router, authorization: authorization)
            // As the library queue: on a split household the TV queue and its play records are the household's.
            let drainer = if let sessions = model.profileLibrarySessions {
                await sessions.assistantTVDrainer(effects: effects, lane: lane, awakeSince: awake)
            } else {
                await profile.librarySync?.assistantTVDrainer(effects: effects, lane: lane, awakeSince: awake)
            }
            guard let drainer, fence.isCurrent, authorization.isCurrent else { return }
            drainer.onApplied = { applied in
                guard fence.isCurrent, authorization.isCurrent else { return }
                announceAssistant(applied)
            }
            await Self.assistantPolling.run(poll: {
                guard fence.isCurrent else { return .cancelled }
                guard authorization.isCurrent else { return .unheld }
                return await drainer.poll(wait: HeldPoll.wait)
            })
        }
    }

    /// A quiet line in the companion toast for something an assistant did.
    private func announceAssistant(_ applied: AssistantDrainer.Applied) {
        let inbox = companion ?? CompanionInbox(http: model.http)
        companion = inbox
        inbox.announce(AssistantNotice.text(for: applied))
    }

    /// While Den is in front, the lists an assistant may read are kept published for it (den-spec
    /// assistant-v1 §15): a look every 30 s builds and puts them when the library changed, and every 15 minutes
    /// regardless, so how fresh they are stays honest. A library with no read connection costs the read of the log.
    /// While the player is up only the heartbeat goes out: playback's progress writes change the lists
    /// every few seconds, and the assistant must not rebuild the library behind the player for them.
    private func startAssistantPublishing() {
        assistantPublishing?.cancel()
        let profile = model.activeProfile
        guard profile.capabilities.acceptsAssistantWrites else { return }
        assistantPublishing = profile.runtime.replaceTask(named: "poll.assistant.publishing") { fence in
            while fence.isCurrent, !Task.isCancelled {
                // A household split into profiles keeps its connections in the household log, the lists in Owner's.
                let publisher = if let sessions = model.profileLibrarySessions {
                    await sessions.assistantPublisher()
                } else {
                    await profile.librarySync?.assistantPublisher()
                }
                await publisher?.publish(heartbeatOnly: router.playRoute != nil)
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }

    /// Web edits live in the shared record log; SIMKL credentials deliberately stay on the TV. Poll both
    /// directions while foregrounded so adding Seen/Like/Watchlist on the web reaches SIMKL, and an edit made
    /// directly in SIMKL comes back without requiring a TV restart or a visit to Watchlist. `LibraryLogSync`
    /// and `PushOutbox` serialize overlapping runs, while the trackers' activity watermarks make unchanged
    /// passes cheap.
    ///
    /// Each pass waits on a held read of the log, so an edit on another device syncs within moments. A held read that
    /// times out (25 s) or a poll that isn't held (30 s) syncs only when something asks for it — a tracker retry due,
    /// work the last sync left (`LibraryLogSync.reconciliationDue`) — or the quiet interval has passed: a full sync
    /// every pass staged, delivered and wrote the delivery lease every 25 s on an idle TV, under the player too. A
    /// local edit needs none of this: it schedules its own sync.
    /// A new-episode pass every five minutes while Den is in front (`AppModel.checkNewEpisodes`). Each episode's
    /// source search is held to once per 30 minutes by the monitor, and atlas's dates come from the HTTP cache
    /// within the hour, so most passes ask nothing at all.
    private func startNewEpisodePoll() {
        newEpisodePoll?.cancel()
        let profile = model.activeProfile
        newEpisodePoll = profile.runtime.replaceTask(named: "poll.newEpisodes") { fence in
            while fence.isCurrent, !Task.isCancelled {
                if router.playRoute == nil { await model.checkNewEpisodes() }
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    private func startReconciliationPoll() {
        reconciliationPoll?.cancel()
        let profile = model.activeProfile
        reconciliationPoll = profile.runtime.replaceTask(named: "poll.library.reconciliation") { fence in
            await Self.reconciliationPolling.run(poll: {
                guard fence.isCurrent else { return .cancelled }
                return await model.waitForProfileChanges(profile, wait: HeldPoll.wait)
            }, then: { outcome in
                guard fence.isCurrent else { return }
                let retryDue = await profile.pushOutbox.hasDueWork
                guard fence.isCurrent else { return }
                guard outcome == .changed || retryDue
                    || model.profileLibrariesReconciliationDue(profile, playing: router.playRoute != nil) else { return }
                await model.syncProfileLibraries(profile)
                if retryDue, fence.isCurrent { await syncTrackers(profile) }
            })
        }
    }

    /// Where each Play on TV reports what became of it, posted with the household library's member proof
    /// (den-spec play-results-v1).
    private func playResults(_ profile: ProfileSession) -> PlayResults? {
        if let sessions = model.profileLibrarySessions { return sessions.playResults() }
        return profile.librarySync?.playResults()
    }

    /// Drain the companion inbox into the app's stores (a no-op when no phone is linked). A "Play on
    /// TV" push resolves sources here (RootView owns the sources provider + router). `wait` lets den-edge hold the
    /// drain until a message lands; what the drain was paces the poll (`CompanionInbox.drain`).
    @discardableResult
    private func drainInbox(profile: ProfileSession? = nil, fence: ProfileRuntimeFence? = nil,
                            wait: Int? = nil) async -> HeldPoll.Outcome {
        let profile = profile ?? model.activeProfile
        let fence = fence ?? profile.runtime.fence
        guard fence.isCurrent else { return .cancelled }
        let inbox = companion ?? CompanionInbox(http: model.http)
        companion = inbox
        // Activity messages without a profile id belong to Owner. Play remains active-profile below so Kid and
        // Visitor policy still decide whether a remotely requested title may start on this TV.
        guard let activityLibrary = model.profileCoordinator?.ownerActivityLibrary
                ?? (profile.mode == .owner ? profile.library : nil) else { return .unheld }
        // This TV's household queue (inbox-v1 §5) beside the legacy paired-link queues: any device holding the
        // library plays here and controls that exact player through it.
        var keys = companionLinks.inboxKeys
        var sealKeys = companionLinks.linkKeys
        var playbackOnly: Set<String> = []
        if let playKey = model.libraryDevices?.selfPlayKey {
            let credential = Pairing.linkCredential(playKey)
            keys.append(credential)
            sealKeys[credential] = playKey
            playbackOnly.insert(credential)
        }
        let commandGeneration = model.config.playbackGeneration
        let admission = CompanionPlaybackAdmission(
            fence: fence, router: router, allowed: { model.config.permitsPlayback(generation: commandGeneration) },
            parentalBlocks: { await model.parentalBlocks($0) },
            resolve: { await model.remotePlayRoute(for: $0) },
            didPlay: { model.libraryDevices?.markPlayed(); model.librarySync?.scheduleSync() },
            results: playResults(profile))
        return await inbox.drain(keys: keys, sealKeys: sealKeys, playbackOnly: playbackOnly,
                                 addonStore: model.addonStore, library: activityLibrary, wait: wait,
                                 canApply: { fence.isCurrent },
                                 allowsPlayback: { admission.acceptsPlayback },
                                 onBlockedPlay: { admission.blocked($0) },
                                 allowsHouseholdKeys: { profile.mode == .owner },
                                 onPlay: { await admission.play($0) },
                                 onTransport: { router.applyRemotePlayback($0) },
                                 blocksPlay: { await admission.blocks($0) }, results: admission.results,
                                 onTMDBKey: { key in
                                     AppSecrets.secureStore.set(key, for: .tmdbAPIKey)
                                     model.reloadDiscovery()   // apply the new key without a restart (UX-03)
                                 },
                                 onAPIKey: { service, key in
                                     // BYO metadata-service keys the companion can set (whitelisted in InboxClient).
                                     // Store in the Keychain + rebuild the provider so it applies without a restart.
                                     switch service {
                                     case "omdb":
                                         AppSecrets.secureStore.set(key, for: .omdbAPIKey)
                                         model.reloadRatings()
                                     case "doesthedogdie":
                                         AppSecrets.secureStore.set(key, for: .doesTheDogDieKey)
                                         model.reloadContentWarnings()
                                     default: break
                                     }
                                 },
                                 onDevice: { key, name, deviceID in
                                     companionLinks.identify(key, name: name, deviceID: deviceID)
                                 })
    }

    /// The record log: what other TVs and the web changed — the library, settings, keys and addons — comes in,
    /// and what this TV changed goes out.
    private func pullCompanion(_ profile: ProfileSession? = nil) async {
        await model.syncProfileLibraries(profile ?? model.activeProfile)
    }

    private var tabs: some View {
        TabView(selection: $router.selection) {
            ForEach(AppTab.allCases) { tab in
                NavigationStack(path: path(for: tab)) {
                    screen(for: tab)
                        // The session, not only the profile: a policy refresh reopens the same profile as a new
                        // session, and rows fetched under the old policy must not stay on screen.
                        .id(model.activeProfile.runtimeInstanceID)
                        .denDestinations()
                }
                // A hidden tab's billboard lets go of its trailers and 4K art (`FeaturedHero`).
                .environment(\.tabOnScreen, router.selection == tab.rawValue)
                .tabItem {
                    if tab.isIconOnly {
                        Image(systemName: tab.systemImage).accessibilityLabel(tab.title)   // Search = just the 🔍 glass
                    } else {
                        Label(tab.title, systemImage: tab.systemImage)
                    }
                }
                .tag(tab.rawValue)
            }
            if model.profileCoordinator?.showsSwitcher == true {
                NavigationStack {
                    ProfileSwitcherView().performanceRoute(.other)
                }
                .tabItem {
                    Image(systemName: activeProfileSymbol)
                        .accessibilityLabel("\(activeProfileName) profile")
                }
                .tag(Router.profilesTag)
                .accessibilityIdentifier("active_profile_control")
            }

            NavigationStack(path: $router.settingsPath) {
                SettingsView()
                    .performanceRoute(.settings)
                    .denDestinations()   // a held SIMKL removal opens its title
                    .navigationDestination(for: ServiceCountryRoute.self) { route in
                        CountryServicesView(route: route).logScreen("settings services \(route.code)")
                            .performanceRoute(.settings)
                    }
                    .navigationDestination(for: SettingsRoute.self) { route in
                        SettingsDestination(route: route).logScreen("settings \(route.rawValue)")
                            .performanceRoute(.settings)
                    }
            }
            .tabItem { Image(systemName: "gearshape").accessibilityLabel("Settings") }
            .tag(Router.settingsTag)
        }
        .environment(model)
        .environment(router)
        .environment(companionLinks)
        // Derived from the SAME binding that presents the cover below. FeaturedHero uses this value to
        // cancel its rotation task (including trailer resolve + prepare), rather than trusting a router
        // captured by a retained view task underneath the presentation.
        .environment(\.billboardBackgroundWorkAllowed,
                     BillboardBackgroundWork.allowed(playerPresented: router.playRoute != nil))
        // Immersive player over the tabs (no tab bar showing through).
        .fullScreenCover(item: $router.playRoute) { route in
            // A cover presents in a new context — re-inject the environment it needs.
            PlayerView(candidates: route.candidates, startAt: route.startAt,
                       playTraceID: route.logID, routeID: route.id,
                       title: route.title, year: route.year, mediaID: route.mediaID,
                       seasonNumber: route.seasonNumber, episodeNumber: route.episodeNumber,
                       seriesItem: route.seriesItem, episodeStillPath: route.episodeStillPath,
                       bingeGroup: route.bingeGroup,
                       episodeTitle: route.episodeTitle, episodeOverview: route.episodeOverview,
                       airDate: route.airDate, headers: route.headers, streamLabels: route.streamLabels,
                       streamMetadata: route.streamMetadata,
                       streamPresentations: route.streamPresentations,
                       streamControls: route.streamControls,
                       hearthPlaybackSources: route.hearthPlaybackSources,
                       hearthPlaybackReadiness: route.hearthPlaybackReadiness,
                       hearthContinuityID: route.hearthContinuityID,
                       streamBingeGroups: route.streamBingeGroups, playResults: route.results,
                       addonVideo: route.addonVideo, addonIsLive: route.addonIsLive,
                       addonSubtitles: route.addonSubtitles,
                       firstSourceIsViewers: route.firstSourceIsViewers,
                       expectedRuntime: route.expectedRuntime)
                .environment(model)
                .environment(router)
        }
        .accessibilityIdentifier("main_tabbar")
        .parentalUnlockPrompt(router: router, app: model)
        .episodeLimitMessage(router: router, app: model)
        .alert("Progress not saved", isPresented: dismissedProgressPresented) {
            Button("Try Again") { router.retryDismissedProgress() }
                .disabled(!router.dismissedProgressRetryAvailable)
                .accessibilityIdentifier("tvos_dismissed_progress_retry")
            Button("Leave Unsaved", role: .destructive) { router.abandonDismissedProgress() }
                .accessibilityIdentifier("tvos_dismissed_progress_abandon")
        } message: {
            Text("Your progress couldn’t be saved. Try again before continuing.")
        }
        .toast($connectionNotice, seconds: 6, accessibilityID: "connection_notice")
        .toast($model.credentialNotice, seconds: 8, accessibilityID: "credential_notice")
        // Two-stage Menu floor: pushed views pop explicitly, a non-Home root returns to Home, and only Home's
        // root defers to the system exit. The explicit pop covers programmatic URL pushes on tvOS.
        .onExitCommand(perform: exitToHomeAction)
        .onAppear { [model, router] in
            TopShelfSnapshotStore.shared.setRecoveryPublisher { [weak model, weak router] in
                guard let model, let router, router.contentAllowed else { return }
                await model.publishCurrentTopShelf()
            }
            sharePlay.start()
            router.setSettingsAuthority(settingsRouteAuthority)
            // Before any deep link: every play of a title passes the parental limit.
            router.parentalGate = { [model] id in await model.parentalBlocks(id) }
            router.episodeLimitReached = { [model] in model.activeProfile.episodeLimit?.isReached() == true }
            if let link = AppEnvironment.current.startupDeepLink ?? openOnAppear {
                handleURL(link)
            }
        }
        .onChange(of: settingsRouteAuthority) { _, authority in
            router.setSettingsAuthority(authority)
        }
        // Playing a followed title takes it off Home's follows row, however the play was started.
        .onChange(of: router.playRoute?.mediaID) { _, id in
            if let id { model.followUpdates.opened(id, model) }
        }
        .onOpenURL { handleURL($0) }
    }

    private var dismissedProgressPresented: Binding<Bool> {
        Binding(
            get: { router.dismissedProgressRecoveryPresented },
            // Alert actions dismiss the system presentation. Retry retains the receipt until durable acceptance;
            // only the explicit destructive action abandons it.
            set: { _ in }
        )
    }

    /// The Menu handler for the tab shell. It explicitly pops a pushed route, returns a non-Home root to Home,
    /// and returns `nil` only at Home's root so the system can exit.
    private var exitToHomeAction: (() -> Void)? {
        // A programmatic URL push can replace Settings and publish a path in one observation turn. On tvOS the
        // optional ancestor exit handler then receives Menu without NavigationStack performing its default pop,
        // so make the same single-level transition explicit for every active stack.
        if !selectedTabIsAtRoot { return { router.popSelectedPath() } }
        guard router.selection != AppTab.home.rawValue else { return nil }
        return { router.selection = AppTab.home.rawValue }
    }

    private var selectedTabIsAtRoot: Bool {
        if router.selection == Router.settingsTag { return router.settingsPath.isEmpty }
        if router.selection == Router.profilesTag { return true }
        guard let tab = AppTab(rawValue: router.selection) else { return true }
        return path(for: tab).wrappedValue.isEmpty
    }

    private var activeProfileName: String {
        switch model.activeProfile.mode {
        case .owner: "Owner"
        case .kid: "Kid"
        case .visitor: "Visitor"
        }
    }

    private var activeProfileSymbol: String {
        switch model.activeProfile.mode {
        case .owner: "person.crop.circle"
        case .kid: "figure.2.and.child.holdinghands"
        case .visitor: "person.crop.circle.badge.clock"
        }
    }

    private var profileRuntimeReady: Bool {
        !model.profileActivationPending && model.profileCoordinator?.runtimeReady != false
    }

    private var settingsRouteAuthority: SettingsRouteAuthority {
        let profile = model.activeProfile
        return SettingsRouteAuthority(
            runtimeAuthorityID: profile.runtimeAuthorityID,
            mode: profile.mode,
            isPersistentKid: model.activeKidPolicyRouteAvailable,
            kidSettingsAuthorized: !model.parentalControls.hasPIN || model.parentalControls.settingsUnlocked,
            trackerManagementAvailable: profile.capabilities.writesTrackers
        )
    }

    /// Readiness is part of the task identity because launch holds the shell closed while config resolves. The
    /// object id is significant too: a policy/key refresh reopens the same logical profile in a new session after
    /// fencing the old runtime, so every profile-owned background loop must restart for that replacement.
    private var profileRuntimeTaskID: String {
        "\(model.activeProfile.identity.rawValue):\(model.activeProfile.runtimeInstanceID):"
            + "\(profileRuntimeReady):\(router.contentGeneration)"
    }

    /// Household management is not part of a Visitor session. A launch URL received while a remembered profile
    /// is still resolving is dropped as well, rather than briefly routing through the provisional Owner shell.
    private func handleURL(_ url: URL) {
        guard !model.profileActivationPending else { return }
        router.handle(url)
    }

    private func path(for tab: AppTab) -> Binding<NavigationPath> {
        switch tab {
        case .home: return $router.homePath
        case .movies: return $router.moviesPath
        case .series: return $router.seriesPath
        case .search: return $router.searchPath
        case .watchlist: return $router.watchlistPath
        }
    }

    @ViewBuilder
    private func screen(for tab: AppTab) -> some View {
        switch tab {
        // `.equatable()`: a tab's screen takes nothing from Root but its kind, so Root re-evaluating (a router or
        // model change anywhere) must not redraw every mounted tab — it did, under a pushed title page too. What
        // each screen reads from the environment and its own state still redraws it.
        case .home: HomeView().equatable().performanceRoute(.home)
        case .movies: BrowseView(kind: .movies).equatable().performanceRoute(.movies)
        case .series: BrowseView(kind: .series).equatable().performanceRoute(.series)
        case .search: SearchView().equatable().performanceRoute(.search)
        case .watchlist: WatchlistView().equatable().performanceRoute(.watchlist)
        }
    }
}

/// A standing, focusable recovery action for a failed exact-approval control read. Kept separate from RootView so
/// its placement and accessibility contract can be checked without booting the entire shell.
struct ProfileApprovalRefreshNotice: View {
    static let accessibilityID = "profile_approval_refresh_notice"
    static let bottomClearance: CGFloat = 310
    var bottomClearance: CGFloat = Self.bottomClearance
    let retry: () -> Void

    static func isVisible(updateRequirement: UpdateRequirement, refreshFailed: Bool) -> Bool {
        updateRequirement != .hard && refreshFailed
    }

    var body: some View {
        HStack(spacing: 18) {
            Label("Couldn’t verify updated Kid approvals. Current access is unchanged.",
                  systemImage: "exclamationmark.arrow.triangle.2.circlepath")
            Button("Retry", action: retry)
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 24).padding(.vertical, 12)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.bottom, bottomClearance)
        .accessibilityIdentifier(Self.accessibilityID)
    }
}

enum TVStandingNoticeLayout {
    static let spacing: CGFloat = 16
    /// Download, companion and offline toasts occupy the first 230 points above the bottom edge.
    static let bottomClearance: CGFloat = 250
}

extension HomeView: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { true }
}

extension BrowseView: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.kind == rhs.kind }
}

extension SearchView: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { true }
}

extension WatchlistView: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { true }
}
#Preview {
    RootView()
}
