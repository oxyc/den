import DenKit
@testable import DenLibraryClient
import Foundation
import Synchronization
import Testing
// Shared transport coverage intentionally keeps its route-faithful edge beside the tests that use it.
// swiftlint:disable file_length
@MainActor
@Suite("Fixed-key remote library sync")
struct RemoteLibrarySyncTests {
    private let key = Data(repeating: 0x42, count: 32)
    private let edgeURL = URL(string: "https://edge.test/runtime")!
    @Test("two clients push and pull one converged library")
    func convergence() async throws {
        let edge = RuntimeEdge()
        let firstStore = InMemoryLibraryStore()
        let secondStore = InMemoryLibraryStore()
        let firstModel = LibraryModel(store: firstStore)
        let secondModel = LibraryModel(store: secondStore)
        let paths = temporaryPaths(2)
        defer { paths.forEach { try? FileManager.default.removeItem(atPath: $0) } }
        let first = try runtime(firstModel, edge, path: paths[0], device: "0000000000000001")
        let second = try runtime(secondModel, edge, path: paths[1], device: "0000000000000002")
        let item = MediaItem(identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
                             posterPath: "/poster.jpg", backdropPath: nil, voteAverage: 8,
                             releaseDate: nil)

        await firstModel.addToWatchlist(item)
        _ = await first.sync()
        _ = await second.sync()
        #expect(await secondStore.item(item.identifier)?.status.value == .watchlist)

        await secondModel.toggleWatched(item)
        _ = await second.sync()
        _ = await first.sync()
        #expect(await firstStore.item(item.identifier)?.status.value == .watched)
        #expect(await edge.hosts() == ["edge.test"], "the caller's explicit edge origin is the only one used")
    }

    @Test("iOS heartbeats converge with web and TV directory fields")
    func deviceDirectoryConvergence() async throws {
        let edge = RuntimeEdge()
        let firstID = "0000000000000001"
        let secondID = "0000000000000002"
        let television = "0000000000000003"
        let firstSettings = LibraryDeviceSettings(identity: .init(id: firstID), name: "iPhone")
        let secondSettings = LibraryDeviceSettings(identity: .init(id: secondID), name: "iPad")
        let paths = temporaryPaths(2)
        defer { paths.forEach { try? FileManager.default.removeItem(atPath: $0) } }
        let first = try runtime(LibraryModel(store: InMemoryLibraryStore()), edge, path: paths[0],
                                device: firstID, settings: firstSettings)
        let second = try runtime(LibraryModel(store: InMemoryLibraryStore()), edge, path: paths[1],
                                 device: secondID, settings: secondSettings)

        _ = await first.sync()
        _ = await second.sync()
        _ = await first.sync()
        var firstValues = await firstSettings.settings()["devices"] ?? [:]
        var secondValues = await secondSettings.settings()["devices"] ?? [:]
        #expect(firstValues["\(secondID).name"] == .some(.string("iPad")))
        #expect(secondValues["\(firstID).name"] == .some(.string("iPhone")))

        let play = Pairing.newPlayKey()
        await firstSettings.apply(["devices": [
            "\(television).name": .string("LG TV"),
            "\(television).kind": .string("tv"),
            "\(television).play": .string(play),
            "\(television).pending": .stringArray(["https://private.example/manifest.json?token=secret"]),
            "\(television).next-protocol": .intArray([5]),
        ]])
        _ = await first.sync()
        _ = await second.sync()
        firstValues = await firstSettings.settings()["devices"] ?? [:]
        secondValues = await secondSettings.settings()["devices"] ?? [:]
        #expect(secondValues["\(television).play"] == .some(.string(play)))
        #expect(secondValues["\(television).pending"]
            == .some(.stringArray(["https://private.example/manifest.json?token=secret"])))
        #expect(secondValues["\(television).next-protocol"] == .some(.intArray([5])))
        #expect(firstValues == secondValues)

