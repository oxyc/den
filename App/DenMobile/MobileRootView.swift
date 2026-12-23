import DenKit
import DenLibraryClient
import Observation
import SwiftUI
import UIKit

// The root contains the mutually exclusive startup, pairing, recovery, and authenticated application gates.
// swiftlint:disable file_length

struct MobileRootView: View {
    let state: MobileAppState
    let router: MobileRouter
    @Environment(\.scenePhase) private var scenePhase
    @State private var performanceSceneID = UUID()

    init(state: MobileAppState, router: MobileRouter = MobileRouter()) {
        self.state = state
        self.router = router
    }

    var body: some View {
        ZStack {
            Group {
                if !state.didStart {
                    Color.clear
                } else if (state.sessionState == .unavailable || state.sessionState == .corrupt)
                            && !state.isContinuingLocally {
                    MobileSessionRecoveryView(state: state)
                } else if state.sessionState == .missing && !state.isContinuingLocally {
                    MobilePairingView(state: state)
                } else if state.sessionState == .available && !state.isContinuingLocally {
                    MobilePairedLibraryGate(state: state)
                } else if let library = state.library {
                    MobileShell(state: state, library: library, router: router)
                } else if let message = state.startupError {
                    ContentUnavailableView {
                        Label("Library unavailable", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Retry") { Task { await state.retry() } }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    Color.clear
                }
            }

            // Mount the destination first, then dissolve the completed logo above it. Keeping this overlay at
            // one stable identity also prevents the startup gates from producing a one-frame logo/background cut.
            if startupOverlayVisible {
                MobileHomeLaunchPlaceholder()
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .animation(.easeOut(duration: 0.32), value: startupOverlayVisible)
        // Den Web's palette is an app-level contract, including startup, pairing and recovery. Keeping these
        // modifiers at the root also prevents a visible light-to-dark flash while the active library is opening.
        .toggleStyle(.denSettings)
        .tint(MobileTheme.accent)
        .allowsHitTesting(!state.householdKeyRotationInFlight)
        .preferredColorScheme(.dark)
        .environment(\.locale, Locale(identifier: effectiveInterfaceLanguage.localeIdentifier))
        .background(MobileTheme.background.ignoresSafeArea())
        .overlay(alignment: .bottom) {
            if let session = state.pairedLibrarySession {
                PlaybackReceiptRecoveryNotice(
                    state: session.playbackReceiptRecovery,
                    locale: Locale(identifier: effectiveInterfaceLanguage.localeIdentifier),
                    taskID: "\(ObjectIdentifier(session)):\(session.playbackReceiptNoticeGeneration):"
                        + "\(session.playbackReceiptRecovery)"
                ) {
                    session.retryPlaybackReceipts()
                } dismiss: {
                    session.dismissPlaybackReceiptRecovery()
                }
            }
        }
        .task {
            await state.start()
            MobileRemoteActivityCoordinator.shared.start(state: state)
            DenSharePlayCenter.shared.start { activity, isCurrent in
                await state.joinSharePlay(activity, isCurrent: isCurrent)
            }
            state.setPresentationActive(scenePhase == .active)
            sceneWiring.reconcileStartup(performanceSceneID)
        }
        .onChange(of: launchDestination, initial: true) { _, destination in
            if destination.reportsSettled { MobileLaunchTelemetry.shared.report(.settled, route: .other) }
        }
        .task(id: startupOverlayVisible) {
            guard !startupOverlayVisible else { return }
            // First content gets the CPU. Build AVKit's controller/overlay hierarchy once during the following
            // idle beat so opening the first stream does not pay that work inside the fullscreen transition.
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard !Task.isCancelled, !startupOverlayVisible else { return }
            MobileAVPlayerSurfacePool.shared.prewarm()
        }
        .onOpenURL { url in
            MobileAppRuntime.shared.route(url)
        }
        .onContinueUserActivity("fi.oxy.den.media") { activity in
            guard let raw = activity.userInfo?["url"] as? String, let url = URL(string: raw) else { return }
            MobileAppRuntime.shared.route(url)
        }
        .onChange(of: effectiveInterfaceLanguage, initial: true) { _, language in
            state.setInterfaceLanguage(language)
        }
        .onChange(of: state.pairedLibrarySession?.playbackPreferences?.watchRegion, initial: true) { _, region in
            state.setWatchRegion(region)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            PerformanceAudit.memoryWarning()
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard let aggregatePhase = sceneWiring.phaseChanged(performanceSceneID, to: phase) else { return }
            if aggregatePhase == .background {
                PerformanceAudit.report(journey: .memory, stage: .background)
                state.setPresentationActive(false)
                return
            }
            if aggregatePhase == .inactive {
                return
            }
            guard aggregatePhase == .active else { return }
            FailureAudit.resume()
            state.setPresentationActive(true)
            state.retryExternalContentRetirementIfNeeded()
            state.retrySessionAccess()
            // A suspended app hears no path update, so a move to another network while away goes unseen. Not at
            // launch: startup refreshes the routes itself, and a refresh replaces one under way.
            if state.didStart { state.networkChanged() }
            Task {
                await state.retryRetiredDiagnosticsCleanupIfNeeded()
                // The TV's current state reaches the card first: it is wrong for as long as Den was suspended.
                await MobileRemoteActivityCoordinator.shared.wake(state: state, reason: "foreground", foreground: true)
                await state.refresh()
                await state.checkHouseholdKeyRotationRecovery()
            }
        }
        .onDisappear {
            sceneWiring.remove(performanceSceneID)
        }
    }

    private var startupOverlayVisible: Bool {
        guard state.didStart else { return true }
        if (state.sessionState == .unavailable || state.sessionState == .corrupt)
            && !state.isContinuingLocally { return false }
        if state.sessionState == .missing && !state.isContinuingLocally { return false }
        if state.sessionState == .available && !state.isContinuingLocally {
            if state.householdOpenError != nil { return false }
            guard let session = state.pairedLibrarySession else { return true }
            if session.status == .profileSelectionRequired { return session.isSelectingProfile }
            return session.status == .opening
                || session.status == .checkingHousehold
                || session.status == .syncingLegacyLibrary
        }
        if state.library != nil || state.startupError != nil { return false }
        return true
    }

    private var launchDestination: MobileLaunchDestination {
        MobileLaunchSnapshot(
            didStart: state.didStart, sessionState: state.sessionState,
            isContinuingLocally: state.isContinuingLocally, hasLibrary: state.library != nil,
            hasStartupError: state.startupError != nil, hasHouseholdOpenError: state.householdOpenError != nil,
            hasPairedSession: state.pairedLibrarySession != nil,
            pairedStatus: state.pairedLibrarySession?.status,
            isSelectingProfile: state.pairedLibrarySession?.isSelectingProfile ?? false
        ).destination
    }

    private var effectiveInterfaceLanguage: InterfaceLanguage {
#if DEBUG
        if let testingLanguage = MobileProductionSmokeFixture.interfaceLanguage() { return testingLanguage }
#endif
        return state.pairedLibrarySession?.presentationInterfaceLanguage ?? .english
    }

    private var sceneWiring: MobileRootSceneWiring {
        MobileRootSceneWiring(
            lifecycle: .shared,
            setPresentationActive: { state.setPresentationActive($0) }
        )
    }
}

/// Production wiring shared by every root. Aggregate transitions own shared presentation writes; the only delayed
/// per-root write is fenced by the lifecycle's current owner identity so stale or background roots cannot publish.
@MainActor
struct MobileRootSceneWiring {
    let lifecycle: MobilePerformanceLifecycle
    let setPresentationActive: (Bool) -> Void

    func reconcileStartup(_ scene: UUID) {
        guard let active = lifecycle.startupPresentationActive(for: scene) else { return }
        setPresentationActive(active)
    }

    func phaseChanged(_ scene: UUID, to phase: ScenePhase) -> ScenePhase? {
        guard lifecycle.scenePhaseChanged(scene, to: phase), let aggregate = lifecycle.aggregatePhase else {
            return nil
        }
        setPresentationActive(aggregate == .active)
        return aggregate
    }

    func remove(_ scene: UUID) {
        guard lifecycle.removeScene(scene) else { return }
        setPresentationActive(lifecycle.aggregatePhase == .active)
    }
}

enum MobileLaunchDestination: Equatable {
    case pending, home, pairing, recovery, profileSelection, householdFailure, startupFailure

    var reportsSettled: Bool {
        switch self {
        case .pairing, .recovery, .profileSelection, .householdFailure, .startupFailure: true
        case .pending, .home: false
        }
    }

}

struct MobileLaunchSnapshot {
    let didStart: Bool
    let sessionState: MobileAppState.SessionState
    let isContinuingLocally: Bool
    let hasLibrary: Bool
    let hasStartupError: Bool
    let hasHouseholdOpenError: Bool
    let hasPairedSession: Bool
    let pairedStatus: PairedLibrarySession.Status?
    let isSelectingProfile: Bool

    var destination: MobileLaunchDestination {
        guard didStart else { return .pending }
        guard !isContinuingLocally else { return localDestination }
        switch sessionState {
        case .missing: return .pairing
        case .unavailable, .corrupt: return .recovery
        case .available: return pairedDestination
        case .loading: return .pending
        }
    }

    private var localDestination: MobileLaunchDestination {
        if hasLibrary { return .home }
        return hasStartupError ? .startupFailure : .pending
    }

    private var pairedDestination: MobileLaunchDestination {
        if hasHouseholdOpenError { return .householdFailure }
        guard hasPairedSession, let pairedStatus else { return .pending }
        switch pairedStatus {
        case .ready: return hasLibrary ? .home : .householdFailure
        case .profileSelectionRequired: return isSelectingProfile ? .pending : .profileSelection
        case .opening, .checkingHousehold, .syncingLegacyLibrary: return .pending
        case .invalidProfileDirectory, .unavailable, .updateRequired, .moved: return .householdFailure
        }
    }
}

struct MobileFoundationStatusView: View {
    let state: MobileAppState
    @State private var isConfirmingForget = false
    @State private var profilePresentation = MobileProfilePresentation()
    @State private var pendingAddonRemoval: PairedAddonApprovalStore.Installed?
    @Environment(\.locale) private var locale

    var body: some View {
        List {
            if state.householdKeyRotationSucceeded {
                Section("Library key reset") {
                    Label("Pair your other devices again", systemImage: "checkmark.shield.fill")
                        .foregroundStyle(.green)
                    if let paired = readySession, let recovery = paired.recoveryCodes() {
                        NavigationLink {
                            MobileRecoveryCodeView(
                                service: recovery,
                                authorizationID: paired.recoveryAuthorizationID ?? ""
                            )
                        } label: {
                            Label("Make a New Recovery Code", systemImage: "key.viewfinder")
                        }
                        .accessibilityIdentifier("mobile_rotation_new_recovery_code")
                    } else {
                        Text("Select the Owner profile to make a new recovery code.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let paired = readySession {
                if let active = paired.activeProfile, !paired.profileChoices.isEmpty {
                    Section("Profile") {
                        LabeledContent {
                            Text(profileName(active))
                                .accessibilityIdentifier(
                                    MobileProfileAccessibilityIdentifier.settingsActive(active)
                                )
                        } label: {
                            Label("Watching as", systemImage: "person.crop.circle")
                        }
                        Button {
                            profilePresentation.isPresented = true
                        } label: {
                            Label("Switch profile", systemImage: "person.2")
                        }
                        .accessibilityIdentifier("settings_switch_profile")
                        if active.role == .owner {
                            NavigationLink {
                                MobileProfilesView(session: paired)
                            } label: {
                                Label("Manage profiles", systemImage: "person.2")
                            }
                            .accessibilityIdentifier("mobile_manage_profiles")
                        }
                    }
                }
                if paired.activeProfile?.role == .visitor {
                    Section("Visitor") {
                        Label("Activity stays on this device until you switch profiles.",
                              systemImage: "hand.raised.fill")
                        Text("Visitor cannot manage household connections, downloads, assistants, or trackers.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("mobile_visitor_privacy")
                } else if let library = paired.library {
                    MobilePlaybackPreferencesView(session: paired, library: library)
                    MobileContentPreferencesView(
                        session: paired, library: library, client: state.discoveryClient
                    )
                    if let profile = MobileFollowUpdateNotifications.profileKey(paired) {
                        MobileFollowNotificationPreferencesView(profile: profile)
                            .id(profile)
                    }
                }
                if let library = paired.library {
                    MobilePlaybackStatusView(state: state, session: paired, library: library)
                }
                if paired.canManageDevices, !paired.pendingAddonApprovals.isEmpty {
                    Section("Plugin approvals") {
                        ForEach(paired.pendingAddonApprovals) { offer in
                            VStack(alignment: .leading, spacing: 10) {
                                Label(offer.host, systemImage: "puzzlepiece.extension")
                                    .font(.headline)
                                Text("A linked device offered this plugin. It cannot see title lookups or provide playback until you approve it here.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                HStack {
                                    Button("Approve") { Task { await paired.approveAddon(offer.id) } }
                                        .buttonStyle(.borderedProminent)
                                    Button("Decline", role: .destructive) {
                                        Task { await paired.declineAddon(offer.id) }
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .accessibilityIdentifier("mobile_plugin_offer_\(offer.id)")
                        }
                    }
                }
                if paired.canManageDevices, !paired.installedAddons.isEmpty {
                    Section("Installed plugins") {
                        ForEach(paired.installedAddons) { addon in
                            HStack {
                                Label(addon.host, systemImage: "puzzlepiece.extension")
                                Spacer()
                                Button("Remove", role: .destructive) {
                                    pendingAddonRemoval = addon
                                }
                            }
                        }
                    }
                }
                Section("Connections") {
                    if paired.canManageDevices {
                        NavigationLink {
                            MobileServersView(session: paired)
                        } label: {
                            LabeledContent("Media servers", value: paired.serverConnections.count.formatted())
                        }
                        .accessibilityIdentifier("mobile_servers_link")
                        NavigationLink {
                            MobileAddonActivitySettingsView(state: state)
                        } label: {
                            Label("Activity sharing", systemImage: "arrow.up.forward.app")
                        }
                        .accessibilityIdentifier("mobile_addon_activity_link")
                    }
                    if paired.canManageTrackers, let library = paired.library {
                        NavigationLink {
                            MobileTrackersView(session: paired, library: library)
                        } label: {
                            LabeledContent(
                                "Trackers", value: MobileLocalization.string("Manage", locale: locale)
                            )
                        }
                        .accessibilityIdentifier("mobile_trackers_link")
                    }
                }
            }
            if let session = state.householdSession {
                Section {
                    switch session.origin {
                    case .paired:
                        LabeledContent("Linked through", value: session.pairedHost ?? "Linked device")
                        Label("Pairing keys protected in this device’s Keychain", systemImage: "lock.fill")
                    case .recovered:
                        LabeledContent("Library access", value: "Recovery code")
                        Label("Recovered library key protected in this device’s Keychain", systemImage: "lock.fill")
                    case .rotatedOnDevice:
                        LabeledContent("Library access", value: "Reset on this device")
                        Label("Rotated library key protected in this device’s Keychain", systemImage: "lock.fill")
                    }
                    if let paired = state.pairedLibrarySession {
                        NavigationLink {
                            MobileDevicesView(state: state, session: paired)
                        } label: {
                            LabeledContent {
                                Text(paired.devices.count, format: .number)
                            } label: {
                                Label("Linked devices", systemImage: "rectangle.connected.to.line.below")
                            }
                        }
                    }
                    if state.isContinuingLocally {
                        Button("Use linked household library") { state.useHouseholdLibrary() }
                    }
                    if let paired = readySession, let credentialHandoff = MobileCredentialHandoffPresentation.current(paired),
                       let guestHandoff = GuestManagementHandoff.url, let pinHandoff = OwnerPINManagementHandoff.url {
                        Link(destination: guestHandoff) {
                            Label("Manage guests on the web", systemImage: "person.badge.plus")
                        }
                        .accessibilityIdentifier("mobile_guest_management_handoff")
                        Text("In a browser linked to this household, open Settings › Sharing to invite, extend, limit, relink, or revoke a guest.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Link(destination: pinHandoff) {
                            Label("Manage Owner PIN on the web", systemImage: "safari")
                        }
                        .accessibilityIdentifier("mobile_owner_pin_management_handoff")
                        Text(LocalizedStringKey(
                            "In a browser linked to this household, open Settings › Content to set or change the "
                            + "Owner PIN. Removal is shown only when allowed."
                        ))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("A forgotten PIN still requires the current PIN; household access is not PIN-recovery authority.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        MobileCredentialHandoffs(presentation: credentialHandoff)
                    }
                    if let paired = readySession, paired.canManageDevices {
                        NavigationLink {
                            MobileAssistantsView(session: paired)
                        } label: {
                            Label("Assistants", systemImage: "sparkles")
                        }
                        .accessibilityIdentifier("mobile_assistants_link")
                    }
                    Button("Forget this household", role: .destructive) { isConfirmingForget = true }
                        .disabled(state.householdKeyRotationBlocksForgetting)
                } header: {
                    Text("Household")
                } footer: {
                    Text(householdFooter)
                }
            } else if state.sessionState == .missing {
                Section("Household") {
                    Button {
                        state.showPairing()
                    } label: {
                        Label("Link to a household", systemImage: "link")
                    }
                    NavigationLink {
                        MobileRecoveryRedeemView(state: state)
                    } label: {
                        Label("Open with a recovery code", systemImage: "key.viewfinder")
                    }
                }
            } else if state.sessionState == .unavailable || state.sessionState == .corrupt {
                Section("Household") {
                    Button {
                        state.showSessionRecovery()
                    } label: {
                        Label("Review secure session", systemImage: "exclamationmark.shield")
                    }
                }
            }
            if state.householdSession == nil || state.isContinuingLocally {
                Section("Local-only playback") {
                    NavigationLink {
                        MobileLocalAddonsView(state: state)
                    } label: {
                        Label("Add-ons", systemImage: "puzzlepiece.extension")
                    }
                    .accessibilityIdentifier("mobile_local_addons_link")
                    NavigationLink {
                        MobileAddonActivitySettingsView(state: state)
                    } label: {
                        Label("Activity sharing", systemImage: "arrow.up.forward.app")
                    }
                    .accessibilityIdentifier("mobile_local_addon_activity_link")
                }
            }
            Section("On this device") {
                Label(state.isContinuingLocally ? "Protected local-only library" : "Protected household library cache",
                      systemImage: "lock.fill")
                Label("Shared Den library engine", systemImage: "arrow.triangle.2.circlepath")
            }
            Section("About") {
                MobileLegalLinks()
                LabeledContent("Version", value: appVersion)
                LabeledContent("DenKit", value: DenKit.version)
                VStack(alignment: .leading, spacing: 12) {
                    Image("TMDBLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(height: 18)
                        .accessibilityLabel("The Movie Database (TMDB)")
                    Text("This product uses TMDB and the TMDB APIs but is not endorsed, certified, or otherwise approved by TMDB.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Link("Visit themoviedb.org", destination: URL(string: "https://www.themoviedb.org")!)
                }
                .padding(.vertical, 6)
                .accessibilityIdentifier("mobile_tmdb_attribution")
                // Episode release dates come from TVmaze through den-atlas (CC BY-SA 4.0).
                VStack(alignment: .leading, spacing: 6) {
                    Text("TV schedule data from TVmaze.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let url = SourceCredits.tvmaze.url {
                        Link("TVmaze", destination: url)
                    }
                }
                .accessibilityIdentifier("mobile_tvmaze_attribution")
            }
            Section {
                Text(
                    "On-device playback uses Apple-compatible releases for native controls, AirPlay and Picture in Picture. "
                        + "Remote Play appears only when an authorized linked TV is available."
                )
                    .foregroundStyle(.secondary)
            }
            if let notice = state.sessionNotice {
                Section { Label(notice, systemImage: "exclamationmark.triangle") }
            }
        }
        .accessibilityIdentifier("mobile_settings")
        .navigationTitle("Settings")
        .mobileProfilePresenter(session: profileSession, presentation: profilePresentation)
        .confirmationDialog(
            "Forget this household?",
            isPresented: $isConfirmingForget,
            titleVisibility: .visible
        ) {
            Button("Forget Household", role: .destructive) { state.forgetHousehold() }
                .disabled(state.householdKeyRotationBlocksForgetting)
        } message: {
            Text("You’ll need a new link code to connect this device again. Your separate local-only library stays here.")
        }
        .confirmationDialog(
            "Remove this household plugin?",
            isPresented: Binding(
                get: { pendingAddonRemoval != nil },
                set: { if !$0 { pendingAddonRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove Plugin", role: .destructive) {
                guard let addon = pendingAddonRemoval, let session = readySession,
                      session.installedAddons.contains(where: { $0.id == addon.id }) else {
                    pendingAddonRemoval = nil
                    return
                }
                pendingAddonRemoval = nil
                Task { await session.revokeAddon(addon.id) }
            }
        } message: {
            Text("This removes the plugin from the household on every linked device. It must be approved again before it can provide playback sources.")
        }
    }

    private var profileSession: PairedLibrarySession? {
        guard let session = readySession, session.activeProfile != nil,
              !session.profileChoices.isEmpty else { return nil }
        return session
    }

    private var readySession: PairedLibrarySession? {
        guard let session = state.pairedLibrarySession, session.status == .ready else { return nil }
        return session
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    }

    private func profileName(_ profile: PairedProfileChoice) -> String {
        AppLocalization.profileName(
            profile.name, defaultKey: profile.role == .owner ? "Owner"
                : (profile.role == .visitor ? "Visitor" : "Kids"), locale: locale
        )
    }

    private var householdFooter: String {
        if state.isContinuingLocally {
            return "This local-only library is separate and is never imported into the linked household automatically."
        }
        return "Legacy households sync encrypted activity through den-edge. Profile households stay closed until you select a profile."
    }
}

/// The exact mobile presentation admission for household credential handoffs. Capturing this as one value keeps
/// both links under the same live authority and retires them synchronously as soon as profile replacement begins.
struct MobileCredentialHandoffPresentation: Equatable {
    static let appleTVAccessLabel = "Manage Apple TV away-from-home access on the web"
    static let appleTVAccessHint = "This manages Apple TV away-from-home access. It does not change this installed phone’s access token."

    let metadataURL: URL
    let appleTVAccessURL: URL

    /// Nil when the session may not manage credentials, or when the build names no Den on the web to manage them on.
    @MainActor
    static func current(_ session: PairedLibrarySession?, origin: URL? = DenWeb.origin) -> Self? {
        guard let session, admitted(
            isReady: session.status == .ready,
            canManageDevices: session.canManageDevices,
            isSelectingProfile: session.isSelectingProfile
        ), let metadataURL = DenWeb.settings(HouseholdCredentialManagementHandoff.metadataSection, origin: origin),
              let appleTVAccessURL = DenWeb.settings(HouseholdCredentialManagementHandoff.appleTVAccessSection,
                                                     origin: origin) else { return nil }
        return Self(metadataURL: metadataURL, appleTVAccessURL: appleTVAccessURL)
    }

    static func admitted(isReady: Bool, canManageDevices: Bool, isSelectingProfile: Bool) -> Bool {
        isReady && canManageDevices && !isSelectingProfile
    }
}

struct MobileCredentialHandoffs: View {
    let presentation: MobileCredentialHandoffPresentation

    var body: some View {
        Link(destination: presentation.metadataURL) {
            Label("Manage metadata providers on the web", systemImage: "safari")
        }
        .accessibilityIdentifier("mobile_metadata_credentials_handoff")
        Text("Household metadata providers are managed in Den Web and already supply this phone through its linked household.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        Link(destination: presentation.appleTVAccessURL) {
            Label {
                Text(LocalizedStringKey(MobileCredentialHandoffPresentation.appleTVAccessLabel))
            } icon: {
                Image(systemName: "safari")
            }
        }
        .accessibilityIdentifier("mobile_apple_tv_access_handoff")
        .accessibilityHint(Text(LocalizedStringKey(MobileCredentialHandoffPresentation.appleTVAccessHint)))
        Text("This manages Apple TV away-from-home access. It does not change this installed phone’s access token.")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}

private struct MobilePairedLibraryGate: View {
    let state: MobileAppState
    @State private var isConfirmingForget = false

    var body: some View {
        if let session = state.pairedLibrarySession, session.status == .ready, let library = session.library {
            MobileShell(state: state, library: library)
        } else if let session = state.pairedLibrarySession, case .updateRequired = session.status {
            MobileLibraryUpdateRequiredView { state.continueLocally() }
        } else if let session = state.pairedLibrarySession, session.status == .profileSelectionRequired,
                  session.isSelectingProfile {
            Color.clear
                .accessibilityIdentifier("profile_restore_progress")
        } else if let session = state.pairedLibrarySession, session.status == .profileSelectionRequired {
            NavigationStack {
                MobileProfileSelectionView(session: session, presentation: .initial) {}
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu("Profile options", systemImage: "ellipsis.circle") {
                                Button("Use the separate local-only library") { state.continueLocally() }
                                Divider()
                                Button("Forget this household", role: .destructive) {
                                    isConfirmingForget = true
                                }
                                .disabled(state.householdKeyRotationBlocksForgetting)
                            }
                            .accessibilityIdentifier("profile_chooser_options")
                        }
                    }
            }
            .confirmationDialog(
                "Forget this household?",
                isPresented: $isConfirmingForget,
                titleVisibility: .visible
            ) {
                Button("Forget Household", role: .destructive) { state.forgetHousehold() }
                    .disabled(state.householdKeyRotationBlocksForgetting)
            } message: {
                Text("The linked household cache will be erased. Your separate local-only library stays here.")
            }
        } else if state.householdOpenError == nil
                    && (state.pairedLibrarySession?.status == .opening
                    || state.pairedLibrarySession?.status == .checkingHousehold
                    || state.pairedLibrarySession?.status == .syncingLegacyLibrary
                    || state.pairedLibrarySession == nil) {
            Color.clear
        } else {
            NavigationStack {
                ContentUnavailableView {
                    Label(title, systemImage: icon)
                } description: {
                    Text(message)
                } actions: {
                    if let paired = state.pairedLibrarySession,
                       paired.libraryKeyRotationRecovery != .none {
                        NavigationLink {
                            MobileLibraryKeyRotationView(state: state, session: paired)
                        } label: {
                            Label("Review Library Key Recovery", systemImage: "key.horizontal")
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("mobile_review_library_key_recovery")
                        if paired.libraryKeyRotationRecovery == .unavailable {
                            Button("Check Saved Reset Again") {
                                Task { await state.checkHouseholdKeyRotationRecovery() }
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("mobile_retry_library_key_recovery")
                        }
                    }
                    if state.householdOpenError != nil {
                        Button("Try Opening Again") { state.retryHouseholdLibrary() }
                            .buttonStyle(.borderedProminent)
                    } else if state.pairedLibrarySession?.status == .unavailable {
                        Button("Try Sync Again") { state.pairedLibrarySession?.retry() }
                            .buttonStyle(.borderedProminent)
                    }
                    Button("Use the separate local-only library") { state.continueLocally() }
                        .buttonStyle(.bordered)
                    Button("Forget this household", role: .destructive) { isConfirmingForget = true }
                        .disabled(state.householdKeyRotationBlocksForgetting)
                        .buttonStyle(.bordered)
                }
                .navigationTitle("Household Library")
                .confirmationDialog(
                    "Forget this household?",
                    isPresented: $isConfirmingForget,
                    titleVisibility: .visible
                ) {
                    Button("Forget Household", role: .destructive) { state.forgetHousehold() }
                        .disabled(state.householdKeyRotationBlocksForgetting)
                } message: {
                    Text("The linked household cache will be erased. Your separate local-only library stays here.")
                }
            }
        }
    }

    private var title: String {
        if state.householdOpenError != nil { return "Household database unavailable" }
        return switch state.pairedLibrarySession?.status {
        case .profileSelectionRequired: "Choose a profile"
        case .invalidProfileDirectory: "Profiles unavailable"
        case .unavailable: "Household sync unavailable"
        case .updateRequired: "Library update required"
        case .moved: "Household link changed"
        default: "Opening household library"
        }
    }

    private var message: String {
        if let householdOpenError = state.householdOpenError { return householdOpenError }
        return switch state.pairedLibrarySession?.status {
        case .profileSelectionRequired:
            "This household uses profiles. Den won’t assume Owner or write viewing activity until profile selection is available."
        case .invalidProfileDirectory:
            "The authenticated profile directory is invalid. Den kept household activity closed instead of falling back to Owner."
        case .unavailable:
            "Den could not verify the household’s current profile state. No household activity was opened or written."
        case .updateRequired:
            "Install a newer build of Den on this device to keep using this library."
        case .moved:
            state.householdKeyRotationBlocksForgetting
                ? "The old library key was retired. Finish or review the saved reset before changing this link."
                : "This household library was replaced. Forget this link and pair again to reach the current library."
        default:
            "Checking the encrypted household profile state before opening any viewing activity."
        }
    }

    private var icon: String {
        switch state.pairedLibrarySession?.status {
        case .profileSelectionRequired: "person.crop.circle.badge.questionmark"
        case .invalidProfileDirectory, .unavailable: "exclamationmark.shield"
        case .updateRequired: "arrow.down.app.fill"
        case .moved: "arrow.triangle.2.circlepath"
        default: "arrow.triangle.2.circlepath"
        }
    }
}

/// HTTP 426 is an exclusive compatibility state, not an outage. Replacing the shell removes cached navigation,
/// playback and profile-owned controls while preserving the encrypted library and its queued local edits.
struct MobileLibraryUpdateRequiredPresentation: Equatable {
    let title: String
    let message: String
    let action: String
    let actionHint: String

    init(locale: Locale) {
        title = AppLocalization.string("Library update required", locale: locale)
        message = AppLocalization.string(
            "Install a newer build of Den on this device to keep using this library.", locale: locale
        )
        action = AppLocalization.string("Use the separate local-only library", locale: locale)
        actionHint = AppLocalization.string(
            "Opens this device’s separate library. The linked household and its queued edits stay unchanged.",
            locale: locale
        )
    }

    var announcement: String { "\(title). \(message)" }
}

struct MobileLibraryUpdateRequiredView: View {
    let onUseLocalLibrary: () -> Void
    @Environment(\.locale) private var locale
    @AccessibilityFocusState private var headingFocused: Bool

    var body: some View {
        let presentation = MobileLibraryUpdateRequiredPresentation(locale: locale)
        ContentUnavailableView {
            Label {
                Text(verbatim: presentation.title)
            } icon: {
                Image(systemName: "arrow.down.app.fill")
            }
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($headingFocused)
        } description: {
            Text(verbatim: presentation.message)
        } actions: {
            Button(action: onUseLocalLibrary) {
                Text(verbatim: presentation.action)
            }
                .buttonStyle(.borderedProminent)
                .accessibilityHint(Text(verbatim: presentation.actionHint))
                .accessibilityIdentifier("mobile_library_update_use_local")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("mobile_library_update_required")
        .task(id: presentation) {
            headingFocused = true
            AccessibilityNotification.Announcement(presentation.announcement).post()
        }
    }
}

/// The live continuation of the system launch screen. Secure profile/library validation continues behind this
/// inert surface; it carries no stale title metadata and exposes no actions before authority is ready.
@MainActor
@Observable
private final class MobileStartupLogoAnimation {
    static let shared = MobileStartupLogoAnimation()

    var innerGlowRevealed = false
    var outerGlowRevealed = false
    private var started = false
    private var continuation: Task<Void, Never>?

    func start(reduceMotion: Bool) {
        guard !started else { return }
        started = true
        if reduceMotion {
            innerGlowRevealed = true
            outerGlowRevealed = true
            return
        }
        withAnimation(.easeOut(duration: 0.45)) { innerGlowRevealed = true }
        // This process-owned task survives the hand-off between the app's early and authenticated root views.
        continuation = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.55)) { self.outerGlowRevealed = true }
        }
    }
}

struct MobileHomeLaunchPlaceholder: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var logoAnimation = MobileStartupLogoAnimation.shared

    private var logoWidth: CGFloat { horizontalSizeClass == .regular ? 300 : 220 }
    private var startupBackground: Color { Color(red: 23 / 255, green: 25 / 255, blue: 27 / 255) }

    var body: some View {
        startupBackground
            .ignoresSafeArea()
            .overlay {
                startupLogo(width: logoWidth * 2.4)
            }
            .onAppear { logoAnimation.start(reduceMotion: reduceMotion) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Den is opening")
            .accessibilityIdentifier("mobile_startup_logo")
    }

    private func startupLogo(width: CGFloat) -> some View {
        let height = width * 0.6
        return ZStack {
            // Transparent extraction of the production icon's back layer, aligned with the other two layers.
            Image("DenLogoHalo")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .opacity(reduceMotion || logoAnimation.outerGlowRevealed ? 1 : 0)
            // This is the production icon's middle layer: its alpha is exactly the counter inside the “n”.
            Image("DenLogoGlow")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .opacity(reduceMotion || logoAnimation.innerGlowRevealed ? 1 : 0)
            // Reuse the production mark rather than carrying a second logo treatment that can drift.
            Image("DenLogo")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
        }
        // The production layers include transparent icon-layout margins around the wordmark.
        .frame(width: width, height: height)
        .accessibilityHidden(true)
    }
}

private struct MobileSessionRecoveryView: View {
    let state: MobileAppState
    @State private var isConfirmingRemoval = false

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label(title, systemImage: "exclamationmark.shield")
            } description: {
                Text(message)
            } actions: {
                if state.sessionState == .unavailable {
                    Button("Try Keychain Again") { state.retrySessionAccess() }
                        .buttonStyle(.borderedProminent)
                } else if state.sessionState == .corrupt {
                    Button("Remove Unreadable Session", role: .destructive) { isConfirmingRemoval = true }
                        .buttonStyle(.borderedProminent)
                }
                Button("Use the local-only library for now") { state.continueLocally() }
                    .buttonStyle(.bordered)
            }
            .navigationTitle("Secure Session")
            .confirmationDialog(
                "Remove the unreadable session?",
                isPresented: $isConfirmingRemoval,
                titleVisibility: .visible
            ) {
                Button("Remove Session", role: .destructive) { state.discardCorruptSession() }
            } message: {
                Text("This removes the saved household keys from this device. You’ll need a new link code to reconnect.")
            }
        }
    }

    private var title: String {
        state.sessionState == .unavailable ? "Secure session unavailable" : "Saved session unreadable"
    }

    private var message: String {
        if state.sessionState == .unavailable {
            "Den did not replace your saved household keys. Unlock this device, then try Keychain again."
        } else {
            "Den left the unreadable household keys untouched. Remove them explicitly before linking again."
        }
    }
}

private struct MobilePairingView: View {
    let state: MobileAppState
    @State private var code = ""
    @State private var name = Pairing.cleanLabel(UIDevice.current.name)
    @FocusState private var focused: Field?

    private enum Field { case code, name }
    private var isJoining: Bool { state.householdJoinInFlight }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Image(systemName: "iphone.and.arrow.forward")
                        .font(.system(size: 52, weight: .semibold))
                        .foregroundStyle(MobileTheme.accent)
                        .accessibilityHidden(true)
                    // Codes are exchanged through den-edge: with no server, connecting to one comes first.
                    if state.hasServer {
                        linkForm
                    } else {
                        MobileServerSetupView(state: state)
                    }
                }
                .padding(24)
                .frame(maxWidth: 560, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Welcome to Den")
            .navigationBarTitleDisplayMode(.inline)
            .task { if state.hasServer { focused = .code } }
            .onChange(of: state.hasServer) { _, connected in if connected { focused = .code } }
        }
    }

    @ViewBuilder private var linkForm: some View {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Link this device").font(.largeTitle.bold())
                        Text("On an Apple TV already using your Den, or in Den on the web, open Settings › Linked devices and get a code. Then enter it here.")
                            .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 16) {
                        TextField("ABCD-EFGH-JKLM", text: $code)
                            .font(.system(.title2, design: .monospaced, weight: .semibold))
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .keyboardType(.asciiCapable)
                            .textContentType(.oneTimeCode)
                            .focused($focused, equals: .code)
                            .onChange(of: code) { _, value in code = Self.formattedCode(value) }
                            .submitLabel(.next)
                            .onSubmit { focused = .name }
                            .padding(16)
                            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
                            .accessibilityLabel("Link code")

                        TextField("This device’s name", text: $name)
                            .textInputAutocapitalization(.words)
                            .focused($focused, equals: .name)
                            .submitLabel(.go)
                            .onSubmit { join() }
                            .padding(16)
                            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))

                        if case .failed(let message) = state.joinPhase {
                            Label(message, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(MobileTheme.danger)
                                .accessibilityIdentifier("pairing_error")
                        } else if let notice = state.sessionNotice {
                            Label(notice, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(MobileTheme.accent)
                        }

                        Button(action: join) {
                            HStack {
                                if isJoining { ProgressView().tint(MobileTheme.onAccent).accessibilityHidden(true) }
                                Text(isJoining ? "Waiting for approval…" : "Link device")
                                    .frame(maxWidth: .infinity)
                            }
                            .foregroundStyle(MobileTheme.onAccent)
                            .frame(minHeight: 50)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(MobileTheme.accent)
                        .disabled(state.sessionState != .missing || Pairing.parseCode(code) == nil
                                  || Pairing.cleanLabel(name).isEmpty || isJoining)

                        Button("Use the local-only library for now") { state.continueLocally() }
                            .frame(maxWidth: .infinity, minHeight: 44)

                        NavigationLink {
                            MobileRecoveryRedeemView(state: state)
                        } label: {
                            Label("Open with a recovery code", systemImage: "key.viewfinder")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .disabled(state.sessionState != .missing || isJoining)
                    }
                    Text("The TV must approve this device. Den uses the code to establish encrypted keys; the secret half is never sent to the relay.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
    }

    private func join() {
        guard !isJoining else { return }
        focused = nil
        Task { await state.joinHousehold(code: code, label: name) }
    }

    static func formattedCode(_ raw: String) -> String {
        let alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
        let characters = raw.uppercased().filter(alphabet.contains).prefix(12)
        return stride(from: 0, to: characters.count, by: 4).map { offset in
            let start = characters.index(characters.startIndex, offsetBy: offset)
            let end = characters.index(start, offsetBy: min(4, characters.distance(from: start, to: characters.endIndex)))
            return String(characters[start..<end])
        }.joined(separator: "-")
    }
}

/// A recovery code opens the encrypted library without pretending that this phone is paired to a TV. The code and
/// opaque opened-key capability are discarded whenever this screen leaves the foreground, unless the person has
/// already confirmed the durable Keychain commit. The non-cancellable KDF may finish privately after dismissal.
struct MobileRecoveryRedeemView: View {
    let state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var code = ""
    @State private var message: String?
    @State private var pending: RecoveryCodeService.Redemption?
    @State private var isWorking = false
    @State private var isCommitting = false
    @State private var generation = 0
    @State private var work: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                TextField("XXXX-XXXX-XXXX-XXXX-XXXX-XXXX", text: $code)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .textContentType(.oneTimeCode)
                    .privacySensitive()
                    .accessibilityLabel("Recovery code")
                    .accessibilityIdentifier("mobile_recovery_redeem_code")
                Button {
                    beginRedeem()
                } label: {
                    if isWorking {
                        ProgressView().accessibilityLabel("Opening recovery code")
                    } else {
                        Text("Open with Code")
                    }
                }
                .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isWorking)
                .accessibilityIdentifier("mobile_recovery_redeem")
            } header: {
                Text("Open your library")
            } footer: {
                Text("Use this when none of your linked devices is available. The code stays only in this screen while Den opens it.")
            }
            if let message {
                Section { Label(message, systemImage: "exclamationmark.triangle.fill") }
            }
        }
        .navigationTitle("Recovery Code")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Open the recovered household library?",
            isPresented: Binding(
                get: { pending != nil },
                set: { if !$0 { discardPending() } }
            ),
            titleVisibility: .visible
        ) {
            Button("Open My Library") { commitPending() }
            Button("Cancel", role: .cancel) { discardPending() }
        } message: {
            Text("This device will join the encrypted household library without creating a link to a particular TV. "
                 + "Your local-only library stays on this device.")
        }
        .onDisappear { discardSensitiveState() }
        .onChange(of: scenePhase) { _, phase in
            if Self.endsSensitiveState(for: phase) { discardSensitiveState() }
        }
    }

    private func beginRedeem() {
        guard !isWorking else { return }
        generation &+= 1
        let expected = generation
        let submitted = code
        isWorking = true
        message = nil
        work?.cancel()
        work = Task {
            let result = await state.redeemRecoveryCode(submitted)
            guard !Task.isCancelled, generation == expected else { return }
            isWorking = false
            work = nil
            switch result {
            case .success(let redemption):
                code = ""
                pending = redemption
            case .failure(let error):
                message = error.message
            }
        }
    }

    private func commitPending() {
        guard let redemption = pending, !isWorking else { return }
        pending = nil
        isWorking = true
        isCommitting = true
        message = nil
        generation &+= 1
        let expected = generation
        work = nil
        Task {
            let outcome = await state.adoptRecoveredHousehold(redemption)
            guard generation == expected else { return }
            isCommitting = false
            isWorking = false
            switch outcome {
            case .adopted:
                dismiss()
            case .sessionAlreadyPresent:
                message = "Another household link or recovery is already present or in progress. Nothing was replaced."
            case .sessionUnavailable:
                message = "Den couldn’t verify the saved secure session. It was not replaced."
            case .sessionCorrupt:
                message = "The saved Den session is unreadable. It was not replaced."
            case .differentHousehold:
                message = String(localized: "That is not the household that owns the saved Kid attempt. Reconnect its original household.")
            case .storageUnavailable:
                message = "Den couldn’t save the recovered library in Keychain. Nothing was replaced."
            }
        }
    }

    private func discardPending() {
        pending = nil
    }

    private func discardSensitiveState() {
        generation &+= 1
        work?.cancel()
        work = nil
        pending = nil
        code = ""
        if !isCommitting {
            isWorking = false
        } else {
            // The confirmed secure commit continues independently; this view must not retain a stale busy state.
            isCommitting = false
            isWorking = false
        }
    }

    static func endsSensitiveState(for phase: ScenePhase) -> Bool { phase == .background }
}
