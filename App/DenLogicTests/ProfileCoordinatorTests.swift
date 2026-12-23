import DenKit
import Foundation
import Testing
@testable import Den

/// The Visitor / Owner coordinator half of `ProfileSessionTests`; the session and rig fixtures live there.
extension ProfileSessionTests {
    private func withCoordinatorRig<Value>(
        pin: String?, contentPolicy: ProfileContentPolicy? = nil,
        body: @MainActor @Sendable (CoordinatorRig) async throws -> Value
    ) async throws -> Value {
        try await withRetiredSQLiteFixture(
            { try coordinatorRig(pin: pin, contentPolicy: contentPolicy) }, operation: body
        )
    }

    @Test func profilesGateLeavesOwnerAndDefaultsUntouched() async throws {
        try await withCoordinatorRig(pin: nil) { rig in
        let before = rig.defaults.dictionaryRepresentation()

        let coordinator = ProfileCoordinator(enabled: false, household: rig.household, owner: rig.owner,
                                             controls: rig.controls, selection: rig.selection,
                                             visitors: rig.visitors)

        #expect(coordinator.switchToVisitor() == .disabled)
        #expect(rig.household.activeProfile === rig.owner)
        #expect(rig.defaults.dictionaryRepresentation() as NSDictionary == before as NSDictionary)
        }
    }

    @Test func visitorVisitRestoresAfterRelaunchWithoutSyncTrackerOrTasteSignals() async throws {
        try await withCoordinatorRig(pin: "1234") { rig in
        var coordinator: ProfileCoordinator? = ProfileCoordinator(
            enabled: true, household: rig.household, owner: rig.owner, controls: rig.controls,
            selection: rig.selection, visitors: rig.visitors)
        #expect(coordinator?.switchToVisitor() == .activated)
        let visitID = try #require(coordinator?.visitorID)
        let visitor = rig.household.activeProfile
        let item = MediaItem(identifier: MediaIdentifier(42, .movie), title: "Visitor title", overview: "",
                             posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
        await visitor.library.addToWatchlist(item)

        #expect(visitor.mode == .visitor)
        #expect(visitor.capabilities == .visitor)
        #expect(visitor.librarySync == nil)
        #expect(visitor.watchSync.isEmpty)
        #expect(visitor.ownerPolicy === rig.controls)
        #expect(visitor.discoveryRecords.isEmpty, "local Visitor activity is never a discovery/taste input")
        #expect((try await visitor.library.store.trackerEvents()).isEmpty)
        coordinator = nil // ordinary teardown must not retire the namespace
        #expect(FileManager.default.fileExists(atPath: rig.visitors.path(for: visitID).path))

        let relaunchedOwner = makeSession(identity: .existingOwner, policy: rig.controls)
        let relaunchedHousehold = HouseholdModel(activeProfile: relaunchedOwner)
        let relaunched = ProfileCoordinator(enabled: true, household: relaunchedHousehold,
                                            owner: relaunchedOwner, controls: rig.controls,
                                            selection: rig.selection, visitors: rig.visitors)
        await relaunchedHousehold.activeProfile.library.refresh()

        #expect(relaunched.visitorID == visitID)
        #expect(relaunchedHousehold.activeProfile.mode == .visitor)
        #expect(relaunched.runtimeReady, "a restored Visitor reopens straight into Visitor, not the Owner-unlock recovery")
        #expect(relaunchedHousehold.activeProfile.library.record(item.identifier)?.status.value == .watchlist)
        #expect(relaunched.switchToOwner(pin: "1234") == .activated)
        rig.household.activate(rig.owner)
        }
    }

    @Test func leavingVisitorUsesOwnerPINAndDisposesTheVisit() async throws {
        try await withCoordinatorRig(pin: "1234") { rig in
        let coordinator = ProfileCoordinator(enabled: true, household: rig.household, owner: rig.owner,
                                             controls: rig.controls, selection: rig.selection,
                                             visitors: rig.visitors)
        #expect(coordinator.switchToVisitor() == .activated)
        let visitID = try #require(coordinator.visitorID)
        let path = rig.visitors.path(for: visitID).path

        #expect(coordinator.switchToOwner() == .pinRequired)
        #expect(coordinator.switchToOwner(pin: "9999") == .incorrectPIN)
        #expect(rig.household.activeProfile.mode == .visitor)
        #expect(FileManager.default.fileExists(atPath: path))

        #expect(coordinator.switchToOwner(pin: "1234") == .activated)
        #expect(rig.household.activeProfile === rig.owner)
        #expect(coordinator.visitorID == nil)
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(rig.selection.load() == .init(mode: .owner, visitorID: nil))
        }
    }

    @Test func ownerCanEnterVisitorWithoutEnteringPIN() async throws {
        let inheritedPolicy = ProfileContentPolicy(maximumAge: 12, unknownRatings: .block)
        try await withCoordinatorRig(pin: "1234", contentPolicy: inheritedPolicy) { rig in
        let coordinator = ProfileCoordinator(enabled: true, household: rig.household, owner: rig.owner,
                                             controls: rig.controls, selection: rig.selection,
                                             visitors: rig.visitors)

        #expect(coordinator.switchToVisitor() == .activated)
        #expect(rig.household.activeProfile.mode == .visitor)
        #expect(rig.household.activeProfile.contentPolicy == inheritedPolicy,
                "Visitor inherits Owner's content policy rather than becoming an unrestricted escape")
        #expect(coordinator.switchToOwner(pin: "1234") == .activated)
        }
    }

