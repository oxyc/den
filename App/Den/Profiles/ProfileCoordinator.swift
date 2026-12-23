import DenKit
import Foundation
import Observation
// Visitor storage and the transition coordinator deliberately share one file because their retirement journal is
// one state machine; splitting either side obscures the process-death invariants.
// swiftlint:disable file_length

/// Prevents local Visitor actions from producing even a local tracker journal. The ordinary SQLite store remains
/// responsible for the durable activity itself; tracker intent is intentionally discarded at this boundary.
private struct LocalOnlyLibraryStore: LibraryStore {
    let base: any LibraryStore

    func item(_ id: MediaIdentifier) async -> LibraryRecord? { await base.item(id) }
    func upsert(_ item: LibraryRecord) async throws { try await base.upsert(item) }
    func allActive() async -> [LibraryRecord] { await base.allActive() }
    func activeRecords(unlessAt revision: Int?) async -> LibraryActiveRead {
        await base.activeRecords(unlessAt: revision)
    }
    func revision() async -> Int? { await base.revision() }
    func durableRevision() async -> Int? { await base.durableRevision() }
    func allIncludingTombstones() async -> [LibraryRecord] { await base.allIncludingTombstones() }
    func watchlist() async -> [LibraryRecord] { await base.watchlist() }
    func continueWatching() async -> [LibraryRecord] { await base.continueWatching() }
    func upsertAll(_ items: [LibraryRecord]) async throws -> Int { try await base.upsertAll(items) }
    func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws { try await base.upsert(item) }
    func trackerEvents() async throws -> [TrackerEvent] { [] }
}

/// Opens and retires the device-local namespace for one Visitor stay. Nothing removes this directory on ordinary
/// session teardown; only an explicit switch away calls `dispose`, so kills, sleep and reboots retain progress.
@MainActor
final class VisitorProfileStorage {
    enum StorageError: Error { case noDurableDirectory }

    private let root: URL
    private let fileManager: FileManager
    private let defaultsPrefix: String
    private let disposeFault: ((UUID) throws -> Void)?
    private let deviceIdentity: LibraryDeviceIdentityProvider

    static func hasPersistedVisits(root: URL? = nil, fileManager: FileManager = .default) -> Bool {
        guard let root = root ?? defaultRoot(fileManager: fileManager),
              let entries = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        else { return false }
        return entries.contains { $0.lastPathComponent != "Retired" }
    }

    static func removeAllVisits(root: URL? = nil, fileManager: FileManager = .default) {
        guard let root = root ?? defaultRoot(fileManager: fileManager) else { return }
        try? fileManager.removeItem(at: root)
    }

