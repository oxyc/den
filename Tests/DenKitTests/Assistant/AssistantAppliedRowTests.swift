import Foundation
import Synchronization
import Testing
@testable import DenKit

/// The applied record and the device's own records in the library log (den-spec wire/assistant-v1.md §5, §6).
@Suite("Assistant queue: the applied record")
struct AssistantAppliedRowTests: LibraryV4Testing {
    /// Passes every request to the fake den-edge and keeps each `/batch` body's row keys.
    final class Recording: HTTPClient, @unchecked Sendable {
        let edge: FakeLibraryEdge
        let batches = Mutex<[[String]]>([])

        init(_ edge: FakeLibraryEdge) { self.edge = edge }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            if request.url?.path.hasSuffix("/batch") == true,
               let writes = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: [[String: Any]]])?["writes"] {
                batches.withLock { $0.append(writes.compactMap { $0["k"] as? String }) }
            }
            return try await edge.data(for: request)
        }
    }

    private let request = "f2c2659d0191930647c09eff451941d3"
    private let value = ConfigValue.string(#"{"applied":1790000000000,"at":1789999940000,"grant":"d7047d7faa4c6f77e1919c132bb6bd9f"}"#)

    private func log(_ http: any HTTPClient, store: any LibraryStore, statePath: String = ":memory:") throws -> LibraryLog {
        let client = LibraryLogClient(http: http, baseURL: URL(string: "https://edge.example")!, keys: keys)
        return try LibraryLog(store: store, client: client, keys: keys, device: device, statePath: statePath)
    }

    @Test("the applied entry goes out in the same batch as the request's effect")
    func test_sameBatch() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let recording = Recording(edge)
        let store = InMemoryLibraryStore()
        let tv = try log(recording, store: store)
        await tv.sync()
        recording.batches.withLock { $0 = [] }

        // The effect: a title added as of the request's time; the record: made before any push.
        try await store.upsert(LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1)))
        #expect(await tv.recordApplied(setting: request, value: value, now: at(2)))
        await tv.sync()

        let titleKey = await tv.rowKey("title:movie:693134")
        let appliedKey = await tv.rowKey("set:assistant-applied")
        let batches = recording.batches.withLock { $0 }
        #expect(batches.count == 1, "one batch: \(batches)")
        #expect(Set(batches.first ?? []) == [titleKey, appliedKey])
        let row = try #require(await tv.assistantRows(now: at(3)).applied)
        #expect(row.values[request]?.value == value)

        // Written once: the next sync sends nothing.
        recording.batches.withLock { $0 = [] }
        await tv.sync()
        #expect(recording.batches.withLock { $0.isEmpty })
    }

    @Test("an applied request is remembered across a relaunch, and across the store changing under the device")
    func test_appliedRecordIsDurable() async throws {
        let path = NSTemporaryDirectory() + "assistant-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let edge = FakeLibraryEdge(missing: true)
        let first = try log(edge, store: InMemoryLibraryStore(), statePath: path)
        await first.sync()
        #expect(await first.recordApplied(setting: request, value: value, now: at(2)))

        let relaunched = try log(edge, store: InMemoryLibraryStore(), statePath: path)
        #expect(await relaunched.assistantRows(now: at(3)).localApplied[request] == value)

        // A restored den-edge (another generation) is read from the start; the record outlives it.
        edge.state.withLock { $0.generation = "gen2"; $0.rows = [:]; $0.head = 0 }
        await relaunched.sync()
        #expect(await relaunched.assistantRows(now: at(4)).localApplied[request] == value)
    }

    private struct Vectors: Decodable {
        struct Case: Decodable { let grants: SettingsRow }
        let cases: [String: Case]
    }

    @Test("a revocation read from the grants row is kept, and Settings lists the grant as revoked")
    func test_revocationIsRemembered() async throws {
        let grant = "d7047d7faa4c6f77e1919c132bb6bd9f"
        let served = try #require(Fixtures.decode(Vectors.self, from: "assistant-open.json")
            .cases["a film added to the watchlist"]?.grants)
        let active = try #require(served.values[grant]?.value)
        let revoked = try SyncCore.assistantRevoke(grant: grant, value: active, now: at(1))
        var row = served
        row.values[grant] = WireStamped(revoked, at: WireStamp(t: 1_790_000_100_000, c: 0, d: device))

        let edge = FakeLibraryEdge(missing: true)
        let tv = try log(edge, store: InMemoryLibraryStore())
        await tv.sync()
        inject(try LibraryWire.seal(.settings(row), keys: keys), into: edge)
        await tv.sync()

        let now = Date(timeIntervalSince1970: 1_790_000_000)
        #expect(await tv.assistantRows(now: now).localRevoked.contains(grant))
        let listed = await tv.assistantGrants(now: now)
        #expect(listed.first { $0.grant == grant }?.state == .revoked)
        #expect(listed.first { $0.grant == grant }?.client == "Claude")
    }

    @Test("revoking from Settings refuses the grant at once and writes the revocation to the library")
    func test_revokeFromSettings() async throws {
        let grant = "d7047d7faa4c6f77e1919c132bb6bd9f"
        let served = try #require(Fixtures.decode(Vectors.self, from: "assistant-open.json")
            .cases["a film added to the watchlist"]?.grants)
        let edge = FakeLibraryEdge(missing: true)
        let tv = try log(edge, store: InMemoryLibraryStore())
        await tv.sync()
        inject(try LibraryWire.seal(.settings(served), keys: keys), into: edge)
        await tv.sync()

        let now = Date(timeIntervalSince1970: 1_790_000_000)
        #expect(await tv.assistantGrants(now: now).first { $0.grant == grant }?.state == .active)
        #expect(await tv.revokeAssistantGrant(grant, now: now))
        #expect(await tv.assistantRows(now: now).localRevoked.contains(grant))
        #expect(await tv.assistantGrants(now: now).first { $0.grant == grant }?.state == .revoked)
        let written = try #require(await tv.assistantRows(now: now).grants?.values[grant]?.value)
        #expect(try SyncCore.assistantRevoke(grant: grant, value: written, now: now.addingTimeInterval(60)) == written,
                "the row carries the revokedAt: revoking again keeps the earlier time")
    }

    @Test("pruning drops the entries from the device's record and from the row, with no tombstone")
    func test_removeApplied() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let tv = try log(edge, store: InMemoryLibraryStore())
        await tv.sync()
        #expect(await tv.recordApplied(setting: request, value: value, now: at(2)))
        await tv.sync()
        #expect(await tv.assistantRows(now: at(3)).applied?.values[request] != nil)

        #expect(await tv.removeApplied([request], now: at(4)))
        let rows = await tv.assistantRows(now: at(5))
        #expect(rows.localApplied[request] == nil)
        #expect(rows.applied?.values[request] == nil)
        // Nothing left to send for it.
        #expect(await tv.unsentAssistantApplied() == nil)
        // Pruning an entry the row never held writes nothing and succeeds.
        #expect(await tv.removeApplied(["feedfeedfeedfeedfeedfeedfeedfeed"], now: at(6)))
    }

    @Test("a conflicting write to the applied row reads the log and tries again on the row another device wrote")
    func test_writeRowRetriesOnConflict() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let tv = try log(edge, store: InMemoryLibraryStore())
        await tv.sync()
        let stamp = WireStamp(t: 1, c: 0, d: "bbbbbbbbbbbbbbbb")
        var theirs = SettingsRow(schema: 2, name: "assistant-applied", values: [request: WireStamped(value, at: stamp)])
        inject(try LibraryWire.seal(.settings(theirs), keys: keys), into: edge)
        await tv.sync()
        // Another device writes the row again before this one prunes, so its first write is based on a stale seq.
        theirs.values["aaaa"] = WireStamped(value, at: stamp)
        inject(try LibraryWire.seal(.settings(theirs), keys: keys), into: edge)
        #expect(await tv.removeApplied([request], now: at(2)))
        await tv.sync()
        let rows = await tv.assistantRows(now: at(3))
        #expect(rows.applied?.values[request] == nil)
        #expect(rows.applied?.values["aaaa"] != nil, "the other device's entry is kept")
    }
}
