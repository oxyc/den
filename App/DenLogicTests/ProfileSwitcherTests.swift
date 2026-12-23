import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
struct ProfileSwitcherTests {
    @Test func personalPreferencesFollowTheProfileAndVisitorChoicesAreRetired() async throws {
        try await withRetiredSQLiteFixture({ try makeRig() }) { rig in
        rig.household.activeProfile.preferences.setPreferredAudioLanguage("en")
        rig.household.activeProfile.preferences.setInterfaceLanguage(.spanish)

        #expect(rig.coordinator.switchToKid() == .activated)
        #expect(rig.household.activeProfile.preferences.preferredAudioLanguage == "en",
                "a profile starts from the Owner's preferences, once")
        #expect(rig.household.activeProfile.preferences.interfaceLanguage == .spanish)
        rig.household.activeProfile.preferences.setPreferredAudioLanguage("fi")
        rig.household.activeProfile.preferences.setInterfaceLanguage(.english)

        #expect(rig.coordinator.switchToOwner(pin: "1234") == .activated)
        #expect(rig.household.activeProfile.preferences.preferredAudioLanguage == "en")
        #expect(rig.household.activeProfile.preferences.interfaceLanguage == .spanish)
        #expect(rig.coordinator.switchToKid() == .activated)
        #expect(rig.household.activeProfile.preferences.preferredAudioLanguage == "fi")
        #expect(rig.household.activeProfile.preferences.interfaceLanguage == .english,
                "explicit English remains independent under a Spanish Owner")