    /// Live namespace names are the durable half of the Visitor selection. If defaults are torn by process death,
    /// one unambiguous namespace can be reopened without ever falling through to Owner.
    func persistedVisitIDs() -> [UUID] {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.compactMap { entry in
            guard entry.lastPathComponent != "Retired",
                  (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            else { return nil }
            return UUID(uuidString: entry.lastPathComponent)
        }
    }

    var hasPersistedVisits: Bool {
        guard let entries = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        else { return false }
        return entries.contains { $0.lastPathComponent != "Retired" }
    }

    private static func defaultRoot(fileManager: FileManager) -> URL? {
        let candidates: [FileManager.SearchPathDirectory] = [.applicationSupportDirectory, .cachesDirectory]
        for candidate in candidates {
            do {
                let base = try fileManager.url(for: candidate, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
                let root = base.appendingPathComponent("Den/Profiles/Visitor", isDirectory: true)
                try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
                return root
            } catch {
                DenLog.shared.notice(.library,
                                     "Visitor storage unavailable in \(candidate.rawValue): \(error)")
            }
        }
        DenLog.shared.error(.library, "Visitor storage has no writable durable directory")
        return nil
    }

    init(root: URL? = nil, fileManager: FileManager = .default,
         defaultsPrefix: String = "fi.oxy.den.profiles.visitor",
         disposeFault: ((UUID) throws -> Void)? = nil,
         deviceIdentity: @escaping LibraryDeviceIdentityProvider = {
             LibraryDeviceIdentity.resolution(in: .standard)
         }) throws {
        self.fileManager = fileManager
        self.defaultsPrefix = defaultsPrefix
        self.disposeFault = disposeFault
        self.deviceIdentity = deviceIdentity
        if let root {
            self.root = root
            removeRetiredNamespaces()
            return
        }
        guard let root = Self.defaultRoot(fileManager: fileManager) else { throw StorageError.noDurableDirectory }
        self.root = root
        removeRetiredNamespaces()
    }

    func open(id: UUID, ownerPolicy: ParentalControls?,
              contentPolicy: ProfileContentPolicy? = nil) throws -> ProfileSession {
        let directory = path(for: id)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let rawLibrary = try SQLiteLibraryStore(path: directory.appendingPathComponent("library.sqlite").path)
        let library = LibraryModel(store: LocalOnlyLibraryStore(base: rawLibrary), deviceIdentity: deviceIdentity)
        let defaults = UserDefaults(suiteName: defaultsName(for: id)) ?? .standard
        if defaults.object(forKey: InterfaceLanguageContract.key) == nil,
           let ownerLanguage = UserPreferences.householdSeed?.interfaceLanguage {
            defaults.set(ownerLanguage.rawValue, forKey: InterfaceLanguageContract.key)
        }
        let episodes = EpisodeProgressStore(path: directory.appendingPathComponent("episodes.sqlite").path,
                                            defaults: defaults, deviceIdentity: deviceIdentity)
        let noTrackers = WatchSync([])
        let noOutbox = PushOutbox(sync: noTrackers, requireJournal: true)
        return ProfileSession(identity: ProfileIdentity(rawValue: "visitor-\(id.uuidString.lowercased())"),
                              mode: .visitor,
                              store: ExistingProfileStore(library: library, episodeProgress: episodes,
                                                          watchSync: noTrackers, pushOutbox: noOutbox),
                              preferences: UserPreferences(defaults: defaults),
                              contentPolicy: contentPolicy,
                              capabilities: .visitor, ownerPolicy: ownerPolicy)
    }

    func dispose(id: UUID) throws {
        try disposeFault?(id)
        let directory = path(for: id)
        if fileManager.fileExists(atPath: directory.path) {
            let retired = root.appendingPathComponent("Retired", isDirectory: true)
            try fileManager.createDirectory(at: retired, withIntermediateDirectories: true)
            // Moving makes this visit immediately unreachable without unlinking SQLite/WAL files that a cancelled
            // task may still have open. A later process/storage initialization removes the retired directory.
            try fileManager.moveItem(at: directory, to: retired.appendingPathComponent(UUID().uuidString))
        }
        UserDefaults.standard.removePersistentDomain(forName: defaultsName(for: id))
    }

    /// Used only after an owner explicitly accepts recovery from a missing mode key with orphaned namespaces.
    /// None was opened into the active graph, so moving every one out of the live root is safe and idempotent.
    func disposeAllActive() throws {
        guard fileManager.fileExists(atPath: root.path) else { return }
        let entries = try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        for entry in entries where entry.lastPathComponent != "Retired" {
            if let id = UUID(uuidString: entry.lastPathComponent) {
                try dispose(id: id)
            } else {
                let retired = root.appendingPathComponent("Retired", isDirectory: true)
                try fileManager.createDirectory(at: retired, withIntermediateDirectories: true)
                try fileManager.moveItem(at: entry, to: retired.appendingPathComponent(UUID().uuidString))
            }
        }
    }

    func path(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true) }
    private func defaultsName(for id: UUID) -> String { "\(defaultsPrefix).\(id.uuidString.lowercased())" }
    private func removeRetiredNamespaces() {
        try? fileManager.removeItem(at: root.appendingPathComponent("Retired", isDirectory: true))
    }
}

/// Coordinates only active-mode state. UI presentation and launch pickers intentionally do not live here; callers
/// explicitly request a transition, and construction with the gate off leaves the existing Owner graph untouched.
@MainActor
@Observable
// swiftlint:disable:next type_body_length
final class ProfileCoordinator {
    typealias BeforeActivation = @MainActor () -> Void
    struct PersistentChoice: Identifiable, Equatable {
        let id: ProfileDirectory.ProfileID
        let name: String
        let mode: ProfileMode
    }

