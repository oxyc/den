import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("AppModel profile activation production path")
struct AppModelProfileActivationTests {
    private let ownerID = "00112233445566778899aabbccddeeff"
    private let kidID = "11112222333344445555666677778888"

    @Test("terminal session resolutions preserve visible recovery and breadcrumb failure",
          arguments: [ProfileLibrarySessions.Resolution.profileUnavailable, .storageFailed])
    func terminalFailureMapping(expected: ProfileLibrarySessions.Resolution) async throws {
        let kidID = kidID
        let failKidOpen: PersistentProfileStorage.OpenFault = { entry in
            if entry.id.rawValue == kidID { throw InjectedFailure.storage }
        }
        let fixture = try makeFixture(
            snapshot: ProfileDirectorySnapshot(state: .valid(try directory(includeKid: expected == .storageFailed)),
                                               generation: "gen-1"),
            openFault: expected == .storageFailed ? failKidOpen : nil
        )
        defer { fixture.cleanUp() }

        fixture.selection.savePersistent(.init(rawValue: kidID), mode: .kid)
        let model = fixture.makeModel()
        model.activateProfilesAfterConfigRefresh(householdProfileAware: true)
        await fixture.events.waitForTerminalCount(1)

        #expect(model.profileLibrarySessions?.resolution == expected)
        #expect(model.profileCoordinator?.runtimeReady == false)
        #expect(!model.profileActivationPending, "the Owner-unlock recovery must become visible")
        #expect(!model.profileActivationRunning)
        #expect(fixture.events.values.last
            == ProfileActivationBreadcrumbs.Event.ended(.failed, lastStage: .selectedProfile, elapsedMs: 7))
        await model.profileLibrarySessions?.retireTestFixtureWork()
    }

    @Test("hard-update retirement restarts every held activation stage and fences its late completion",
          arguments: ActivationHoldStage.allCases)
    func hardUpdateRestartAndStaleCompletion(stage: ActivationHoldStage) async throws {
        let snapshot = ProfileDirectorySnapshot(state: .valid(try directory(includeKid: true)), generation: "gen-1")
        let blocker = ActivationBlocker(stage: stage, snapshot: snapshot)
        let fixture = try makeFixture(
            snapshot: snapshot,
            snapshotProvider: { await blocker.nextSnapshot() },
            beforePersistentSelection: { await blocker.beforePersistentSelection() }
        )
        defer { fixture.cleanUp() }

        fixture.selection.savePersistent(.init(rawValue: kidID), mode: .kid)
        let model = fixture.makeModel()
        let router = Router()
        router.permitsContent = { model.config.updateRequirement != .hard }
        let admission = ConfigRefreshAdmission(config: model.config, router: router)
        model.activateProfilesAfterConfigRefresh(householdProfileAware: true)
        await blocker.waitUntilHeld()

        admission.apply(.hard, onHard: model.retireProfileActivation, onAllowed: {})
        #expect(model.profileActivationPending)
        #expect(!model.profileActivationRunning)
        admission.apply(.none, onHard: model.retireProfileActivation,
                        onAllowed: { model.activateProfilesAfterConfigRefresh() })
        await fixture.events.waitForTerminalCount(2)

        #expect(model.profileLibrarySessions?.resolution == .ready)
        #expect(model.profileCoordinator?.runtimeReady == true)
        #expect(!model.profileActivationPending)
        #expect(fixture.events.terminalOutcomes == [.retired, .succeeded])

        blocker.release()
        await Task.yield()
        await Task.yield()
        #expect(fixture.events.terminalOutcomes == [.retired, .succeeded],
                "the cancellation-insensitive retired request cannot publish a late terminal event")
        await model.profileLibrarySessions?.retireTestFixtureWork()
    }

    private func makeFixture(
        snapshot: ProfileDirectorySnapshot,
        snapshotProvider: (@MainActor () async -> ProfileDirectorySnapshot)? = nil,
        beforePersistentSelection: @escaping @MainActor () async -> Void = {},
        openFault: PersistentProfileStorage.OpenFault? = nil
    ) throws -> Fixture {
        let name = "app-model-profile-activation-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let controlLibrary = LibraryModel(store: InMemoryLibraryStore())
        let householdSync = LibraryLogSync(library: controlLibrary, http: LogEdge(), statePath: nil,
                                           secure: InMemorySecureStore(), defaults: defaults)
        let events = ActivationEvents()
        let testing = AppModelProfileActivationTesting(
            defaults: defaults,
            visitorRoot: root.appendingPathComponent("visitors", isDirectory: true),
            persistentRoot: root.appendingPathComponent("persistent", isDirectory: true),
            householdSync: householdSync,
            snapshot: snapshotProvider ?? { snapshot },
            beforePersistentSelection: beforePersistentSelection,
            openFault: openFault,
            breadcrumbElapsed: { _ in 7 },
            breadcrumbReport: { events.append($0) }
        )
        return Fixture(name: name, defaults: defaults, root: root, householdSync: householdSync,
                       selection: ProfileSelectionStore(defaults: defaults), events: events, testing: testing)
    }

    private func directory(includeKid: Bool) throws -> ProfileDirectory {
        let kid = includeKid ? ",\"\(kidID)\":\(entry(id: kidID, role: "kid", key: String(repeating: "I", count: 43) + "="))" : ""
        let json = """
        {"format":4,"kind":"profiles","schema":1,"owner":"\(ownerID)",
         "migration":{"version":1,"attempt":"0123456789abcdef0123456789abcdef",
          "source":{"generation":7,"head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          "backup":{"id":"backup-7","digest":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
          "ownerProfile":"\(ownerID)",
          "ownerHead":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},
         "profiles":{"\(ownerID)":\(entry(id: ownerID, role: "owner", key: String(repeating: "E", count: 43) + "="))\(kid)}}
        """
        return try ProfileDirectory.read(JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))
    }

    private func entry(id: String, role: String, key: String) -> String {
        """
        {"id":"\(id)","role":"\(role)",
         "display":{"value":{"name":"\(role)"},"at":[1,0,"a1b2c3d4e5f60718"]},
         "library":{"value":{"keyVersion":1,"key":"\(key)"},"at":[1,1,"a1b2c3d4e5f60718"]},
         "policy":{"value":{"maximumAge":null,"unknownRatings":"allow"},"at":[1,2,"a1b2c3d4e5f60718"]},
         "deleted":{"value":false,"at":[1,3,"a1b2c3d4e5f60718"]}}
        """
    }

    private enum InjectedFailure: Error { case storage }

    @MainActor
    private struct Fixture {
        let name: String
        let defaults: UserDefaults
        let root: URL
        let householdSync: LibraryLogSync
        let selection: ProfileSelectionStore
        let events: ActivationEvents
        let testing: AppModelProfileActivationTesting

        func makeModel() -> AppModel {
            AppModel(environment: AppEnvironment(arguments: ["--uitesting"]), profileActivationTesting: testing)
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
    }
}

