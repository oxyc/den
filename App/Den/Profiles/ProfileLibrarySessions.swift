import DenKit
import Foundation
import Observation
// swiftlint:disable file_length

/// Opens one ordinary encrypted v4 activity library from an authenticated household-directory entry. The
/// directory remains the only source of the key: this store persists activity, cursors and personal preferences,
/// but never writes profile keys to defaults or Keychain.
@MainActor
final class PersistentProfileStorage {
    enum OpenError: Error, Equatable {
        case invalidProfileID
        case unsupportedRole
        case noDurableDirectory
        case noPreferenceNamespace
    }

    typealias SyncFactory = @MainActor (_ entry: ProfileDirectory.Entry, _ library: LibraryModel,
                                        _ episodes: EpisodeProgressStore, _ statePath: String,
                                        _ profileDefaults: UserDefaults, _ syncDefaults: UserDefaults,
                                        _ preferences: UserPreferences) -> LibraryLogSync
    typealias OpenFault = @MainActor (_ entry: ProfileDirectory.Entry) throws -> Void

    private let root: URL
    private let fileManager: FileManager
    private let defaultsPrefix: String
    private let syncDefaults: UserDefaults
    private let deviceIdentity: LibraryDeviceIdentityProvider
    private let syncFactory: SyncFactory
    private let openFault: OpenFault?

    init(root: URL? = nil, fileManager: FileManager = .default,
         defaultsPrefix: String = "fi.oxy.den.profiles.persistent",
         http: any HTTPClient = URLSession.uncached, syncDefaults: UserDefaults = .standard,
         deviceIdentity: LibraryDeviceIdentityProvider? = nil,
         syncFactory: SyncFactory? = nil, openFault: OpenFault? = nil) throws {
        self.fileManager = fileManager
        self.defaultsPrefix = defaultsPrefix
        guard let root = root ?? Self.defaultRoot(fileManager: fileManager) else {
            throw OpenError.noDurableDirectory
        }
        self.root = root
        self.syncDefaults = syncDefaults
        let resolvedIdentity = deviceIdentity ?? { LibraryDeviceIdentity.resolution(in: syncDefaults) }
        self.deviceIdentity = resolvedIdentity
        self.openFault = openFault
        self.syncFactory = syncFactory ?? { entry, library, episodes, statePath, profileDefaults, syncDefaults, preferences in
            var settings = SettingsLogBridge(
                defaults: profileDefaults, secure: AppSecrets.secureStore, scope: .profile
            ) { _ in preferences.reload() }
            // A profile starts from the household's preferences it has not decided, once its first pull has read its
            // own library: whatever that holds, a cleared setting included, is its decision.
            settings.seed = { held in
                await MainActor.run {
                    if let household = UserPreferences.householdSeed {
                        preferences.seedUndecided(from: household, holding: held)
                    }
                }
            }
            return LibraryLogSync(library: library, episodes: episodes, settings: settings, http: http,
                                  statePath: statePath, defaults: syncDefaults,
                                  notificationDefaults: profileDefaults,
                                  deviceIdentity: resolvedIdentity,
                                  fixedLibraryKey: entry.library.key,
                                  persistenceNamespace: entry.id.rawValue)
        }
    }