    enum Transition: Equatable {
        case activated
        case alreadyActive
        case disabled
        case pinRequired
        case incorrectPIN
        case storageFailed
    }

    private let enabled: Bool
    let allowsVisitorEntry: Bool
    private let household: HouseholdModel
    private let owner: ProfileSession
    private let kid: ProfileSession?
    private let controls: ParentalControls
    private let selection: ProfileSelectionStore
    private let visitors: VisitorProfileStorage
    private let persistentSessions: ProfileLibrarySessions?
    private let directoryRefresh: (@MainActor () async -> ProfileDirectorySnapshot)?
    private var directorySnapshot: ProfileDirectorySnapshot?
    private(set) var visitorID: UUID?
    private(set) var requiresOwnerUnlock = false
    private var visitorToRetire: UUID?
    private var retireAllVisitorsOnUnlock = false
    private var visitorDirectoryCurrent = false
    var presentationAuthorityRefreshFailed: Bool {
        persistentSessions?.presentationAuthorityRefreshFailed == true
    }
    var ownerPINRequired: Bool { controls.hasPIN }
    var persistentChoices: [PersistentChoice] {
        guard case let .valid(directory) = authenticatedDirectorySnapshot?.state else { return [] }
        return directory.liveEntries.compactMap { entry in
            let mode: ProfileMode
            switch entry.role {
            case .owner: mode = .owner
            case .kid: mode = .kid
            case .adult: return nil
            }
            return PersistentChoice(id: entry.id, name: entry.display.name, mode: mode)
        }
    }
    var showsSwitcher: Bool {
        allowsVisitorEntry || kid != nil || persistentChoices.count > 1 || household.activeProfile.mode != .owner
    }
    var offersKid: Bool { kid != nil || persistentChoices.contains { $0.mode == .kid } }
    /// Clearing the Owner PIN must not weaken an active restricted session or an unresolved restricted selection.
    /// A non-empty replacement remains safe because it preserves the ceremony which returns that session to Owner.
    var protectsOwnerPINRemoval: Bool {
        offersKid || household.activeProfile.mode == .visitor || requiresOwnerUnlock
    }
    var usesPersistentDirectory: Bool { persistentSessions != nil }
    /// The pre-split Owner remains the bootstrap source even if a local Visitor is currently active.
    var legacyOwnerProfile: ProfileSession { owner }
    var persistentResolution: ProfileLibrarySessions.Resolution? { persistentSessions?.resolution }
    var runtimeReady: Bool {
        guard !requiresOwnerUnlock else { return false }
        // Without a committed directory there is nothing for a Visitor to be stale against: an opened
        // Visitor is ready, and an unopenable one already set `requiresOwnerUnlock`.
        guard let persistentSessions else { return true }
        if household.activeProfile.mode == .visitor { return visitorDirectoryCurrent }
        return persistentSessions.resolution == .ready
    }
    /// External activity without an explicit profile id belongs to Owner even while a restricted profile is
    /// active. Committed topology must never route it back into the legacy household projection.
    var ownerActivityLibrary: LibraryModel? {
        guard let persistentSessions else { return owner.library }
        return persistentSessions.ownerActivityLibrary
    }