        #expect(rig.coordinator.switchToOwner(pin: "1234") == .activated)
        #expect(rig.coordinator.switchToVisitor() == .activated)
        #expect(rig.household.activeProfile.preferences.interfaceLanguage == .spanish)
        rig.household.activeProfile.preferences.setPreferredAudioLanguage("es")
        rig.household.activeProfile.preferences.setInterfaceLanguage(.swedish)
        #expect(rig.coordinator.switchToOwner(pin: "1234") == .activated)
        #expect(rig.coordinator.switchToVisitor() == .activated)
        #expect(rig.household.activeProfile.preferences.preferredAudioLanguage == "en",
                "a new visit starts from the Owner's, never from the retired Visitor's \"es\"")
        #expect(rig.household.activeProfile.preferences.interfaceLanguage == .spanish,
                "a new visit inherits Owner, never the retired Visitor's Swedish override")
        }
    }

    @Test func kidIsStickyAndOwnerExitRequiresTheExistingPIN() async throws {
        try await withRetiredSQLiteFixture({ try makeRig() }) { rig in
        var coordinator: ProfileCoordinator? = rig.coordinator

        #expect(coordinator?.switchToKid() == .activated)
        #expect(rig.household.activeProfile === rig.kid)
        #expect(rig.selection.load() == .init(mode: .kid))
        #expect(coordinator?.switchToOwner() == .pinRequired)
        #expect(coordinator?.switchToOwner(pin: "9999") == .incorrectPIN)

        coordinator = nil
        let owner = Self.makeSession(identity: .existingOwner, policy: rig.controls)
        let kid = Self.makeSession(identity: ProfileIdentity(rawValue: "kid-preview"), mode: .kid,
                                   policy: rig.controls, capabilities: .previewKid)
        let household = HouseholdModel(activeProfile: owner)
        let relaunched = ProfileCoordinator(
            enabled: true, household: household, owner: owner, controls: rig.controls,
            selection: rig.selection, visitors: rig.visitors, kid: kid)

        #expect(household.activeProfile === kid)
        #expect(relaunched.switchToOwner(pin: "1234") == .activated)
        #expect(household.activeProfile === owner)
        }
    }

    @Test func kidToVisitorIsPINProtectedAndVisitorToKidRetiresTheVisit() async throws {
        try await withRetiredSQLiteFixture({ try makeRig() }) { rig in

        #expect(rig.coordinator.switchToKid() == .activated)
        #expect(rig.coordinator.switchToVisitor() == .pinRequired)
        #expect(rig.coordinator.switchToVisitor(pin: "1234") == .activated)
        let visitID = try #require(rig.coordinator.visitorID)
        #expect(FileManager.default.fileExists(atPath: rig.visitors.path(for: visitID).path))

        #expect(rig.coordinator.switchToKid() == .activated)
        #expect(rig.household.activeProfile === rig.kid)
        #expect(rig.coordinator.visitorID == nil)
        #expect(!FileManager.default.fileExists(atPath: rig.visitors.path(for: visitID).path))
        }
    }

    @Test("Visitor cleanup failure keeps Visitor active and never persists or activates Kid")
    // swiftlint:disable:next function_body_length
    func visitorToKidCleanupFailureKeepsVisitor() async throws {
        enum CleanupFailure: Error { case injected }

        let name = "profile-switcher-fault-\(UUID())"
        try await withRetiredSQLiteFixture({
            try SQLiteTestRoot(prefix: name) {
                UserDefaults.standard.removePersistentDomain(forName: name)
            }
        }) { fixture in
        let defaults = UserDefaults(suiteName: name)!
        let root = fixture.root
        let controls = ParentalControls(secure: InMemorySecureStore(), defaults: defaults)
        #expect(controls.setPIN("1234"))
        let owner = Self.makeSession(identity: .existingOwner, policy: controls)
        let kid = Self.makeSession(identity: ProfileIdentity(rawValue: "kid-preview"), mode: .kid,
                                   policy: controls, capabilities: .previewKid)
        let household = HouseholdModel(activeProfile: owner)
        var events: [String] = []
        let selection = ProfileSelectionStore(defaults: defaults) { saved in
            events.append("save-\(saved.mode.rawValue)")
        }
        var cleanupAttempts = 0
        let failCleanup: (UUID) throws -> Void = { _ in
            cleanupAttempts += 1
            events.append("dispose")
            #expect(household.activeProfile.mode == .visitor)
            #expect(!household.activeProfile.runtime.isActive,
                    "Visitor tasks are fenced before its namespace can move")
            throw CleanupFailure.injected
        }
        let visitors = try VisitorProfileStorage(root: root, defaultsPrefix: name, disposeFault: failCleanup)
        var coordinator: ProfileCoordinator? = ProfileCoordinator(
            enabled: true, household: household, owner: owner, controls: controls,
            selection: selection, visitors: visitors, kid: kid)

        #expect(coordinator?.switchToVisitor() == .activated)
        let visitID = try #require(coordinator?.visitorID)
        events.removeAll()
        #expect(coordinator?.switchToKid(beforeActivation: { events.append("teardown") }) == .storageFailed)
        #expect(events == ["teardown", "dispose"])
        #expect(household.activeProfile.mode == .visitor)
        #expect(household.activeProfile.runtime.isActive, "a failed cleanup resumes the same Visitor")
        #expect(selection.load() == .init(mode: .visitor, visitorID: visitID))
        #expect(selection.retiredVisitorID == nil)
        #expect(coordinator?.visitorID == visitID)
        #expect(cleanupAttempts == 1)
        #expect(FileManager.default.fileExists(atPath: visitors.path(for: visitID).path))

        coordinator = nil
        let relaunchedOwner = Self.makeSession(identity: .existingOwner, policy: controls)
        let relaunchedKid = Self.makeSession(identity: ProfileIdentity(rawValue: "kid-preview"), mode: .kid,
                                             policy: controls, capabilities: .previewKid)
        let relaunchedHousehold = HouseholdModel(activeProfile: relaunchedOwner)
        let relaunchedVisitors = try VisitorProfileStorage(
            root: root, defaultsPrefix: name, disposeFault: failCleanup)
        let relaunched = ProfileCoordinator(
            enabled: true, household: relaunchedHousehold, owner: relaunchedOwner, controls: controls,
            selection: selection, visitors: relaunchedVisitors, recoveringRestrictedHistory: true,
            kid: relaunchedKid)
        fixture.observe(household)
        fixture.observe(household.activeProfile)
        fixture.observe(relaunchedHousehold)
        fixture.observe(relaunchedHousehold.activeProfile)
        fixture.observe(relaunched)
        fixture.beforeReleasingOwners = {
            await household.activeProfile.retireTestFixtureWork()
            await relaunchedHousehold.activeProfile.retireTestFixtureWork()
        }

        #expect(cleanupAttempts == 1, "launch must not treat the still-active Visitor as cleanup work")
        #expect(relaunchedHousehold.activeProfile.mode == .visitor && relaunched.visitorID == visitID)
        #expect(relaunched.switchToOwner() == .pinRequired)
        #expect(selection.load() == .init(mode: .visitor, visitorID: visitID))
        }
    }

    @Test("a kill after the retirement receipt but before Kid keeps the active Visitor and its activity")
    func tornRetirementReceiptRollsBackWithoutDisposal() async throws {
        let name = "profile-switcher-torn-receipt-\(UUID())"
        try await withRetiredSQLiteFixture({
            try SQLiteTestRoot(prefix: name) {
                UserDefaults.standard.removePersistentDomain(forName: name)
            }
        }) { fixture in
        let defaults = UserDefaults(suiteName: name)!
        let root = fixture.root
        let controls = ParentalControls(secure: InMemorySecureStore(), defaults: defaults)
        #expect(controls.setPIN("1234"))
        let visitorID = UUID()
        let visitors = try VisitorProfileStorage(root: root, defaultsPrefix: name)
        let originalVisitor = try visitors.open(id: visitorID, ownerPolicy: controls)
        let record = LibraryRecord(
            id: MediaIdentifier(550, .movie), status: .watchlist, addedAt: Date(timeIntervalSince1970: 1),
            title: "Visitor title", posterPath: "/visitor.jpg", at: Date(timeIntervalSince1970: 1))
        try await originalVisitor.library.store.upsert(record)
        let marker = visitors.path(for: visitorID).appendingPathComponent("activity.marker")
        try Data("visitor activity".utf8).write(to: marker)

        defaults.set(ProfileMode.visitor.rawValue, forKey: "den.profiles.activeMode.v1")
        defaults.set(visitorID.uuidString.lowercased(), forKey: "den.profiles.visitorVisit.v1")
        defaults.synchronize()
        defaults.set(visitorID.uuidString.lowercased(), forKey: "den.profiles.retiredVisitor.v1")
        defaults.synchronize() // Simulated kill: Kid mode has not committed.

        let owner = Self.makeSession(identity: .existingOwner, policy: controls)
        let household = HouseholdModel(activeProfile: owner)
        let selection = ProfileSelectionStore(defaults: defaults)
        let coordinator = ProfileCoordinator(
            enabled: true, household: household, owner: owner, controls: controls,
            selection: selection, visitors: visitors, recoveringRestrictedHistory: true)
        fixture.observe(originalVisitor)
        fixture.observe(household)
        fixture.observe(household.activeProfile)
        fixture.observe(coordinator)
        fixture.beforeReleasingOwners = {
            await originalVisitor.retireTestFixtureWork()
            await household.activeProfile.retireTestFixtureWork()
        }

        #expect(household.activeProfile.mode == .visitor && coordinator.visitorID == visitorID)
        #expect(selection.retiredVisitorID == nil, "the uncommitted retirement receipt is rolled back")
        #expect(FileManager.default.fileExists(atPath: marker.path))
        #expect(await household.activeProfile.library.store.item(record.id) == record)
        }
    }

    @Test("a kill after committing Kid but before clearing Visitor restores locked Kid, never Visitor")
    func tornKidPersistenceKeepsRetiredVisitorQuarantined() async throws {
        enum CleanupFailure: Error { case injected }

        let name = "profile-switcher-torn-kid-\(UUID())"
        try await withRetiredSQLiteFixture({
            try SQLiteTestRoot(prefix: name) {
                UserDefaults.standard.removePersistentDomain(forName: name)
            }
        }) { fixture in
        let defaults = UserDefaults(suiteName: name)!
        let root = fixture.root
        let controls = ParentalControls(secure: InMemorySecureStore(), defaults: defaults)
        #expect(controls.setPIN("1234"))
        let visitorID = UUID()
        let visitors = try VisitorProfileStorage(
            root: root, defaultsPrefix: name, disposeFault: { _ in throw CleanupFailure.injected })
        _ = try visitors.open(id: visitorID, ownerPolicy: controls)

        defaults.set(ProfileMode.visitor.rawValue, forKey: "den.profiles.activeMode.v1")
        defaults.set(visitorID.uuidString.lowercased(), forKey: "den.profiles.visitorVisit.v1")
        defaults.synchronize()
        defaults.set(visitorID.uuidString.lowercased(), forKey: "den.profiles.retiredVisitor.v1")
        defaults.synchronize()
        defaults.set(ProfileMode.kid.rawValue, forKey: "den.profiles.activeMode.v1")
        defaults.synchronize() // Simulated kill: the stale Visitor key has not been cleared yet.

        let owner = Self.makeSession(identity: .existingOwner, policy: controls)
        let kid = Self.makeSession(identity: ProfileIdentity(rawValue: "kid-preview"), mode: .kid,
                                   policy: controls, capabilities: .previewKid)
        let household = HouseholdModel(activeProfile: owner)
        let selection = ProfileSelectionStore(defaults: defaults)
        let coordinator = ProfileCoordinator(
            enabled: true, household: household, owner: owner, controls: controls,
            selection: selection, visitors: visitors, recoveringRestrictedHistory: true, kid: kid)
        fixture.observe(household)
        fixture.observe(household.activeProfile)
        fixture.observe(coordinator)
        fixture.beforeReleasingOwners = {
            await household.activeProfile.retireTestFixtureWork()
        }

        #expect(household.activeProfile === kid && coordinator.visitorID == nil)
        #expect(coordinator.switchToOwner() == .pinRequired, "the torn transition still restores locked Kid")
        #expect(selection.retiredVisitorID == visitorID)
        #expect(FileManager.default.fileExists(atPath: visitors.path(for: visitorID).path))
        }
    }

    private func makeRig() throws -> Rig {
        let name = "profile-switcher-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        let controls = ParentalControls(secure: InMemorySecureStore(), defaults: defaults)
        #expect(controls.setPIN("1234"))
        let owner = Self.makeSession(identity: .existingOwner, policy: controls)
        let kid = Self.makeSession(identity: ProfileIdentity(rawValue: "kid-preview"), mode: .kid,
                                   policy: controls, capabilities: .previewKid)
        let household = HouseholdModel(activeProfile: owner)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let visitors = try VisitorProfileStorage(root: root, defaultsPrefix: name)
        let selection = ProfileSelectionStore(defaults: defaults)
        let coordinator = ProfileCoordinator(
            enabled: true, household: household, owner: owner, controls: controls,
            selection: selection, visitors: visitors, kid: kid)
        return Rig(controls: controls, kid: kid, household: household, selection: selection,
                   visitors: visitors, coordinator: coordinator) {
            defer { defaults.removePersistentDomain(forName: name) }
            try removeSQLiteFixtureRoot(root)
        }
    }

    private static func makeSession(identity: ProfileIdentity, mode: ProfileMode = .owner,
                                    policy: ParentalControls,
                                    capabilities: ProfileCapabilities = .owner) -> ProfileSession {
        let trackers = WatchSync([])
        return ProfileSession(
            identity: identity, mode: mode,
            store: ExistingProfileStore(
                library: LibraryModel(store: InMemoryLibraryStore()),
                episodeProgress: EpisodeProgressStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
                watchSync: trackers, pushOutbox: PushOutbox(sync: trackers, requireJournal: true)),
            preferences: UserPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            capabilities: capabilities, ownerPolicy: policy)
    }

    private struct Rig: SQLiteBackedTestFixture {
        let controls: ParentalControls
        let kid: ProfileSession
        let household: HouseholdModel
        let selection: ProfileSelectionStore
        let visitors: VisitorProfileStorage
        let coordinator: ProfileCoordinator
        let cleanup: () throws -> Void

        var sqliteFixtureOwners: [AnyObject] { [kid, household, household.activeProfile, coordinator] }

        var retireSQLiteFixture: () async -> Void {
            { [kid, household] in
                let active = household.activeProfile
                await active.retireTestFixtureWork()
                if active !== kid { await kid.retireTestFixtureWork() }
            }
        }

        var removeSQLiteFixture: () throws -> Void { cleanup }
    }
}