    @Test func activeVisitorKeepsOwnerPINRemovalProtectedUntilTheVisitRetires() async throws {
        try await withCoordinatorRig(pin: "1234") { rig in
        let coordinator = ProfileCoordinator(enabled: true, household: rig.household, owner: rig.owner,
                                             controls: rig.controls, selection: rig.selection,
                                             visitors: rig.visitors)
        rig.controls.restrictedProfileExists = { [weak coordinator] in
            coordinator?.protectsOwnerPINRemoval ?? true
        }

        #expect(coordinator.switchToVisitor() == .activated)
        #expect(coordinator.protectsOwnerPINRemoval)
        #expect(!rig.controls.changePIN(current: "1234", to: ""),
                "a local removal must not weaken the active Visitor's return-to-Owner gate")
        #expect(rig.controls.changePIN(current: "1234", to: "5678"),
                "a non-empty replacement preserves the Visitor exit ceremony")

        rig.secure.set("", for: .pendingParentalPIN)
        rig.controls.reload()
        #expect(!rig.controls.acceptPINChange(current: "5678"),
                "a held remote removal is rechecked against the live Visitor under the PIN mutation lock")
        #expect(rig.controls.hasPIN)

        #expect(coordinator.switchToOwner(pin: "5678") == .activated)
        #expect(!coordinator.protectsOwnerPINRemoval)
        #expect(rig.controls.acceptPINChange(current: "5678"))
        #expect(!rig.controls.hasPIN)
        }
    }

    @Test func visitorWithoutAConfiguredPINReturnsToOwnerWithoutAPrompt() async throws {
        try await withCoordinatorRig(pin: nil) { rig in
        let coordinator = ProfileCoordinator(enabled: true, household: rig.household, owner: rig.owner,
                                             controls: rig.controls, selection: rig.selection,
                                             visitors: rig.visitors)

        #expect(coordinator.switchToVisitor() == .activated)
        #expect(!coordinator.ownerPINRequired)
        #expect(coordinator.switchToOwner() == .activated)
        #expect(rig.household.activeProfile === rig.owner)
        }
    }

    @Test func corruptRememberedProfileHidesOwnerUntilItsPINIsEntered() async throws {
        try await withCoordinatorRig(pin: "1234") { rig in
        rig.defaults.set(ProfileMode.visitor.rawValue, forKey: "den.profiles.activeMode.v1")
        rig.defaults.set("not-a-uuid", forKey: "den.profiles.visitorVisit.v1")

        let coordinator = ProfileCoordinator(enabled: true, household: rig.household, owner: rig.owner,
                                             controls: rig.controls, selection: rig.selection,
                                             visitors: rig.visitors)

        #expect(coordinator.requiresOwnerUnlock)
        #expect(coordinator.protectsOwnerPINRemoval,
                "an unresolved restricted selection must fail closed before Owner recovery")
        #expect(coordinator.switchToVisitor() == .pinRequired)
        #expect(coordinator.switchToOwner(pin: "0000") == .incorrectPIN)
        #expect(coordinator.requiresOwnerUnlock)
        #expect(coordinator.switchToOwner(pin: "1234") == .activated)
        #expect(!coordinator.requiresOwnerUnlock)
        #expect(rig.selection.load() == .init(mode: .owner, visitorID: nil))
        }
    }

    @Test func profileSentinelAndMalformedStateHoldLaunchForPrivacy() {
        let name = "profile-marker-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let selection = ProfileSelectionStore(defaults: defaults)

        #expect(!selection.requiresConfigResolution)
        selection.markProfileAware()
        #expect(selection.requiresConfigResolution)
        defaults.set("future-or-corrupt", forKey: "den.profiles.activeMode.v1")
        #expect(selection.hasRestrictedMarker)
        #expect(selection.loadResult() == .invalid)
    }

    @Test func missingModeWithVisitorIDRequiresExplicitOwnerRecovery() async throws {
        try await withCoordinatorRig(pin: "1234") { rig in
        rig.defaults.set(UUID().uuidString, forKey: "den.profiles.visitorVisit.v1")

        let coordinator = ProfileCoordinator(enabled: true, household: rig.household, owner: rig.owner,
                                             controls: rig.controls, selection: rig.selection,
                                             visitors: rig.visitors)
        #expect(coordinator.requiresOwnerUnlock)
        #expect(coordinator.switchToOwner(pin: "1234") == .activated)
        }
    }

    @Test func unopenableRememberedVisitorRequiresExplicitOwnerRecovery() async throws {
        try await withCoordinatorRig(pin: "1234") { rig in
        let id = UUID()
        rig.selection.saveVisitor(id)
        let path = rig.visitors.path(for: id)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a directory".utf8).write(to: path)

        let coordinator = ProfileCoordinator(enabled: true, household: rig.household, owner: rig.owner,
                                             controls: rig.controls, selection: rig.selection,
                                             visitors: rig.visitors)
        #expect(coordinator.requiresOwnerUnlock)
        #expect(!coordinator.runtimeReady, "an unopenable Visitor must stay on recovery, never open Owner")
        #expect(coordinator.switchToOwner(pin: "1234") == .activated)
        }
    }

    @Test func soleDirectoryRestoresVisitorWhenSelectionDefaultsWereTorn() async throws {
        try await withCoordinatorRig(pin: nil) { rig in
        let id = UUID()
        let orphan = rig.visitors.path(for: id)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)

        let coordinator = ProfileCoordinator(enabled: true, household: rig.household, owner: rig.owner,
                                             controls: rig.controls, selection: rig.selection,
                                             visitors: rig.visitors, recoveringRestrictedHistory: true)
        #expect(!coordinator.requiresOwnerUnlock)
        #expect(coordinator.visitorID == id)
        #expect(rig.household.activeProfile.mode == .visitor)
        #expect(rig.selection.load() == .init(mode: .visitor, visitorID: id))
        #expect(coordinator.switchToOwner() == .activated)
        }
    }

    @Test func ambiguousDirectoryOnlyHistoryRequiresExplicitOwnerRecovery() async throws {
        try await withCoordinatorRig(pin: nil) { rig in
        let first = rig.visitors.path(for: UUID())
        let second = rig.visitors.path(for: UUID())
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)

        let coordinator = ProfileCoordinator(enabled: true, household: rig.household, owner: rig.owner,
                                             controls: rig.controls, selection: rig.selection,
                                             visitors: rig.visitors, recoveringRestrictedHistory: true)
        #expect(coordinator.requiresOwnerUnlock)
        #expect(coordinator.switchToOwner() == .activated)
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(!FileManager.default.fileExists(atPath: second.path))
        }
    }

    @Test func ownerMarkerCannotOverrideAnUnaccountedVisitorNamespace() async throws {
        try await withCoordinatorRig(pin: "1234") { rig in
        rig.selection.saveOwner(retiring: nil)
        let id = UUID()
        try FileManager.default.createDirectory(at: rig.visitors.path(for: id), withIntermediateDirectories: true)

        let coordinator = ProfileCoordinator(enabled: true, household: rig.household, owner: rig.owner,
                                             controls: rig.controls, selection: rig.selection,
                                             visitors: rig.visitors, recoveringRestrictedHistory: true)

        #expect(!coordinator.requiresOwnerUnlock)
        #expect(coordinator.visitorID == id)
        #expect(rig.household.activeProfile.mode == .visitor)
        #expect(coordinator.switchToOwner(pin: "1234") == .activated)
        }
    }

    @Test("Owner mode with an orphan Visitor key requires recovery", arguments: [UUID().uuidString, "malformed"])
    func ownerModeWithOrphanVisitorKeyRequiresRecovery(orphan: String) async throws {
        try await withCoordinatorRig(pin: "1234") { rig in
        rig.defaults.set(ProfileMode.owner.rawValue, forKey: "den.profiles.activeMode.v1")
        rig.defaults.set(orphan, forKey: "den.profiles.visitorVisit.v1")

        let coordinator = ProfileCoordinator(enabled: true, household: rig.household, owner: rig.owner,
                                             controls: rig.controls, selection: rig.selection,
                                             visitors: rig.visitors, recoveringRestrictedHistory: true)

        #expect(coordinator.requiresOwnerUnlock)
        #expect(coordinator.switchToOwner(pin: "0000") == .incorrectPIN)
        #expect(coordinator.switchToOwner(pin: "1234") == .activated)
        #expect(rig.selection.load() == .init(mode: .owner, visitorID: nil))
        }
    }

    @Test func configFailureRestoresAwareStateButExplicitOffOnlyKeepsRestrictedRecovery() {
        let name = "profile-activation-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let selection = ProfileSelectionStore(defaults: defaults)

        #expect(AppModel.profileActivation(.unavailable, selection: selection,
                                           hasPersistedVisits: false) == .inactive)
        selection.markProfileAware()
        selection.saveOwner(retiring: nil)
        #expect(AppModel.profileActivation(.unavailable, selection: selection,
                                           hasPersistedVisits: false) == .full)
        #expect(AppModel.profileActivation(.disabled, selection: selection,
                                           hasPersistedVisits: false) == .inactive)

        selection.saveVisitor(UUID())
        #expect(AppModel.profileActivation(.disabled, selection: selection,
                                           hasPersistedVisits: false) == .recoveryOnly)
        #expect(AppModel.profileActivation(.unavailable, selection: selection,
                                           hasPersistedVisits: false) == .full)
    }
}