    init(enabled: Bool, household: HouseholdModel, owner: ProfileSession, controls: ParentalControls,
         selection: ProfileSelectionStore, visitors: VisitorProfileStorage, allowsVisitorEntry: Bool = true,
         recoveringRestrictedHistory: Bool = false, kid: ProfileSession? = nil,
         persistentSessions: ProfileLibrarySessions? = nil,
         directorySnapshot: ProfileDirectorySnapshot? = nil,
         directoryRefresh: (@MainActor () async -> ProfileDirectorySnapshot)? = nil) {
        self.enabled = enabled
        self.allowsVisitorEntry = allowsVisitorEntry
        self.household = household
        self.owner = owner
        self.kid = kid
        self.controls = controls
        self.selection = selection
        self.visitors = visitors
        self.persistentSessions = persistentSessions
        self.directorySnapshot = directorySnapshot
        self.directoryRefresh = directoryRefresh
        guard enabled else { return }
        selection.markProfileAware()
        retryRetiredVisitorCleanup()
        if persistentSessions != nil {
            // No mixed-library Owner is authoritative after a committed directory appears. Bootstrap keeps the
            // shell closed until `resolvePersistentSelection` opens the exact remembered id or requires recovery.
            requiresOwnerUnlock = true
            return
        }
        restoreSelection(recoveringRestrictedHistory: recoveringRestrictedHistory)
    }

    /// Resolve launch only from the authenticated directory snapshot that created `persistentSessions`.
    /// A missing/legacy marker, deleted id, role mismatch or storage error leaves the provisional Owner hidden.
    func resolvePersistentSelection() async -> ProfileLibrarySessions.Resolution {
        guard let persistentSessions, let snapshot = directorySnapshot,
              case .valid = snapshot.state else {
            requiresOwnerUnlock = true
            return .directoryUnavailable
        }
        let resolved = await persistentSessions.reconcile(snapshot.state, generation: snapshot.generation)
        if case let .valid(saved) = selection.loadResult(), saved.mode == .visitor,
           let id = saved.visitorID,
           let visitor = try? visitors.open(id: id, ownerPolicy: owner.ownerPolicy ?? controls,
                                            contentPolicy: directoryOwnerContentPolicy) {
            visitorID = id
            persistentSessions.suspendForVisitor()
            household.activate(visitor)
            visitorDirectoryCurrent = true
            requiresOwnerUnlock = false
            return .ready
        }
        requiresOwnerUnlock = resolved != .ready
        return resolved
    }

    private func restoreSelection(recoveringRestrictedHistory: Bool) {
        switch selection.loadResult() {
        case .missing:
            restoreMissingSelection(recoveringRestrictedHistory: recoveringRestrictedHistory)
        case .valid(let saved):
            restore(saved, recoveringRestrictedHistory: recoveringRestrictedHistory)
        case .invalid:
            restoreInvalidSelection()
        }
    }

    private func restoreMissingSelection(recoveringRestrictedHistory: Bool) {
        guard recoveringRestrictedHistory else {
            selection.saveOwner(retiring: nil)
            return
        }
        guard !restoreSoleVisitor() else { return }
        retireAllVisitorsOnUnlock = true
        lockOrEstablishOwner()
    }

    private func restore(_ saved: ProfileSelectionStore.Selection, recoveringRestrictedHistory: Bool) {
        if saved.mode == .owner {
            guard recoveringRestrictedHistory else { return }
            if visitors.hasPersistedVisits {
                guard !restoreSoleVisitor() else { return }
                retireAllVisitorsOnUnlock = true
                lockOrEstablishOwner()
            } else if selection.hasRestrictedMarker {
                visitorToRetire = selection.storedVisitorID
                retireAllVisitorsOnUnlock = visitorToRetire == nil
                lockOrEstablishOwner()
            }
            return
        }
        if saved.mode == .kid {
            restoreKid(recoveringRestrictedHistory: recoveringRestrictedHistory)
            return
        }
        guard let id = saved.visitorID else { lockOrEstablishOwner(); return }
        guard let visitor = try? visitors.open(id: id, ownerPolicy: owner.ownerPolicy ?? controls,
                                               contentPolicy: owner.contentPolicy) else {
            visitorToRetire = id
            lockOrEstablishOwner()
            return
        }
        visitorID = id
        household.activate(visitor)
    }