@MainActor
private final class ActivationEvents {
    private(set) var values: [ProfileActivationBreadcrumbs.Event] = []
    private var terminalWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    var terminalOutcomes: [ProfileActivationBreadcrumbs.Outcome] {
        values.compactMap { event in
            if case let .ended(outcome, _, _) = event { return outcome }
            return nil
        }
    }

    func append(_ event: ProfileActivationBreadcrumbs.Event) {
        values.append(event)
        let count = terminalOutcomes.count
        let ready = terminalWaiters.filter { count >= $0.count }
        terminalWaiters.removeAll { count >= $0.count }
        ready.forEach { $0.continuation.resume() }
    }

    func waitForTerminalCount(_ count: Int) async {
        if terminalOutcomes.count >= count { return }
        await withCheckedContinuation { terminalWaiters.append((count, $0)) }
    }
}

@MainActor
private final class ActivationBlocker {
    private let stage: ActivationHoldStage
    private let snapshot: ProfileDirectorySnapshot
    private var snapshotReads = 0
    private var selectionEntries = 0
    private var snapshotRelease: CheckedContinuation<ProfileDirectorySnapshot, Never>?
    private var selectionRelease: CheckedContinuation<Void, Never>?
    private var held: CheckedContinuation<Void, Never>?

    init(stage: ActivationHoldStage, snapshot: ProfileDirectorySnapshot) {
        self.stage = stage
        self.snapshot = snapshot
    }

    func nextSnapshot() async -> ProfileDirectorySnapshot {
        snapshotReads += 1
        switch (stage, snapshotReads) {
        case (.savedDirectory, 1), (.householdSync, 2):
            return await withCheckedContinuation {
                snapshotRelease = $0
                announceHeld()
            }
        case (.householdSync, 1):
            return ProfileDirectorySnapshot(state: .absent, generation: nil)
        default:
            return snapshot
        }
    }

    func beforePersistentSelection() async {
        selectionEntries += 1
        guard stage == .selectedProfile, selectionEntries == 1 else { return }
        await withCheckedContinuation {
            selectionRelease = $0
            announceHeld()
        }
    }

    func waitUntilHeld() async {
        if snapshotRelease != nil || selectionRelease != nil { return }
        await withCheckedContinuation { held = $0 }
    }

    func release() {
        snapshotRelease?.resume(returning: snapshot)
        snapshotRelease = nil
        selectionRelease?.resume()
        selectionRelease = nil
    }

    private func announceHeld() {
        held?.resume()
        held = nil
    }
}

enum ActivationHoldStage: CaseIterable, Sendable {
    case savedDirectory
    case householdSync
    case selectedProfile
}