        await firstSettings.remove(television)
        _ = await first.sync()
        _ = await second.sync()
        secondValues = await secondSettings.settings()["devices"] ?? [:]
        #expect(secondValues["\(television).name"] == .some(nil))
        #expect(secondValues["\(television).play"] == .some(nil))
        #expect(secondValues["\(television).pending"] == .some(nil))
        #expect(secondValues["\(television).next-protocol"] == .some(nil))
        let secondDevices = await secondSettings.devices()
        #expect(!secondDevices.contains { $0.id == television })
    }

    @Test("an in-memory iOS directory rehydrates at a saved head and retires stale TV capabilities")
    func deviceDirectoryRehydration() async throws {
        let edge = RuntimeEdge()
        let mobile = "0000000000000001"
        let television = "0000000000000003"
        let forgotten = "0000000000000004"
        let play = Pairing.newPlayKey()
        let legacy = FixedDeviceSettings(values: [
            "\(mobile).name": .string("Old Apple TV"),
            "\(mobile).kind": .string("tv"),
            "\(mobile).play": .string(play),
            "\(mobile).control": .int(1),
            "\(mobile).pending": .stringArray(["https://private.example/manifest.json?token=secret"]),
            "\(television).name": .string("Samsung TV"),
            "\(television).kind": .string("tv"),
            "\(television).future-capability": .intArray([7]),
            "\(forgotten).name": .string("Old browser"),
            "\(forgotten).kind": .string("browser"),
            "\(forgotten).future-capability": .string("must be tombstoned"),
        ])
        let path = temporaryPaths(1)[0]
        defer { try? FileManager.default.removeItem(atPath: path) }
        let oldRuntime = try runtime(LibraryModel(store: InMemoryLibraryStore()), edge, path: path,
                                     device: mobile, settings: legacy)
        _ = await oldRuntime.sync()

        let mobileSettings = LibraryDeviceSettings(identity: .init(id: mobile), name: "iPhone")
        await mobileSettings.remove(forgotten)
        let relaunched = try runtime(LibraryModel(store: InMemoryLibraryStore()), edge, path: path,
                                    device: mobile, settings: mobileSettings)
        _ = await relaunched.sync()

        let values = await mobileSettings.settings()["devices"] ?? [:]
        #expect(values["\(television).name"] == .some(.string("Samsung TV")))
        #expect(values["\(television).future-capability"] == .some(.intArray([7])))
        #expect(values["\(mobile).name"] == .some(.string("iPhone")))
        #expect(values["\(mobile).kind"] == .some(.string("browser")))
        #expect(values["\(mobile).play"] == .some(nil))
        #expect(values["\(mobile).control"] == .some(nil))
        #expect(values["\(mobile).pending"] == .some(nil))
        #expect(values["\(forgotten).name"] == .some(nil))
        #expect(values["\(forgotten).future-capability"] == .some(nil))
    }

    @Test("an invalid key fails locally without touching the network")
    func invalidKey() throws {
        let edge = RuntimeEdge()
        #expect(throws: RemoteLibrarySync.ConfigurationError.invalidLibraryKey) {
            _ = try RemoteLibrarySync(
                library: LibraryModel(store: InMemoryLibraryStore()), http: edge, edgeURL: edgeURL,
                libraryKey: Data(repeating: 1, count: 31),
                deviceIdentity: { .init(id: "0000000000000001") }, statePath: ":memory:"
            )
        }
        #expect(edge.requestCount() == 0)
    }

    @Test("profile observation requires a fresh authenticated pull to an existing head")
    func authenticatedProfileObservation() async throws {
        let edge = RuntimeEdge(existing: true)
        let sync = try runtime(LibraryModel(store: InMemoryLibraryStore()), edge,
                               path: ":memory:", device: "0000000000000001")
        #expect(await sync.authenticatedProfileDirectory() == nil)
        #expect(await sync.sync() == .completed(changed: 0))
        #expect(await sync.authenticatedProfileDirectory()?.state == .absent)
    }

    @Test("rotation flush requires both a reached head and complete local delivery")
    func rotationFlushReceipt() async throws {
        let edge = RuntimeEdge(existing: true)
        let model = LibraryModel(store: InMemoryLibraryStore())
        let sync = try runtime(model, edge, path: ":memory:", device: "0000000000000001")
        let item = MediaItem(identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
                             posterPath: nil, backdropPath: nil, voteAverage: 8, releaseDate: nil)
        await model.addToWatchlist(item)
        edge.setBatchOffline(true)

        #expect(!(await sync.flushForKeyRotation()), "a swallowed batch failure must not authorize retirement")
        edge.setBatchOffline(false)
        #expect(await sync.flushForKeyRotation(), "a later reached-head pass delivers the retained local row")
    }

    @Test("creating a missing log does not count as observing it")
    func createdLogNeedsConfirmationPull() async throws {
        let edge = RuntimeEdge()
        let settings = FixedDeviceSettings(values: ["0000000000000001.name": .string("iPhone")])
        let sync = try runtime(LibraryModel(store: InMemoryLibraryStore()), edge,
                               path: ":memory:", device: "0000000000000001", settings: settings)
        _ = await sync.sync()
        #expect(await sync.authenticatedProfileDirectory() == nil)
        _ = await sync.sync()
        #expect(await sync.authenticatedProfileDirectory()?.state == .absent)
    }

    @Test("a busy call supersedes authentication from the in-flight pull")
    func busyIsNotAuthenticated() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(existing: true, gate: gate)
        let sync = try runtime(LibraryModel(store: InMemoryLibraryStore()), edge,
                               path: ":memory:", device: "0000000000000001")
        let pass = Task { await sync.sync() }
        await gate.waitUntilEntered()
        #expect(await sync.sync() == .busy)
        #expect(await sync.authenticatedProfileDirectory() == nil)
        await gate.release()
        #expect(await pass.value == .completed(changed: 0))
        #expect(await sync.authenticatedProfileDirectory() == nil)
        _ = await sync.sync()
        #expect(await sync.authenticatedProfileDirectory()?.state == .absent,
                "only a later unsuperseded pass can authenticate control state")
    }

    @Test("a moved library stops permanently and never publishes local changes")
    func movedStops() async throws {
        let edge = RuntimeEdge(retired: true)
        let model = LibraryModel(store: InMemoryLibraryStore())
        let sync = try runtime(model, edge, path: ":memory:", device: "0000000000000001")

        #expect(await sync.sync() == .moved)
        let requests = edge.requestCount()
        #expect(requests == 1)
        #expect(await sync.sync() == .moved)
        #expect(edge.requestCount() == requests, "the moved latch must make no later request")
        #expect(model.contentRevision == 0)
    }

    @Test("a bodyless 426 persists by library and only a newer compatible wire clears it")
    func bodylessUpgradeRequiredPersists() async throws {
        let edge = RuntimeEdge(existing: true, refuseWireThrough: 4)
        let store = InMemoryLibraryStore()
        let model = LibraryModel(store: store)
        let path = temporaryPaths(1)[0]
        defer { try? FileManager.default.removeItem(atPath: path) }
        let item = MediaItem(identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
                             posterPath: nil, backdropPath: nil, voteAverage: 8, releaseDate: nil)
        await model.addToWatchlist(item)
        let refused = try runtime(model, edge, path: path, device: "0000000000000001", wireVersion: 4)

        #expect(await refused.sync() == .updateRequired(minimum: nil))
        #expect(edge.requestCount() == 1)
        #expect(await refused.sync() == .updateRequired(minimum: nil))
        #expect(edge.requestCount() == 1, "the refusing build must attempt no later library route")
        #expect(await store.item(item.identifier)?.status.value == .watchlist,
                "the compatibility latch must preserve queued local state")
        refused.setActive(false)

        edge.setOffline(true)
        let relaunched = try runtime(model, edge, path: path, device: "0000000000000001", wireVersion: 4)
        #expect(await relaunched.sync() == .updateRequired(minimum: nil))
        #expect(edge.requestCount() == 1,
                "the latch must survive reconstruction and an offline launch under the exact library key")
        relaunched.setActive(false)

        edge.setOffline(false)
        let updated = try runtime(model, edge, path: path, device: "0000000000000001", wireVersion: 5)
        #expect(await updated.sync() == .completed(changed: 0))
        #expect(edge.requestCount() > 1, "a newer wire gets one authenticated recovery pass")
        #expect(edge.batchCount() == 1, "the compatible pass delivers the queued local state")
        #expect(await updated.sync() == .completed(changed: 0),
                "reaching the current head clears the compatibility latch")
    }

    @Test("a direct exact write promotes a bodyless 426 and retires the mobile runtime before another request")
    func directWritePromotesUpgradeRequired() async throws {
        let edge = RuntimeEdge(existing: true)
        let sync = try runtime(
            LibraryModel(store: InMemoryLibraryStore()), edge, path: ":memory:",
            device: "0000000000000001", wireVersion: 4
        )
        _ = await sync.sync()
        var observed: Int??
        sync.onUpdateRequired = { minimum in observed = .some(minimum) }
        let log = try #require(sync.openLog())
        edge.setRefuseWireThrough(4)
        let row = SettingsRow(schema: 2, name: "recovery", values: [:])

        #expect(!(await log.writeRecovery(row, basedOn: 0)))

        #expect(observed != nil, "the direct operation must notify its owner before returning")
        #expect(sync.openLog() == nil, "the refusing runtime must retire its auxiliary log root immediately")
        let requests = edge.requestCount()
        #expect(await sync.sync() == .updateRequired(minimum: nil),
                "self-retirement must preserve the terminal cause for the owning session")
        #expect(edge.requestCount() == requests, "retired mobile work must issue no subsequent request")
    }

    @Test("an administration refusal is pinned to its owning host wire and a newer host recovers it")
    func administrationRefusalUsesOwningWire() async throws {
        let edge = RuntimeEdge(existing: true)
        let model = LibraryModel(store: InMemoryLibraryStore())
        let path = temporaryPaths(1)[0]
        defer { try? FileManager.default.removeItem(atPath: path) }
        let refused = try runtime(model, edge, path: path, device: "0000000000000001", wireVersion: 5)
        var observed: Int??
        refused.onUpdateRequired = { minimum in observed = .some(minimum) }

        await refused.rememberUpdateRequired(nil)

        #expect(observed != nil)
        #expect(await refused.sync() == .updateRequired(minimum: nil))
        let requests = edge.requestCount()
        #expect(requests == 0)

        let updated = try runtime(model, edge, path: path, device: "0000000000000001", wireVersion: 6)
        #expect(await updated.sync() == .completed(changed: 0))
        #expect(edge.requestCount() > requests)
    }

    @Test("profile-aware household withholds title activity")
    func profileActivityIsWithheld() async throws {
        let edge = RuntimeEdge(existing: true, wireMinimum: 5)
        let store = InMemoryLibraryStore()
        let model = LibraryModel(store: store)
        let sync = try runtime(model, edge, path: ":memory:", device: "0000000000000001", wireVersion: 5)
        let item = MediaItem(identifier: MediaIdentifier(13, .movie), title: "Forrest Gump", overview: "",
                             posterPath: "/poster.jpg", backdropPath: nil, voteAverage: 8,
                             releaseDate: nil)
        await model.addToWatchlist(item)

        _ = await sync.sync()
        #expect(edge.batchCount() == 0, "profile activity must stay in a profile library")
        #expect(await store.item(item.identifier)?.status.value == .watchlist, "withholding does not erase local state")
    }

    @Test("inactive generations make no request")
    func inactive() async throws {
        let edge = RuntimeEdge()
        let sync = try runtime(LibraryModel(store: InMemoryLibraryStore()), edge,
                               path: ":memory:", device: "0000000000000001")
        sync.setActive(false)
        #expect(await sync.sync() == .inactive)
        #expect(await sync.authenticatedProfileDirectory() == nil)
        #expect(edge.requestCount() == 0)
        #expect(sync.openLog() == nil)
    }

    @Test("deactivation during a pull cannot push or register the old authority")
    func deactivateDuringPull() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        let model = LibraryModel(store: InMemoryLibraryStore())
        let sync = try runtime(model, edge, path: ":memory:", device: "0000000000000001")
        let item = MediaItem(identifier: MediaIdentifier(603, .movie), title: "The Matrix", overview: "",
                             posterPath: "/poster.jpg", backdropPath: nil, voteAverage: 8,
                             releaseDate: nil)
        await model.addToWatchlist(item)
        let revision = model.contentRevision

        let pass = Task { await sync.sync() }
        await gate.waitUntilEntered()
        sync.setActive(false)
        await gate.release()

        #expect(await pass.value == .inactive)
        #expect(await sync.authenticatedProfileDirectory() == nil)
        #expect(edge.requestCount() == 1, "only the held pull reached den-edge")
        #expect(edge.batchCount() == 0, "the old key must not push after deactivation")
        #expect(model.contentRevision == revision, "the inactive pass must not publish into the visible model")
    }

    @Test("caller cancellation stops the owned log pass")
    func cancelledCallerStopsPass() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        let model = LibraryModel(store: InMemoryLibraryStore())
        let sync = try runtime(model, edge, path: ":memory:", device: "0000000000000001")
        let item = MediaItem(identifier: MediaIdentifier(680, .movie), title: "Pulp Fiction", overview: "",
                             posterPath: "/poster.jpg", backdropPath: nil, voteAverage: 8,
                             releaseDate: nil)
        await model.addToWatchlist(item)
        let revision = model.contentRevision

        let pass = Task { await sync.sync() }
        await gate.waitUntilEntered()
        pass.cancel()
        await gate.release()

        #expect(await pass.value == .inactive)
        #expect(await sync.authenticatedProfileDirectory() == nil)
        #expect(edge.requestCount() == 1, "only the held pull reached den-edge")
        #expect(edge.batchCount() == 0, "a cancelled caller must cancel its owned log pass")
        #expect(model.contentRevision == revision)
    }

    private func runtime(_ model: LibraryModel, _ edge: RuntimeEdge, path: String, device: String,
                         settings: (any SettingsSyncing)? = nil,
                         wireVersion: Int = LibraryLogClient.wireVersion) throws -> RemoteLibrarySync {
        try RemoteLibrarySync(
            library: model, http: edge, edgeURL: edgeURL, libraryKey: key,
            deviceIdentity: { LibraryDeviceIdentityResolution(id: device) },
            statePath: path, settings: settings, wireVersion: wireVersion
        )
    }

    private func temporaryPaths(_ count: Int) -> [String] {
        (0..<count).map { _ in
            FileManager.default.temporaryDirectory.appending(path: "remote-sync-\(UUID()).sqlite").path
        }
    }

}