    private func restoreKid(recoveringRestrictedHistory: Bool) {
        let retiredVisitor = selection.retiredVisitorID
        let liveVisitors = visitors.persistedVisitIDs().filter { $0 != retiredVisitor }
        if recoveringRestrictedHistory, !liveVisitors.isEmpty {
            guard !restoreSoleVisitor(excluding: retiredVisitor) else { return }
            retireAllVisitorsOnUnlock = true
            lockOrEstablishOwner()
            return
        }
        guard let kid else {
            lockOrEstablishOwner()
            return
        }
        household.activate(kid)
    }

    private func restoreInvalidSelection() {
        guard !restoreSoleVisitor() else { return }
        visitorToRetire = selection.storedVisitorID
        retireAllVisitorsOnUnlock = visitorToRetire == nil
        lockOrEstablishOwner()
    }

    func switchToVisitor(pin: String? = nil, beforeActivation: BeforeActivation = {}) -> Transition {
        guard enabled, allowsVisitorEntry, persistentSessions == nil else { return .disabled }
        guard !requiresOwnerUnlock else { return .pinRequired }
        guard household.activeProfile.mode != .visitor else { return .alreadyActive }
        if household.activeProfile.mode == .kid, let rejection = ownerPINRejection(pin) { return rejection }
        let id = UUID()
        guard let visitor = try? visitors.open(id: id, ownerPolicy: owner.ownerPolicy ?? controls,
                                               contentPolicy: owner.contentPolicy) else {
            return .storageFailed
        }
        beforeActivation()
        visitorID = id
        selection.saveVisitor(id)
        household.activate(visitor)
        return .activated
    }

    func switchToKid(beforeActivation: BeforeActivation = {}) -> Transition {
        guard enabled, persistentSessions == nil, let kid else { return .disabled }
        guard !requiresOwnerUnlock else { return .pinRequired }
        guard household.activeProfile.mode != .kid else { return .alreadyActive }
        let retiring = household.activeProfile.mode == .visitor ? visitorID : nil
        do {
            if let retiring {
                try retireActiveVisitor(retiring, beforeActivation: beforeActivation)
            } else {
                beforeActivation()
            }
        } catch {
            return .storageFailed
        }
        selection.saveKid()
        household.activate(kid)
        visitorID = nil
        visitorDirectoryCurrent = false
        return .activated
    }

    func switchToOwner(pin: String? = nil, beforeActivation: BeforeActivation = {}) -> Transition {
        guard enabled, persistentSessions == nil else { return .disabled }
        if requiresOwnerUnlock {
            if let rejection = ownerPINRejection(pin) { return rejection }
            let retiring = visitorToRetire
            let result = establishOwner(retiring: retiring, beforeActivation: beforeActivation)
            guard result == .activated else { return result }
            requiresOwnerUnlock = false
            visitorToRetire = nil
            return result
        }
        guard household.activeProfile.mode != .owner else { return .alreadyActive }
        if let rejection = ownerPINRejection(pin) { return rejection }
        let retiring = household.activeProfile.mode == .visitor ? visitorID : nil
        do {
            if let retiring {
                try retireActiveVisitor(retiring, beforeActivation: beforeActivation)
            } else {
                beforeActivation()
            }
        } catch {
            return .storageFailed
        }
        selection.saveOwner(retiring: nil)
        household.activate(owner)
        visitorID = nil
        visitorDirectoryCurrent = false
        return .activated
    }

