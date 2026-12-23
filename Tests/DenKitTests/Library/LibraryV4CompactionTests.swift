import Foundation
import Synchronization
import Testing
@testable import DenKit

/// Removing unreadable rows by compaction (den-spec wire/library-v4.md §4 *Unreadable rows*): only rows that fail to
/// open, within the guard, and each `k` at most once.
@Suite("Library v4 compaction")
struct LibraryV4CompactionTests: LibraryV4Testing {
    /// A row sealed under `name` whose ciphertext was then damaged: it fails to open.
    private func damaged(_ name: String) throws -> (k: String, v: String) {
        let sealed = try LibraryWire.seal(.document(try title(9000)), keys: keys)
        var characters = Array(sealed.v)
        let index = characters.count - 6
        characters[index] = characters[index] == "A" ? "B" : "A"
        return (try LibraryWire.seal(Data("{}".utf8), name: name, keys: keys).k, String(characters))
    }

    /// A settings row that opens fine but holds a setting this build's decoder doesn't take.
    private func undecodable(_ name: String, setting: String) throws -> (k: String, v: String) {
        let json = #"{"kind":"set","schema":2,"name":"\#(name)","values":{"x":{"value":\#(setting),"#
            + #""at":[1789000000000,0,"bbbbbbbbbbbbbbbb"]}}}"#
        return try LibraryWire.seal(Data(json.utf8), name: "set:\(name)", keys: keys)
    }

    /// A v4 library with two titles, and `rows` rows that fail to open, sealed under other titles' names.
    private func corrupted(_ edge: FakeLibraryEdge, rows count: Int) async throws -> (LibraryLog, [String]) {
        let tv = try log(edge)
        await tv.sync()
        for id in [550, 551] { inject(try LibraryWire.seal(.document(try title(id)), keys: keys), into: edge) }
        var bad: [String] = []
        for id in 0..<count {
            let row = try damaged("title:movie:\(9000 + id)")
            inject(row, into: edge)
            bad.append(row.k)
        }
        await tv.sync()
        return (tv, bad)
    }

    @Test("a row that fails to open is removed by a compaction at the same minimum")
    func unopenableRowIsRemoved() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let (tv, bad) = try await corrupted(edge, rows: 1)
        #expect(await !tv.blocked.isEmpty)
        let readable = edge.state.withLock { $0.rows.count } - 1

        #expect(await tv.compactUnreadable(now: at(100)))
        #expect(edge.state.withLock { $0.rows[bad[0]] } == nil)
        #expect(edge.state.withLock { $0.rows.count } == readable, "every other row staged as stored")
        #expect(edge.state.withLock(\.wireMinimum) == 4)
        #expect(await tv.blocked.isEmpty)
        #expect(await !tv.format.deliveryPaused)
    }

    @Test("a settings row that opens but this build can't decode is never removed: an unknown tag, a fractional int",
          arguments: [#"{"floats":[1.5]}"#, #"{"int":1.5}"#])
    func undecodableRowIsKept(setting: String) async throws {
        let edge = FakeLibraryEdge(missing: true)
        let tv = try log(edge)
        await tv.sync()
        inject(try LibraryWire.seal(.document(try title(550)), keys: keys), into: edge)
        let trackers = try undecodable("trackers", setting: setting)
        inject(trackers, into: edge)
        await tv.sync()
        #expect(await tv.blocked[trackers.k] != nil, "unreadable here, so delivery is paused")
        let generation = edge.state.withLock(\.generation)

        #expect(await !tv.compactUnreadable(now: at(100)))
        #expect(edge.state.withLock { $0.rows[trackers.k]?.v } == trackers.v, "another build reads it")
        #expect(edge.state.withLock(\.generation) == generation, "nothing committed")
        #expect(await tv.format.deliveryPaused, "and the TV says delivery is paused")
    }

    @Test("too many rows that fail to open are left alone, and the TV says delivery is paused")
    func guardRefuses() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let (tv, bad) = try await corrupted(edge, rows: 11)
        let generation = edge.state.withLock(\.generation)

        #expect(await !tv.compactUnreadable(now: at(100)))
        #expect(edge.state.withLock(\.generation) == generation, "nothing committed")
        #expect(bad.allSatisfy { k in edge.state.withLock { $0.rows[k] } != nil })
        #expect(await tv.format.deliveryPaused)
        #expect(await !tv.compactUnreadable(now: at(200)), "tried again at most hourly")
    }

    @Test("a bodyless 426 first seen while aborting a rewrite promotes the exact owner immediately")
    func abortRewriteUpgradeRequiredPromotesOwner() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let (tv, _) = try await corrupted(edge, rows: 11)
        let observed = Mutex<Int??>(nil)
        await tv.observeUpdateRequired { minimum in observed.withLock { $0 = .some(minimum) } }
        edge.state.withLock { $0.abortRefusal = (status: 426, bodyless: true) }

        #expect(await !tv.compactUnreadable(now: at(100)))

        #expect(observed.withLock { $0 != nil },
                "abort cleanup must await promotion even when the 426 has no JSON body or minimum")
        #expect(await tv.updateRequestBlocked)
        let requests = edge.state.withLock { $0.wireVersions.count }
        _ = await tv.sync()
        #expect(edge.state.withLock { $0.wireVersions.count } == requests,
                "the promoted owner must issue no subsequent library request")
    }

    @Test("a row that opens by the rewrite's base is not removed")
    func openableAtBaseIsKept() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let (tv, bad) = try await corrupted(edge, rows: 1)
        // Another device rewrites that row before this TV reads it again.
        let fixed = try LibraryWire.seal(.document(try title(9000)), keys: keys)
        #expect(fixed.k == bad[0])
        inject(fixed, into: edge)
        let generation = edge.state.withLock(\.generation)

        #expect(await !tv.compactUnreadable(now: at(100)))
        #expect(edge.state.withLock(\.generation) == generation, "nothing committed")
        #expect(edge.state.withLock { $0.rows[fixed.k]?.v } == fixed.v)
    }

    @Test("a k is compacted at most once: written back, it stays, and delivery stays paused")
    func compactedOnce() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let (tv, bad) = try await corrupted(edge, rows: 1)
        let row = try #require(edge.state.withLock { $0.rows[bad[0]] })
        #expect(await tv.compactUnreadable(now: at(100)))

        // Another build that read it writes it back, still failing to open here.
        inject((k: row.k, v: row.v), into: edge)
        await tv.sync()
        #expect(await !tv.compactUnreadable(now: at(100 + 7200)))
        #expect(edge.state.withLock { $0.rows[bad[0]]?.v } == row.v)
        #expect(await tv.format.deliveryPaused)
    }

    @Test("a row of a newer framing is never removed")
    func newerFramingIsKept() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let tv = try log(edge)
        await tv.sync()
        let newer = try LibraryWire.seal(Data([0x01, 0x02]), name: "title:movie:9000", keys: keys)
        inject(newer, into: edge)
        await tv.sync()
        #expect(await !tv.blocked.isEmpty)

        #expect(await !tv.compactUnreadable(now: at(100)))
        #expect(edge.state.withLock { $0.rows[newer.k]?.v } == newer.v)
    }
}