private actor FixedDeviceSettings: SettingsSyncing {
    let values: [String: ConfigValue?]

    init(values: [String: ConfigValue?]) {
        self.values = values
    }

    func settings() -> [String: [String: ConfigValue?]] { ["devices": values] }
    func apply(_ changes: [String: [String: ConfigValue?]]) {}
}

final class RuntimeEdge: HTTPClient, @unchecked Sendable {
    private struct Entry: Sendable {
        let k: String
        let seq: Int
        let v: String
    }

    private struct State: Sendable {
        var existing: Bool
        var retired: Bool
        var wireMinimum: Int
        var rows: [String: Entry] = [:]
        var head = 0
        var requests = 0
        var batches = 0
        var hosts: Set<String> = []
        var generation = "gen1"
        var offline = false
        var changesRequests = 0
        var changesPageSize: Int?
        var failChangesAt: Int?
        var inboxAppends = 0
        /// `/inbox/listening`'s answer for every queue; nil answers 404, as a den-edge before the route did.
        var listening: Bool?
        /// The `tv` lanes `/wake/targets` lists as wakeable; nil answers 404.
        var wakeableLanes: [String]?
        var batchOffline = false
        var profileSetupInProgress = false
        var refuseWireThrough: Int?
        var refuseMemberRoutes = false
    }