    /// The UI uses these async entry points for both preview and committed topology. The preview branch preserves
    /// the local seam; a committed directory can activate only a validated id through `ProfileLibrarySessions`.
    func activateVisitor(pin: String? = nil, beforeActivation: BeforeActivation = {}) async -> Transition {
        guard persistentSessions != nil else {
            return switchToVisitor(pin: pin, beforeActivation: beforeActivation)
        }
        guard enabled, allowsVisitorEntry else { return .disabled }
        guard !requiresOwnerUnlock else { return .pinRequired }
        guard await refreshPersistentDirectory(requireReady: true) else { return .disabled }
        guard household.activeProfile.mode != .visitor else { return .alreadyActive }
        if household.activeProfile.mode == .kid, let rejection = ownerPINRejection(pin) { return rejection }
        let id = UUID()
        let visitor: ProfileSession
        do {
            visitor = try visitors.open(
                id: id, ownerPolicy: owner.ownerPolicy ?? controls, contentPolicy: directoryOwnerContentPolicy)
        } catch {
            DenLog.shared.error(.library, "Visitor storage open failed: \(error)")
            return .storageFailed
        }
        beforeActivation()
        visitorID = id
        selection.saveVisitor(id)
        persistentSessions?.suspendForVisitor()
        household.activate(visitor)
        visitorDirectoryCurrent = true
        return .activated
    }

    func activateKid(_ id: ProfileDirectory.ProfileID? = nil, pin: String? = nil,
                     beforeActivation: @escaping BeforeActivation = {}) async -> Transition {
        guard let persistentSessions else { return switchToKid(beforeActivation: beforeActivation) }
        guard enabled, !requiresOwnerUnlock,
              await refreshPersistentDirectory(requireReady: true), let snapshot = directorySnapshot,
              case let .valid(directory) = snapshot.state else { return .disabled }
        let targetID: ProfileDirectory.ProfileID
        if let id {
            targetID = id
        } else {
            let kids = directory.liveEntries.filter { $0.role == .kid }
            guard kids.count == 1, let only = kids.first else { return .disabled }
            targetID = only.id
        }
        guard let target = directory.liveEntry(id: targetID), target.role == .kid else { return .disabled }
        let proposedPolicy = PersistentProfileStorage.contentPolicy(target)
        let policyApprovalRequired = household.activeProfile.mode == .kid
            && ProfileContentPolicy.changeRequiresOwnerPIN(
                from: household.activeProfile.contentPolicy, to: proposedPolicy)
        if policyApprovalRequired, let rejection = ownerPINRejection(pin) { return rejection }
        if household.activeProfile.mode == .kid,
           household.activeProfile.identity.rawValue == targetID.rawValue,
           household.activeProfile.contentPolicy == proposedPolicy {
            return .alreadyActive
        }
        let retiring = household.activeProfile.mode == .visitor ? visitorID : nil
        var visitorRetired = false
        let resolved = await persistentSessions.select(
            targetID, mode: .kid, from: snapshot.state, generation: snapshot.generation,
            allowPolicyRelaxation: policyApprovalRequired,
            beforeActivation: { [self] in
                if let retiring {
                    try retireActiveVisitor(retiring, beforeActivation: beforeActivation)
                    visitorRetired = true
                } else {
                    beforeActivation()
                }
            })
        guard resolved == .ready else {
            if visitorRetired { lockAfterRetiredVisitorTargetFailure() }
            return transition(for: resolved)
        }
        visitorID = nil
        visitorDirectoryCurrent = false
        return .activated
    }

