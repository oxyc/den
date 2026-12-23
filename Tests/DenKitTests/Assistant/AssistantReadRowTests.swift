import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// The read records in the library log (den-spec wire/assistant-v1.md §15): listed, revoked, input to the projection,
/// and revoked when the library moves to a new key (§10).
@Suite("Assistant reads: the library's rows")
struct AssistantReadRowTests: LibraryV4Testing {
    private struct Vector: Decodable {
        struct Request: Decodable {
            let documents: [JSONValue]
            let read: SettingsRow
            let grants: SettingsRow
        }
        let request: Request
    }

    private let live = "d7047d7faa4c6f77e1919c132bb6bd9f"
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    /// A v4 library holding the vector's grants and read rows.
    private func library(with rows: [SettingsRow]) async throws -> (LibraryLog, FakeLibraryEdge) {
        let edge = FakeLibraryEdge(missing: true)
        let tv = try log(edge, store: InMemoryLibraryStore([
            LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1)),
        ]))
        await tv.sync()
        for row in rows { inject(try LibraryWire.seal(.settings(row), keys: keys), into: edge) }
        await tv.sync()
        return (tv, edge)
    }

    private func vector() throws -> Vector.Request {
        try Fixtures.decode(Vector.self, from: "assistant-projection.json").request
    }

    @Test("Settings lists the read records beside the grants, each with its state")
    func test_connections() async throws {
        let v = try vector()
        let (tv, _) = try await library(with: [v.grants, v.read])
        let connections = await tv.assistantConnections(now: now)
        #expect(connections.reads.first { $0.grant == live }?.state == .active)
        #expect(connections.reads.count == v.read.values.count)
        #expect(connections.grants.first { $0.grant == live }?.state == .active)
    }

    private struct TVVector: Decodable {
        struct Case: Decodable {
            let grants: SettingsRow
            let play: SettingsRow
        }
        let cases: [String: Case]
    }

    @Test("play records are listed with their state; revoking a connection ends its play, and the TV's queue with it")
    func test_playRecords() async throws {
        let vector = try #require(Fixtures.decode(TVVector.self, from: "assistant-tv.json").cases["a film played on the TV"])
        let (tv, _) = try await library(with: [vector.grants, vector.play])
        let live = try #require(vector.play.values.keys.first { id in
            vector.grants.values[id] != nil
        })
        let connections = await tv.assistantConnections(now: now)
        #expect(connections.plays.first { $0.grant == live }?.state == .active)
        #expect(await tv.assistantActivity(now: now).plays)

        #expect(await tv.revokeAssistantGrant(live, now: now))
        let after = await tv.assistantConnections(now: now)
        #expect(after.plays.first { $0.grant == live }?.state == .revoked)
        #expect(after.grants.first { $0.grant == live }?.state == .revoked)
    }

    @Test("a library with no connection is idle; live ones switch the drain and the publishing on, and revoking them off")
    func test_activity() async throws {
        let (empty, _) = try await library(with: [])
        let none = await empty.assistantActivity(now: now)
        #expect(none.writes == false && none.reads == false && none.readRecords == false)

        let v = try vector()
        let (tv, _) = try await library(with: [v.grants, v.read])
        let live = await tv.assistantActivity(now: now)
        #expect(live.writes && live.reads && live.readRecords)
        #expect(await tv.assistantActivity(now: now).revision == live.revision, "nothing changed, nothing moved")

        // Everything revoked: nothing live, but the read records remain until their projections are dropped.
        for id in Set(v.grants.values.keys).union(v.read.values.keys) {
            #expect(await tv.revokeAssistantGrant(id, now: now))
        }
        let revoked = await tv.assistantActivity(now: now)
        #expect(revoked.writes == false && revoked.reads == false && revoked.readRecords)
        #expect(revoked.revision > live.revision, "a revocation is a change the projection is built from")
    }

    /// The device log, 2026-11-19: an idle TV with a read connection asked den-core `assistant_grants` 4-7 times a
    /// minute, once for every drain and publish pass, about rows none of them had changed.
    @Test("the activity asks den-core again only when the rows change or a live record expires")
    func test_activityAsksOnChangeOnly() async throws {
        let v = try vector()
        let (tv, _) = try await library(with: [v.grants, v.read])
        let expiries = await tv.assistantConnections(now: now).reads.filter { $0.state == .active }.compactMap(\.expiresAt)
        let latest = try #require(expiries.max())
        let idle = SyncCoreTally()
        let activity = await SyncCoreTally.$current.withValue(idle) {
            let first = await tv.assistantActivity(now: now)
            for minute in 1...10 { _ = await tv.assistantActivity(now: now.addingTimeInterval(Double(minute) * 60)) }
            return first
        }
        #expect(activity.reads)
        #expect(idle.byOp["assistant_grants", default: 0] == 1, "ten idle passes ask nothing: \(idle.byOp)")

        // Every live read record's expiry passes: asked again, and the answer moves with it.
        let expired = Date(timeIntervalSince1970: Double(latest) / 1000 + 1)
        #expect(await tv.assistantActivity(now: expired).reads == false)

        // A revocation changes the rows: asked again at once.
        #expect(await tv.revokeAssistantGrant(live, now: now))
        let revoked = SyncCoreTally()
        let after = await SyncCoreTally.$current.withValue(revoked) { await tv.assistantActivity(now: now) }
        #expect(revoked.byOp["assistant_grants", default: 0] == 1, "\(revoked.byOp)")
        #expect(after.revision > activity.revision)
    }

    @Test("revoking a connection revokes its read record too, and a read-only one directly")
    func test_revokeCoversReads() async throws {
        let v = try vector()
        let (tv, _) = try await library(with: [v.grants, v.read])
        #expect(await tv.revokeAssistantGrant(live, now: now))
        let after = await tv.assistantConnections(now: now)
        #expect(after.grants.first { $0.grant == live }?.state == .revoked)
        #expect(after.reads.first { $0.grant == live }?.state == .revoked)
        #expect(await tv.assistantRows(now: now).localRevoked.contains(live))

        // A read-only connection has a read record and no grants row setting.
        var grants = v.grants
        grants.values[live] = nil
        let (readOnly, _) = try await library(with: [grants, v.read])
        #expect(await readOnly.assistantConnections(now: now).grants.contains { $0.grant == live } == false)
        #expect(await readOnly.revokeAssistantGrant(live, now: now))
        #expect(await readOnly.assistantConnections(now: now).reads.first { $0.grant == live }?.state == .revoked)
    }

    @Test("the projection is built from the documents the log holds, read to its head")
    func test_projectionInput() async throws {
        let v = try vector()
        let (tv, _) = try await library(with: [v.grants, v.read])
        let input = try #require(await tv.projectionInput(now: now))
        #expect(input.read?.values.keys.contains(live) == true)
        #expect(input.grants != nil)
        #expect(input.documents.isEmpty == false, "the title documents the TV wrote")
        #expect(input.head == (await tv.head))
    }

    @Test("a key reset leaves the drop-box keys behind and carries every grant and read record revoked")
    func test_keyResetRevokes() async throws {
        let v = try vector()
        let stamp = WireStamp(t: 1_790_000_000_000, c: 0, d: device)
        let dropbox = SettingsRow(schema: 2, name: "assistant",
                                  values: ["dropbox.9c264deea898d78a0a218143b016a672": WireStamped(.string("secret"), at: stamp)])
        let (tv, _) = try await library(with: [dropbox, v.grants, v.read])
        guard case .success(let move) = await tv.moving(device: device) else {
            Issue.record("the move was refused")
            return
        }
        let settings = move.rows.compactMap(\.settings)
        #expect(settings.contains { $0.name == "assistant" } == false, "no drop-box key is carried")
        let grants = try #require(settings.first { $0.name == "assistant-grants" })
        let read = try #require(settings.first { $0.name == "assistant-read" })
        for (id, stamped) in grants.values + read.values {
            let value = try #require(stamped.value)
            #expect(try SyncCore.assistantRevoke(grant: id, value: value, now: now.addingTimeInterval(86_400 * 365 * 5)) == value,
                    "\(id) is already revoked: revoking again keeps the earlier time")
        }
        // The new library lists them revoked, and its device refuses them.
        let newKeys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 3, count: 32)))
        let client = LibraryLogClient(http: FakeLibraryEdge(missing: true), baseURL: URL(string: "https://edge.example")!,
                                      keys: newKeys, member: keys)
        let destination = try LibraryLog(store: InMemoryLibraryStore(), client: client, keys: newKeys, device: device,
                                         statePath: ":memory:")
        #expect(await destination.takeMoved(move))
        let carried = await destination.assistantConnections(now: now)
        #expect(carried.grants.isEmpty == false && carried.grants.allSatisfy { $0.state == .revoked })
        #expect(carried.reads.isEmpty == false && carried.reads.allSatisfy { $0.state == .revoked })
        #expect(await destination.assistantRows(now: now).localRevoked.contains(live))
    }
}

private func + (lhs: [String: WireStamped<ConfigValue?>], rhs: [String: WireStamped<ConfigValue?>])
    -> [(key: String, value: WireStamped<ConfigValue?>)] {
    lhs.map { (key: $0.key, value: $0.value) } + rhs.map { (key: $0.key, value: $0.value) }
}