    private let state: Mutex<State>
    private let gate: RequestGate?
    private let heldChangesGate: RequestGate?
    private let inboxGate: RequestGate?
    private let listeningGate: RequestGate?

    init(existing: Bool = false, retired: Bool = false, wireMinimum: Int = 4,
         refuseWireThrough: Int? = nil,
         gate: RequestGate? = nil, heldChangesGate: RequestGate? = nil, inboxGate: RequestGate? = nil,
         listeningGate: RequestGate? = nil) {
        state = Mutex(State(existing: existing, retired: retired, wireMinimum: wireMinimum,
                            refuseWireThrough: refuseWireThrough))
        self.gate = gate
        self.heldChangesGate = heldChangesGate
        self.inboxGate = inboxGate
        self.listeningGate = listeningGate
    }

    func requestCount() -> Int { state.withLock(\.requests) }
    func changesRequestCount() -> Int { state.withLock(\.changesRequests) }
    func batchCount() -> Int { state.withLock(\.batches) }
    func inboxAppendCount() -> Int { state.withLock(\.inboxAppends) }
    func hosts() async -> Set<String> { state.withLock(\.hosts) }
    func setOffline(_ value: Bool) { state.withLock { $0.offline = value } }
    func setRefuseWireThrough(_ value: Int?) { state.withLock { $0.refuseWireThrough = value } }
    func setRefuseMemberRoutes(_ value: Bool) { state.withLock { $0.refuseMemberRoutes = value } }
    func setListening(_ value: Bool?) { state.withLock { $0.listening = value } }
    func setWakeableLanes(_ lanes: [String]?) { state.withLock { $0.wakeableLanes = lanes } }
    func setBatchOffline(_ value: Bool) { state.withLock { $0.batchOffline = value } }
    func setProfileSetupInProgress(_ value: Bool) { state.withLock { $0.profileSetupInProgress = value } }
    func failChanges(afterSuccessful count: Int, pageSize: Int) {
        state.withLock {
            $0.changesPageSize = pageSize
            $0.failChangesAt = $0.changesRequests + count + 1
        }
    }
    func replaceGeneration(with generation: String) {
        state.withLock {
            $0.generation = generation
            $0.rows = [:]
            $0.head = 0
        }
    }
    func containsDocument(named name: String, keys: LibraryWire.Keys) -> Bool {
        state.withLock { state in
            state.rows.values.contains { entry in
                guard case .row(.document(let document)) = LibraryWire.openEntry(k: entry.k, v: entry.v, keys: keys)
                else { return false }
                return document.name == name
            }
        }
    }