    func activateOwner(pin: String? = nil,
                       beforeActivation: @escaping BeforeActivation = {}) async -> Transition {
        guard let persistentSessions else {
            return switchToOwner(pin: pin, beforeActivation: beforeActivation)
        }
        guard enabled, await refreshPersistentDirectory(requireReady: false), let snapshot = directorySnapshot,
              case let .valid(directory) = snapshot.state else { return .disabled }
        if persistentSessions.resolution == .ready,
           household.activeProfile.identity.rawValue == directory.ownerID.rawValue {
            return .alreadyActive
        }
        if let rejection = ownerPINRejection(pin) { return rejection }
        let retiring = household.activeProfile.mode == .visitor ? visitorID : nil
        var visitorRetired = false
        let resolved = await persistentSessions.select(
            directory.ownerID, mode: .owner, from: snapshot.state,
            generation: snapshot.generation, allowPolicyRelaxation: true,
            beforeActivation: { [self] in
                if let retiring {
                    try retireActiveVisitor(retiring, beforeActivation: beforeActivation)
                    visitorRetired = true
                } else {
                    beforeActivation()
                }
            })
        guard resolved == .ready else {
            if visitorRetired {
                lockAfterRetiredVisitorTargetFailure()
                return transition(for: resolved)
            }
            // A failed Visitor retirement restored the exact live Visitor. Keep its ordinary switcher on screen;
            // launch recovery is only for topology failures where no usable session remains.
            if household.activeProfile.mode != .visitor {
                requiresOwnerUnlock = true
            }
            return transition(for: resolved)
        }
        requiresOwnerUnlock = false
        visitorToRetire = nil
        visitorID = nil
        visitorDirectoryCurrent = false
        return .activated
    }

    private func lockAfterRetiredVisitorTargetFailure() {
        visitorID = nil
        visitorDirectoryCurrent = false
        visitorToRetire = nil
        selection.saveOwner(retiring: nil)
        household.quarantineForProfileRecovery(owner)
        requiresOwnerUnlock = true
    }

    /// The foreground poll funnels both household and profile wakes here. Visitor has no profile poll, but it still
    /// must re-evaluate the Owner policy and directory validity on every household wake.
    func syncPersistentState() async {
        guard let persistentSessions else { return }
        if household.activeProfile.mode == .visitor {
            await persistentSessions.syncHouseholdForVisitor()
            // A cancelled poll read nothing (`ProfileLibrarySessions.sync`); judging the Visitor on it would lock it.
            guard !Task.isCancelled else { return }
            directorySnapshot = persistentSessions.currentSnapshot
            _ = reconcileActiveVisitor(with: persistentSessions.currentSnapshot)
            return
        }
        await persistentSessions.sync()
        directorySnapshot = persistentSessions.currentSnapshot
    }

    private var directoryOwnerContentPolicy: ProfileContentPolicy? {
        guard let snapshot = authenticatedDirectorySnapshot,
              case let .valid(directory) = snapshot.state else { return nil }
        return PersistentProfileStorage.contentPolicy(directory.owner)
    }

    private var authenticatedDirectorySnapshot: ProfileDirectorySnapshot? {
        persistentSessions?.currentSnapshot ?? directorySnapshot
    }

    private func refreshPersistentDirectory(requireReady: Bool) async -> Bool {
        guard let persistentSessions else { return false }
        if household.activeProfile.mode == .visitor {
            if let directoryRefresh {
                let snapshot = await directoryRefresh()
                // A cancelled refresh read nothing, so it decides nothing (`ProfileLibrarySessions.sync`).
                guard !Task.isCancelled else { return false }
                persistentSessions.observeForVisitor(snapshot.state, generation: snapshot.generation)
            } else {
                await persistentSessions.syncHouseholdForVisitor()
            }
        } else {
            if let directoryRefresh {
                let snapshot = await directoryRefresh()
                guard !Task.isCancelled else { return false }
                _ = await persistentSessions.reconcile(snapshot.state, generation: snapshot.generation)
            } else {
                await persistentSessions.sync()
            }
        }
        let snapshot = persistentSessions.currentSnapshot
        directorySnapshot = snapshot
        if household.activeProfile.mode == .visitor {
            return reconcileActiveVisitor(with: snapshot)
        }
        guard case .valid = snapshot.state else {
            requiresOwnerUnlock = true
            return false
        }
        if requireReady, persistentSessions.resolution != .ready, household.activeProfile.mode != .visitor {
            requiresOwnerUnlock = true
            return false
        }
        return true
    }