    func open(_ entry: ProfileDirectory.Entry, ownerPolicy: ParentalControls?,
              policyOverride: ProfileContentPolicy? = nil) throws -> ProfileSession {
        guard Self.isCanonicalProfileID(entry.id.rawValue) else { throw OpenError.invalidProfileID }
        guard entry.role != .adult else { throw OpenError.unsupportedRole }
        try openFault?(entry)
        let directory = path(for: entry.id)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let defaults = UserDefaults(suiteName: "\(defaultsPrefix).\(entry.id.rawValue)") else {
            throw OpenError.noPreferenceNamespace
        }
        // Released profile episode stores minted their own UUID. Preserve it as an installation-local alias before
        // any row is read or written, then remove the profile copy so it cannot become a second writer again.
        LibraryDeviceIdentity.absorbLegacyIdentity(from: defaults, into: syncDefaults)
        let library = LibraryModel(store: try SQLiteLibraryStore(
            path: directory.appendingPathComponent("library.sqlite").path), deviceIdentity: deviceIdentity)
        // Reading the episode store runs off the main thread, as Owner's does. A read before that finishes waits for
        // it, so nothing shows as unwatched for not being read yet.
        let episodesPath = directory.appendingPathComponent("episodes.sqlite").path
        let episodes = EpisodeProgressStore(opening: { episodesPath }, defaults: defaults,
                                            deviceIdentity: deviceIdentity)
        let trackers = WatchSync([])
        let outbox = PushOutbox(sync: trackers, requireJournal: true)
        let preferences = UserPreferences(defaults: defaults)
        let sync = syncFactory(entry, library, episodes,
                               directory.appendingPathComponent("library-log.sqlite").path,
                               defaults, syncDefaults, preferences)
        library.onChange = { [weak sync] in sync?.scheduleSync() }
        episodes.onChange = { [weak sync] in sync?.scheduleSync() }
        let mode: ProfileMode = entry.role == .kid ? .kid : .owner
        let policy = policyOverride ?? Self.contentPolicy(entry)
        return ProfileSession(
            identity: ProfileIdentity(rawValue: entry.id.rawValue), mode: mode,
            store: ExistingProfileStore(library: library, episodeProgress: episodes,
                                        watchSync: trackers, pushOutbox: outbox),
            preferences: preferences, contentPolicy: policy,
            capabilities: mode == .kid ? .persistentKid : .persistentOwner,
            ownerPolicy: ownerPolicy, librarySync: sync)
    }