    func opened(keys: LibraryWire.Keys) -> [LibraryWire.Opened] {
        state.withLock { state in
            state.rows.values.map { LibraryWire.openEntry(k: $0.k, v: $0.v, keys: keys) }
        }
    }

    func inject(k: String, v: String) {
        state.withLock { state in
            state.existing = true
            state.head += 1
            state.rows[k] = Entry(k: k, seq: state.head, v: v)
        }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        state.withLock {
            $0.requests += 1
            if let host = url.host { $0.hosts.insert(host) }
        }
        if let through = state.withLock(\.refuseWireThrough),
           (request.value(forHTTPHeaderField: "x-den-wire").flatMap(Int.init) ?? 0) <= through {
            let response = HTTPURLResponse(url: url, statusCode: 426, httpVersion: nil, headerFields: [:])!
            return (Data(), response)
        }
        if url.path.contains("/lib/"), state.withLock(\.refuseMemberRoutes),
           request.value(forHTTPHeaderField: "x-den-library-member") != nil {
            let response = HTTPURLResponse(url: url, statusCode: 426, httpVersion: nil, headerFields: [:])!
            return (Data(), response)
        }
        if state.withLock(\.retired) {
            return answer(url, status: 410, body: ["error": "library_moved"])
        }
        if profileSetupBlocks(url) {
            return answer(url, status: 409, body: ["error": "migration_in_progress"])
        }
        if url.path.hasSuffix("/changes") {
            await holdChangesRequest(url)
            let shouldFail = state.withLock { state in
                state.changesRequests += 1
                return state.offline || state.failChangesAt == state.changesRequests
            }
            if shouldFail { throw URLError(.notConnectedToInternet) }
            try await holdUntilWrite(url)
            return changes(url)
        }
        if url.path.hasSuffix("/batch") {
            try requireBatchOnline()
            return try batch(request, url: url)
        }
        if url.path.hasSuffix("/member"), request.httpMethod == "PUT" {
            return answer(url, body: ["ok": true], wireMinimum: state.withLock(\.wireMinimum))
        }
        if let inboxAnswer = await inboxAnswer(request, url) { return inboxAnswer }
        return answer(url, status: 404, body: ["error": "not_found"])
    }