    private func transition(for resolution: ProfileLibrarySessions.Resolution) -> Transition {
        switch resolution {
        case .ready: .activated
        case .storageFailed: .storageFailed
        case .policyApprovalRequired: .pinRequired
        case .noPersistentSelection, .directoryUnavailable, .profileUnavailable: .disabled
        }
    }

    private func reconcileActiveVisitor(with snapshot: ProfileDirectorySnapshot) -> Bool {
        guard let persistentSessions, let visitorID,
              case let .valid(directory) = snapshot.state else {
            household.activeProfile.deactivateRuntime()
            visitorDirectoryCurrent = false
            requiresOwnerUnlock = true
            return false
        }
        persistentSessions.suspendForVisitor()
        let proposed = PersistentProfileStorage.contentPolicy(directory.owner)
        let current = household.activeProfile.contentPolicy
        if proposed != current,
           !ProfileContentPolicy.changeRequiresOwnerPIN(from: current, to: proposed) {
            guard let replacement = try? visitors.open(
                id: visitorID, ownerPolicy: owner.ownerPolicy ?? controls, contentPolicy: proposed
            ) else {
                household.activeProfile.deactivateRuntime()
                visitorDirectoryCurrent = false
                requiresOwnerUnlock = true
                return false
            }
            household.activate(replacement)
        }
        visitorDirectoryCurrent = true
        requiresOwnerUnlock = false
        return true
    }

    private func retireActiveVisitor(_ id: UUID, beforeActivation: BeforeActivation) throws {
        guard household.activeProfile.mode == .visitor, visitorID == id else {
            throw VisitorProfileStorage.StorageError.noDurableDirectory
        }
        beforeActivation()
        let visitor = household.suspendActiveProfileForTransition()
        do {
            try visitors.dispose(id: id)
            household.purgeProfile(visitor.identity)
            // Older builds may have left a retirement receipt. The namespace is now gone, so clear that legacy
            // recovery marker before the target selection is allowed to commit.
            selection.clearedRetiredVisitor()
        } catch {
            household.resumeActiveProfileAfterFailedTransition(visitor)
            throw error
        }
    }

    private func ownerPINRejection(_ pin: String?) -> Transition? {
        guard controls.hasPIN else { return nil }
        guard let pin else { return .pinRequired }
        return controls.verify(pin) ? nil : .incorrectPIN
    }

    private func establishOwner(retiring: UUID?, beforeActivation: BeforeActivation) -> Transition {
        do {
            beforeActivation()
            if let retiring {
                try visitors.dispose(id: retiring)
            } else if retireAllVisitorsOnUnlock {
                try visitors.disposeAllActive()
            }
            selection.saveOwner(retiring: nil)
            retireAllVisitorsOnUnlock = false
            selection.clearedRetiredVisitor()
            return .activated
        } catch {
            return .storageFailed
        }
    }

    private func retryRetiredVisitorCleanup() {
        guard let retired = selection.retiredVisitorID else { return }
        if selection.load() == .init(mode: .visitor, visitorID: retired) {
            // The retirement fence landed but Kid did not: this is still the active Visitor, not cleanup work.
            // Roll the uncommitted transition back without touching its namespace or local activity.
            selection.clearedRetiredVisitor()
            return
        }
        guard (try? visitors.dispose(id: retired)) != nil else { return }
        selection.clearedRetiredVisitor()
    }

    private func restoreSoleVisitor(excluding retired: UUID? = nil) -> Bool {
        let ids = visitors.persistedVisitIDs().filter { $0 != retired }
        guard ids.count == 1, let id = ids.first,
              let visitor = try? visitors.open(id: id, ownerPolicy: owner.ownerPolicy ?? controls,
                                               contentPolicy: owner.contentPolicy)
        else { return false }
        visitorID = id
        selection.saveVisitor(id)
        household.activate(visitor)
        return true
    }

    private func lockOrEstablishOwner() {
        requiresOwnerUnlock = true
    }
}