    func path(for id: ProfileDirectory.ProfileID) -> URL {
        root.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    private static func defaultRoot(fileManager: FileManager) -> URL? {
        let candidates: [FileManager.SearchPathDirectory] = [.applicationSupportDirectory, .cachesDirectory]
        return candidates.lazy.compactMap {
            try? fileManager.url(for: $0, in: .userDomainMask, appropriateFor: nil, create: true)
        }.first?.appendingPathComponent("Den/Profiles/Persistent", isDirectory: true)
    }

    private static func isCanonicalProfileID(_ value: String) -> Bool {
        value.count == 32 && value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    static func contentPolicy(_ entry: ProfileDirectory.Entry) -> ProfileContentPolicy {
        let unknown = entry.policy.unknownRatings == .block
            ? ProfileContentPolicy.UnknownRatings.block : .allow
        return ProfileContentPolicy(maximumAge: entry.policy.maximumAge, unknownRatings: unknown)
    }
}

/// The dormant control-plane seam between the always-open household log and one selected profile activity log.
/// It has no launch picker and no profile writer. A sticky id is reopened only after the current authenticated
/// directory names the same live entry; absence, invalid replacement, deletion and open failure all lock closed.
@MainActor
@Observable
// swiftlint:disable:next type_body_length
final class ProfileLibrarySessions {
    typealias HouseholdRefresh = @MainActor () async -> ProfileDirectorySnapshot
    typealias ChangeWait = @MainActor (_ sync: LibraryLogSync, _ wait: Int) async -> HeldPoll.Outcome
    typealias ApprovalRefresh = @MainActor (_ kid: String) async -> AuthenticatedKidTitleApprovals?
    typealias BeforeActivation = @MainActor () throws -> Void
    typealias SessionConfiguration = @MainActor (_ session: ProfileSession) -> Void

    enum Resolution: Equatable {
        case noPersistentSelection
        case ready
        case directoryUnavailable
        case profileUnavailable
        case storageFailed
        case policyApprovalRequired
    }

    private struct PreviousSelection {
        let id: String
        let mode: ProfileMode
        let policy: ProfileContentPolicy?
    }

    private let household: HouseholdModel
    private let householdSync: LibraryLogSync
    private let legacyOwner: ProfileSession
    private let selection: ProfileSelectionStore
    private let storage: PersistentProfileStorage
    private let ownerPolicy: ParentalControls
    private let householdRefresh: HouseholdRefresh
    private let changeWait: ChangeWait
    private let approvalRefresh: ApprovalRefresh
    private let configureSession: SessionConfiguration
    private var openedEntry: ProfileDirectory.Entry?
    private var ownerActivityEntry: ProfileDirectory.Entry?
    private var ownerActivity: ProfileSession?
    private var observedGeneration: String?
    private var hasObservedGeneration = false
    /// A coherent authority stays installed across a failed control read. The shell exposes this state as a
    /// standing, user-triggered retry instead of silently waiting for another foreground poll.
    private(set) var presentationAuthorityRefreshFailed = false

    private(set) var selected: ProfileSession?
    private(set) var resolution = Resolution.noPersistentSelection
    private(set) var directory: ProfileDirectory?
    private(set) var currentSnapshot = ProfileDirectorySnapshot(state: .absent, generation: nil)
    /// The household device roster stays on the control-plane log after activity moves to a profile log.
    var householdDevices: LibraryDevices? { householdSync.devices }
    var ownerActivityLibrary: LibraryModel? { ownerActivity?.library }

    func rememberUpdateRequired(_ minimum: Int?) async {
        await householdSync.rememberUpdateRequired(minimum)
    }

    init(household: HouseholdModel, householdSync: LibraryLogSync, legacyOwner: ProfileSession,
         selection: ProfileSelectionStore, storage: PersistentProfileStorage,
         ownerPolicy: ParentalControls, householdRefresh: HouseholdRefresh? = nil,
         changeWait: ChangeWait? = nil, approvalRefresh: ApprovalRefresh? = nil,
         configureSession: @escaping SessionConfiguration = { _ in }) {
        self.household = household
        self.householdSync = householdSync
        self.legacyOwner = legacyOwner
        self.selection = selection
        self.storage = storage
        self.ownerPolicy = ownerPolicy
        self.householdRefresh = householdRefresh ?? {
            await householdSync.sync()
            return await householdSync.currentProfileDirectorySnapshot()
        }
        self.changeWait = changeWait ?? { sync, wait in
            await sync.waitForChanges(wait: wait)
        }
        self.approvalRefresh = approvalRefresh ?? { kid in
            await householdSync.authenticatedKidTitleApprovals(forKid: kid)
        }
        self.configureSession = configureSession
    }

    /// Pull control state first, resolve/replace the selected session, then sync that profile. The household poll
    /// remains active while Kid/Owner activity uses a different key and local database.
    func sync() async {
        householdSync.setProfileRuntimeActive(true)
        let snapshot = await householdRefresh()
        // A cancelled caller's read is no evidence about the directory: the household log refuses to open in a
        // cancelled task and answers `.absent`, which `reconcile` treats as a deleted directory and locks the
        // shell behind the Owner PIN. The foreground polls are cancelled every time the scene goes inactive, so
        // leaving the TV mid-poll locked the profile that was in use.
        guard !Task.isCancelled else { return }
        currentSnapshot = snapshot
        await reconcile(snapshot.state, generation: snapshot.generation)
        await refreshSelectedPresentationAuthority()
        await selected?.librarySync?.sync()
    }

    /// Visitor needs fresh authenticated household policy, never an activity-library candidate. Observe only the
    /// control plane so a switch attempt cannot open Owner/Kid before Visitor retirement succeeds.
    func syncHouseholdForVisitor() async {
        householdSync.setProfileRuntimeActive(true)
        let snapshot = await householdRefresh()
        guard !Task.isCancelled else { return }   // as in `sync`: a cancelled read is not an absent directory
        observeForVisitor(snapshot.state, generation: snapshot.generation)
    }

    func observeForVisitor(_ state: ProfileDirectoryState, generation: String? = nil) {
        observe(state, generation: generation)
        suspendForVisitor()
        if case .valid = state {
            resolution = .noPersistentSelection
        } else {
            resolution = topologyFailure(for: state)
        }
    }

    /// The publisher of what an assistant reads (den-spec assistant-v1 §15): the household's connections, Owner's lists
    /// (profiles-v1 §4: assistant activity targets Owner). nil until the directory has opened Owner.
    func assistantPublisher() async -> AssistantPublisher? {
        guard let owner = ownerActivity?.librarySync else { return nil }
        return await householdSync.assistantPublisher(lists: owner)
    }

    /// The drainer of the household's assistant queue: its connections open the requests, Owner's library takes
    /// them (profiles-v1 §4). nil until the directory has opened Owner.
    func assistantDrainer(authority: String? = nil,
                          isCurrent: @escaping @MainActor () -> Bool = { true }) async -> AssistantDrainer? {
        guard let owner = ownerActivity?.librarySync else { return nil }
        return await householdSync.assistantDrainer(lists: owner, authority: authority, isCurrent: isCurrent)
    }

    func playbackReceiptDrainer(authority: String? = nil,
                                isCurrent: @escaping @MainActor () -> Bool = { true }) async
        -> PlaybackReceiptDrainer? {
        guard let owner = ownerActivity?.librarySync else { return nil }
        return await householdSync.playbackReceiptDrainer(
            lists: owner, authority: authority, isCurrent: isCurrent
        )
    }

    func drainPlaybackReceipts(authority: String? = nil,
                               isCurrent: @escaping @MainActor () -> Bool = { true },
                               retry: Bool = false) async -> PlaybackReceiptDrainOutcome {
        guard let owner = ownerActivity?.librarySync else {
            return isCurrent() ? .unavailable : .cancelled
        }
        return await householdSync.drainPlaybackReceipts(
            lists: owner, authority: authority, isCurrent: isCurrent, retry: retry
        )
    }

    /// Where the household's Play on TV requests report what became of them (den-spec play-results-v1): the household's
    /// library, whichever profile is active.
    func playResults() -> PlayResults? {
        householdSync.playResults()
    }

    /// The same for the TV's own queue, the requests that play (den-spec assistant-v1 §16).
    func assistantTVDrainer(effects: any AssistantEffects, lane: @escaping () -> AssistantLane?,
                            awakeSince: @escaping () -> Date) async -> AssistantDrainer? {
        guard let owner = ownerActivity?.librarySync else { return nil }
        return await householdSync.assistantTVDrainer(effects: effects, lane: lane, awakeSince: awakeSince,
                                                      lists: owner)
    }

    /// Hold both opaque logs (`HeldPoll.together`). A change on either wakes foreground reconciliation immediately,
    /// and the other held request is cancelled and drained so it cannot outlive this pass or delay a household
    /// policy/deletion behind the profile log's timeout. An early or failed answer on one leaves the other's hold
    /// running.
    func waitForChanges(wait: Int) async -> HeldPoll.Outcome {
        guard let profileSync = selected?.librarySync else {
            return await changeWait(householdSync, wait)
        }
        let changeWait = self.changeWait
        let householdSync = self.householdSync
        return await HeldPoll.together([
            { await changeWait(householdSync, wait) },
            { await changeWait(profileSync, wait) },
        ])
    }

    /// Whether either log the foreground poll syncs is due a sync although no held read found a change
    /// (`LibraryLogSync.reconciliationDue`).
    func reconciliationDue(playing: Bool) -> Bool {
        householdSync.reconciliationDue(playing: playing)
            || selected?.librarySync?.reconciliationDue(playing: playing) == true
    }

    @discardableResult
    func reconcile(_ state: ProfileDirectoryState, generation: String? = nil) async -> Resolution {
        // Keep only the last authenticated policy value across a generation fence. `observe` must close the old
        // runtime immediately, but a replacement directory must not thereby turn a looser Kid policy into an
        // apparently fresh selection that can be applied without Owner approval.
        let previousSelection = selected.map {
            PreviousSelection(id: $0.identity.rawValue, mode: $0.mode, policy: $0.contentPolicy)
        }
        observe(state, generation: generation)
        let owner: ProfileSession
        do {
            owner = try openOwner(in: state)
        } catch {
            closeSelected()
            resolution = topologyFailure(for: state)
            return resolution
        }
        return restoreSelection(from: state, owner: owner, previousSelection: previousSelection)
    }

    private func observe(_ state: ProfileDirectoryState, generation: String?) {
        // Optionality is significant too: losing a previously authenticated generation must fence the old session,
        // just like moving from one named generation to another. The first local observation may legitimately be nil.
        if hasObservedGeneration, generation != observedGeneration {
            closeSelected()
            closeOwnerActivity()
        }
        observedGeneration = generation
        hasObservedGeneration = true
        currentSnapshot = ProfileDirectorySnapshot(state: state, generation: generation)
        if case let .valid(directory) = state {
            self.directory = directory
            quarantineLegacyOwner()
        } else {
            self.directory = nil
            closeOwnerActivity()
        }
    }

    private func restoreSelection(
        from state: ProfileDirectoryState, owner: ProfileSession,
        previousSelection: PreviousSelection?
    ) -> Resolution {
        guard case let .valid(saved) = selection.loadResult(),
              let selectedID = saved.profileID else {
            closeSelected()
            resolution = .noPersistentSelection
            return resolution
        }
        guard case let .valid(directory) = state else {
            closeSelected()
            resolution = .directoryUnavailable
            return resolution
        }
        guard let entry = directory.liveEntry(id: selectedID), Self.mode(for: entry.role) == saved.mode else {
            household.purgeProfile(ProfileIdentity(rawValue: selectedID.rawValue))
            closeSelected()
            resolution = .profileUnavailable
            return resolution
        }
        if openedEntry == entry, selected != nil {
            resolution = .ready
            return resolution
        }
        let replacement: ProfileSession
        do {
            let policyOverride: ProfileContentPolicy?
            let current = selected.map {
                PreviousSelection(id: $0.identity.rawValue, mode: $0.mode, policy: $0.contentPolicy)
            } ?? previousSelection
            if current?.mode == .kid, current?.id == entry.id.rawValue,
               ProfileContentPolicy.changeRequiresOwnerPIN(
                   from: current?.policy, to: PersistentProfileStorage.contentPolicy(entry)
               ) {
                policyOverride = current?.policy
            } else {
                policyOverride = nil
            }
            replacement = entry.id == directory.ownerID
                ? owner : try openProfile(entry, policyOverride: policyOverride)
        } catch {
            closeSelected()
            resolution = reportedProfileStorageFailure()
            return resolution
        }

        // Once split activation begins, the old Owner session no longer owns the household control-plane sync.
        // Detaching before activation prevents its runtime cancellation from stopping the household poll.
        if legacyOwner.librarySync === householdSync { legacyOwner.librarySync = nil }
        householdSync.setProfileRuntimeActive(true)
        selected = replacement
        openedEntry = entry
        household.activate(replacement)
        resolution = .ready
        return resolution
    }

    /// Apply only a coherent reached-head approval document for the selected Kid. A failed/partial control read
    /// retains the last accepted authority for retry; it never turns missing evidence into an empty approval set.
    private func refreshSelectedPresentationAuthority() async {
        guard let session = selected, session.mode == .kid else {
            presentationAuthorityRefreshFailed = false
            return
        }
        let kid = session.identity.rawValue
        let observation = await approvalRefresh(kid)
        guard selected === session else { return }
        guard let observation,
              observation.profileDirectory == currentSnapshot,
              observation.kid == kid else {
            presentationAuthorityRefreshFailed = true
            return
        }
        presentationAuthorityRefreshFailed = false
        _ = session.replaceTitleApprovals(observation.allowed)
    }

    private func topologyFailure(for state: ProfileDirectoryState) -> Resolution {
        switch state {
        case .valid: .storageFailed
        case .absent, .invalid: .directoryUnavailable
        }
    }

    /// A switch persists the exact directory id. Reconciliation still re-reads the authenticated entry and opens
    /// nothing when the id was deleted or its role changed concurrently.
    @discardableResult
    func select(_ id: ProfileDirectory.ProfileID, mode: ProfileMode,
                from state: ProfileDirectoryState, generation: String? = nil,
                allowPolicyRelaxation: Bool = false,
                beforeActivation: BeforeActivation? = nil) async -> Resolution {
        guard case let .valid(directory) = state,
              let entry = directory.liveEntry(id: id), Self.mode(for: entry.role) == mode else {
            return .profileUnavailable
        }
        if hasObservedGeneration, generation != observedGeneration {
            closeSelected()
            closeOwnerActivity()
        }
        observedGeneration = generation
        hasObservedGeneration = true
        self.directory = directory
        currentSnapshot = ProfileDirectorySnapshot(state: state, generation: generation)
        quarantineLegacyOwner()
        if household.activeProfile.mode == .kid,
           ProfileContentPolicy.changeRequiresOwnerPIN(
               from: household.activeProfile.contentPolicy,
               to: PersistentProfileStorage.contentPolicy(entry)
           ), !allowPolicyRelaxation {
            return .policyApprovalRequired
        }
        // This hook is the destructive Visitor-retirement barrier. It must run before `openOwner` or `storage.open`:
        // constructing LibraryLogSync can make network work eligible even though the candidate is not selected yet.
        // A failed barrier therefore leaves no target database, sync, cache entry or activity session behind.
        do {
            try beforeActivation?()
        } catch {
            resolution = reportedProfileStorageFailure()
            return resolution
        }
        // Closing first is significant for Owner: a previous failed/invalid selection may leave the cached Owner
        // session fenced. Reusing it would make HouseholdModel.activate a reference-identity no-op and falsely
        // report readiness with an inactive runtime.
        closeSelected()
        let replacement: ProfileSession
        do {
            let owner = try openOwner(in: state)
            replacement = entry.id == directory.ownerID ? owner : try openProfile(entry)
        } catch {
            return .storageFailed
        }
        selection.savePersistent(id, mode: mode)
        selected = replacement
        openedEntry = entry
        household.activate(replacement)
        resolution = .ready
        await refreshSelectedPresentationAuthority()
        // A profile switch is itself a foreground read boundary. Without this pull, the newly opened local
        // database could remain stale until the next long poll, so a Web write made immediately before switching
        // Kid → Owner was missing when Owner first appeared on Apple TV.
        await replacement.librarySync?.sync(waitForDisplay: true)
        // Publish and hydrate rows even when the preceding pull reports no change. That is the recovery path for
        // a bare remote row an older build already stored but could never render because profile libraries had no
        // display resolver.
        await replacement.library.refresh(waitForDisplay: true)
        return resolution
    }

    /// A committed topology makes the mixed legacy Owner graph non-authoritative even before a local profile id
    /// can be resolved. Keep the household control-plane poll alive while making that provisional activity graph
    /// unusable; UI can then show recovery rather than briefly rendering Owner.
    private func quarantineLegacyOwner() {
        if legacyOwner.librarySync === householdSync { legacyOwner.librarySync = nil }
        legacyOwner.deactivateRuntime()
        householdSync.setProfileRuntimeActive(true)
    }

    private func closeSelected() {
        let closing = selected
        selected = nil
        openedEntry = nil
        closing?.deactivateRuntime()
        if closing === ownerActivity {
            ownerActivity = nil
            ownerActivityEntry = nil
        }
    }

    /// Visitor owns no persistent log. Stop polling and fence the previously selected profile while retaining the
    /// separately open household control log.
    func suspendForVisitor() {
        closeSelected()
        closeOwnerActivity()
        resolution = .noPersistentSelection
    }

#if DEBUG
    func retireTestFixtureWork() async {
        let retained = [selected, ownerActivity, legacyOwner].compactMap { $0 }
        closeSelected()
        closeOwnerActivity()
        legacyOwner.deactivateRuntime()
        for session in retained {
            await session.retireTestFixtureWork()
        }
        await householdSync.retireTestFixtureWork()
    }
#endif

    /// Open a non-Owner profile. A Kid session reads its owner-approved titles from the household control log, which
    /// this object already holds open; the approvals belong to that Kid's id alone.
    private func openProfile(_ entry: ProfileDirectory.Entry,
                             policyOverride: ProfileContentPolicy? = nil) throws -> ProfileSession {
        let session = try storage.open(entry, ownerPolicy: ownerPolicy, policyOverride: policyOverride)
        configureSession(session)
        if session.mode == .kid {
            let kid = entry.id.rawValue
            session.titleApprovals = { [householdSync] in await householdSync.approvedTitles(forKid: kid) }
        }
        return session
    }

    private func openOwner(in state: ProfileDirectoryState) throws -> ProfileSession {
        guard case let .valid(directory) = state else { throw PersistentProfileStorage.OpenError.invalidProfileID }
        let entry = directory.owner
        if ownerActivityEntry == entry, let ownerActivity { return ownerActivity }
        closeOwnerActivity()
        let owner = try storage.open(entry, ownerPolicy: ownerPolicy)
        configureSession(owner)
        ownerActivity = owner
        ownerActivityEntry = entry
        return owner
    }

    private func closeOwnerActivity() {
        if selected === ownerActivity {
            selected = nil
            openedEntry = nil
        }
        ownerActivity?.deactivateRuntime()
        ownerActivity = nil
        ownerActivityEntry = nil
    }

    private static func mode(for role: ProfileDirectory.Role) -> ProfileMode? {
        switch role {
        case .owner: .owner
        case .kid: .kid
        case .adult: nil
        }
    }
}

private func reportedProfileStorageFailure() -> ProfileLibrarySessions.Resolution {
    FailureAudit.report(operation: .session, kind: .storage, errorClass: .unknown, module: .app)
    return .storageFailed
}