    /// The inbox and wake routes a paired phone uses to reach a TV; nil for any other path.
    private func inboxAnswer(_ request: URLRequest, _ url: URL) async -> (Data, HTTPURLResponse)? {
        if url.path.hasSuffix("/inbox/append"), request.httpMethod == "POST" {
            state.withLock { $0.inboxAppends += 1 }
            if let inboxGate { await inboxGate.hold() }
            return answer(url, body: ["ok": true])
        }
        if url.path.hasSuffix("/inbox/listening"), let listening = state.withLock(\.listening) {
            if let listeningGate { await listeningGate.hold() }
            return answer(url, body: ["listening": listening])
        }
        if url.path.hasSuffix("/wake/targets"), let lanes = state.withLock(\.wakeableLanes) {
            return answer(url, body: ["targets": lanes.map { lane in
                ["id": String(repeating: "b", count: 32), "name": "Living room", "tv": lane, "registered": true,
                 "wakeable": true, "online": false, "lastSeenAt": NSNull()] as [String: Any]
            }])
        }
        return nil
    }

    private func holdChangesRequest(_ url: URL) async {
        if let gate { await gate.hold() }
        if Self.isHeldChangesRequest(url), let heldChangesGate { await heldChangesGate.hold() }
    }

    /// den-edge's held read (`?wait=`, library-v2 §2): nothing after `since` holds the answer until a write lands or the
    /// wait runs out.
    private func holdUntilWrite(_ url: URL) async throws {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let wait = query.first(where: { $0.name == "wait" })?.value.flatMap(Int.init) else { return }
        let since = query.first(where: { $0.name == "since" })?.value.flatMap(Int.init) ?? 0
        let deadline = ContinuousClock.now + .seconds(wait)
        while state.withLock({ $0.head <= since }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func isHeldChangesRequest(_ url: URL) -> Bool {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .contains(where: { $0.name == "wait" }) == true
    }

    private func profileSetupBlocks(_ url: URL) -> Bool {
        state.withLock(\.profileSetupInProgress)
            && (url.path.hasSuffix("/changes") || url.path.hasSuffix("/batch"))
    }

    private func requireBatchOnline() throws {
        if state.withLock(\.batchOffline) { throw URLError(.notConnectedToInternet) }
    }

    private func changes(_ url: URL) -> (Data, HTTPURLResponse) {
        guard state.withLock(\.existing) else {
            return answer(url, status: 404, body: ["error": "not_found", "generation": state.withLock(\.generation)])
        }
        let since = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "since" })?.value.flatMap(Int.init) ?? 0
        let snapshot = state.withLock { state in
            let all = state.rows.values.filter { $0.seq > since }.sorted { $0.seq < $1.seq }
            let entries = state.changesPageSize.map { Array(all.prefix($0)) } ?? all
            return ChangesSnapshot(entries: entries, head: state.head, wireMinimum: state.wireMinimum,
                                   generation: state.generation, more: entries.count < all.count)
        }
        return answer(url, body: ["entries": snapshot.entries.map(entry), "head": snapshot.head,
                                  "more": snapshot.more, "generation": snapshot.generation],
                      wireMinimum: snapshot.wireMinimum)
    }

    private struct ChangesSnapshot: Sendable {
        let entries: [Entry]
        let head: Int
        let wireMinimum: Int
        let generation: String
        let more: Bool
    }

    private struct WireWrite: Decodable, Sendable {
        let k: String
        let base: Int
        let v: String
    }

    private struct WriteEnvelope: Decodable, Sendable { let writes: [WireWrite] }

    private struct Applied: Sendable { let k: String; let seq: Int }
    private struct Conflict: Sendable { let k: String; let seq: Int; let v: String? }

    private struct BatchResult: Sendable {
        var applied: [Applied] = []
        var conflicts: [Conflict] = []
        var head = 0
        var wireMinimum = 0
    }

    private func batch(_ request: URLRequest, url: URL) throws -> (Data, HTTPURLResponse) {
        let writes = try JSONDecoder().decode(WriteEnvelope.self, from: request.httpBody ?? Data()).writes
        let result = state.withLock { state -> BatchResult in
            state.batches += 1
            state.existing = true
            if let minimum = request.value(forHTTPHeaderField: "x-den-wire-min").flatMap(Int.init) {
                state.wireMinimum = max(state.wireMinimum, minimum)
            }
            var result = BatchResult()
            for write in writes { apply(write, to: &state, result: &result) }
            result.head = state.head
            result.wireMinimum = state.wireMinimum
            return result
        }
        let applied = result.applied.map { ["k": $0.k, "seq": $0.seq] as [String: Any] }
        let conflicts = result.conflicts.map { conflict -> [String: Any] in
            var value: [String: Any] = ["k": conflict.k, "seq": conflict.seq]
            if let sealed = conflict.v { value["v"] = sealed }
            return value
        }
        return answer(url, body: ["head": result.head, "applied": applied,
                                  "conflicts": conflicts, "generation": state.withLock(\.generation)],
                      wireMinimum: result.wireMinimum)
    }

    private func apply(_ write: WireWrite, to state: inout State, result: inout BatchResult) {
        let current = state.rows[write.k]
        guard (current?.seq ?? 0) == write.base else {
            result.conflicts.append(Conflict(k: write.k, seq: current?.seq ?? 0, v: current?.v))
            return
        }
        state.head += 1
        state.rows[write.k] = Entry(k: write.k, seq: state.head, v: write.v)
        result.applied.append(Applied(k: write.k, seq: state.head))
    }

    private func entry(_ value: Entry) -> [String: Any] {
        ["k": value.k, "seq": value.seq, "v": value.v]
    }

    private func answer(_ url: URL, status: Int = 200, body: [String: Any],
                        wireMinimum: Int? = nil) -> (Data, HTTPURLResponse) {
        var headers = ["x-den-generation": state.withLock(\.generation)]
        if let wireMinimum { headers["x-den-wire-min"] = String(wireMinimum) }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        return ((try? JSONSerialization.data(withJSONObject: body)) ?? Data(), response)
    }
}
