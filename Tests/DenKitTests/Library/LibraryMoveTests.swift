import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// Moving a library to another key (den-spec wire/library-v4.md §12): a key reset, or a join.
@Suite("Library v4 moves")
struct LibraryMoveTests: LibraryV4Testing {
    private let newKeys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 3, count: 32)))
    private let other = "bbbbbbbbbbbbbbbb"

    /// The log a move writes into, on its own den-edge, its first write naming the library it moves from.
    private func destination(_ edge: FakeLibraryEdge) throws -> LibraryLog {
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: newKeys,
                                      member: keys)
        return try LibraryLog(store: InMemoryLibraryStore(), client: client, keys: newKeys, device: device,
                              statePath: ":memory:")
    }

    /// A v4 library with a watched film that this TV has delivered to SIMKL.
    private func delivered(_ edge: FakeLibraryEdge, _ tracker: V4Tracker) async throws -> LibraryLog {
        let tv = try await currentLibrary(edge, store: InMemoryLibraryStore([
            LibraryRecord(id: dune, status: .watched, progress: 1, addedAt: at(0), watchedAt: at(2), at: at(2)),
        ]))
        #expect(await deliverAfterNewStore(tv, tracker, at: 30))
        return tv
    }

    private func move(_ tv: LibraryLog) async throws -> LibraryMove {
        guard case .success(let move) = await tv.moving(device: device) else {
            Issue.record("the move was refused")
            throw CancellationError()
        }
        return move
    }

    private func documents(_ log: LibraryLog) async -> [String: LibraryDocument] {
        Dictionary(await log.known.values.compactMap(\.row.document).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private func sent(_ tracker: V4Tracker) -> [Int] {
        tracker.sent.withLock { [$0.watched, $0.unwatched, $0.listed, $0.rated] }
    }

    @Test("a reset carries every document and receipt: the new library delivers nothing SIMKL already has")
    func receiptsAndPlaysSurvive() async throws {
        let old = FakeLibraryEdge()
        let tracker = V4Tracker()
        let tv = try await delivered(old, tracker)
        let before = sent(tracker)
        #expect(before[0] == 1)
        let held = await documents(tv)
        #expect(held.keys.contains { $0.hasPrefix("dlv:simkl:42:") })

        let fresh = FakeLibraryEdge(missing: true)
        let next = try destination(fresh)
        #expect(await next.readyToReceive())
        let carried = try await move(tv)
        #expect(await next.takeMoved(carried))
        #expect(await tv.endMoved(carried, successor: next.libraryID) == .deleted)

        #expect(fresh.state.withLock(\.firstBatchMinimum) == "4")
        #expect(fresh.state.withLock(\.firstBatchMember) == "\(keys.id):\(keys.member)",
                "the new library's first write names the old one, for NEW_LIBRARIES=members")
        #expect(old.state.withLock(\.retired) == .some(LibraryLog.successorTag(next.libraryID)))
        await next.sync()
        #expect(await documents(next) == held, "every document, plays and receipts included, under its new name")
        #expect(await next.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(900)))
        #expect(sent(tracker) == before, "nothing settled is sent again")
    }

    @Test("a reset while another device holds the lease: it moves as it is, and is taken past every settle epoch")
    func foreignLeaseMoves() async throws {
        let old = FakeLibraryEdge()
        let tracker = V4Tracker()
        let tv = try await delivered(old, tracker)
        let deliverKey = await tv.rowKey("set:deliver:simkl:42")
        var delivery = try #require(await tv.known[deliverKey]?.row.settings)
        delivery.values["lease"] = WireStamped(.stringArray([other, "7"]),
                                               at: WireStamp(t: TitleRow.milliseconds(at(700)), c: 0, d: other))
        #expect(try await tv.writeV3Exact(.settings(delivery), basedOn: tv.known[deliverKey]?.seq ?? 0))
        // And it settled a receipt at epoch 9, above its lease's 7.
        let receipt = try LibraryDocument(body: [
            "format": .number(4), "kind": .string("delivery"), "provider": .string("simkl"), "account": .string("42"),
            "title": .object(["type": .string("movie"), "id": .number(550)]),
            "entries": .object(["list": .array([
                .string("in"), .array([.number(1_789_000_000_000), .number(0), .string(other)]),
                .array([.number(9), .number(1), .string(other)]),
            ])]),
        ])
        inject(try LibraryWire.seal(.document(receipt), keys: keys), into: old)
        let before = sent(tracker)

        let fresh = FakeLibraryEdge(missing: true)
        let next = try destination(fresh)
        #expect(await next.readyToReceive())
        let carried = try await move(tv)
        #expect(await next.takeMoved(carried))
        #expect(await tv.endMoved(carried, successor: next.libraryID) == .deleted)
        await next.sync()
        let movedKey = await next.rowKey("set:deliver:simkl:42")
        #expect(await next.known[movedKey]?.row.settings?.values["lease"]?.value?.stringArrayValue == [other, "7"])

        // The cut-off holder's lease is waited out — ten unchanged minutes — then taken.
        #expect(await !next.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(1000)))
        #expect(await !next.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(1599)),
                "not a second short of ten minutes")
        #expect(sent(tracker) == before)
        // With nothing to deliver, the lapsed lease is left as it is: no take without work.
        #expect(await next.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(1600)))
        #expect(await next.known[movedKey]?.row.settings?.values["lease"]?.value?.stringArrayValue == [other, "7"])
        // Another device adds a film to the watchlist: now there is a command, and the lease is taken for it.
        inject(try LibraryWire.seal(.document(try title(603)), keys: newKeys), into: fresh)
        await next.sync()
        _ = await next.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(1601))
        let lease = await next.known[movedKey]?.row.settings?.values["lease"]?.value?.stringArrayValue
        #expect(lease == [device, "10"], "above the carried settle's epoch 9, not only the lease's 7")
        #expect(sent(tracker)[0] == before[0], "nothing settled is sent again")

        // The device on the old key is refused: the library moved, and it pairs again.
        let cutOff = try log(old, device: other)
        await cutOff.sync()
        #expect(await cutOff.format.moved)
    }

    @Test("a row only a newer build can rename refuses the move, and the old library stays as it was")
    func newerRowsRefuse() async throws {
        for plaintext in [Data(#"{"kind":"playlist","name":"x"}"#.utf8), Data([0x01, 0x02, 0x03])] {
            let old = FakeLibraryEdge(missing: true)
            let tv = try log(old, store: InMemoryLibraryStore([
                LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1)),
            ]))
            await tv.sync()
            inject(try LibraryWire.seal(plaintext, name: "playlist:x", keys: keys), into: old)
            let rows = old.state.withLock { $0.rows.mapValues(\.v) }

            guard case .failure(let refusal) = await tv.moving(device: device) else {
                Issue.record("the move started")
                continue
            }
            #expect(refusal == .updateRequired)
            #expect(old.state.withLock { $0.rows.mapValues(\.v) } == rows)
            #expect(old.state.withLock(\.retired) == nil)
        }
    }

    @Test("a newer-format document is sealed again with its plaintext unchanged")
    func newerDocumentKeepsItsPlaintext() async throws {
        let old = FakeLibraryEdge(missing: true)
        let tv = try log(old, store: InMemoryLibraryStore([
            LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1)),
        ]))
        await tv.sync()
        let plaintext = Data(#"{"format":5,"kind":"title","shelf":"future","title":{"id":680,"type":"movie"}}"#.utf8)
        inject(try LibraryWire.seal(plaintext, name: "title:movie:680", keys: keys), into: old)

        let fresh = FakeLibraryEdge(missing: true)
        let next = try destination(fresh)
        let carried = try await move(tv)
        #expect(await next.takeMoved(carried))
        let k = LibraryWire.hex(LibraryWire.rowMac("title:movie:680", keys: newKeys))
        let stored = try #require(fresh.state.withLock { $0.rows[k] })
        #expect(try LibraryWire.open(k: k, v: stored.v, keys: newKeys) == plaintext)
    }

    @Test("the recovery code stays behind, and the device list keeps only the device moving it")
    func settingsTheMoveLeaves() async throws {
        let old = FakeLibraryEdge(missing: true)
        let tv = try log(old, store: InMemoryLibraryStore([
            LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1)),
        ]))
        await tv.sync()
        let stamp = WireStamp(t: TitleRow.milliseconds(at(5)), c: 0, d: device)
        for row in [
            SettingsRow(schema: 2, name: "recovery", values: ["00ff": WireStamped(.string("{}"), at: stamp)]),
            SettingsRow(schema: 2, name: "devices", values: [
                "\(device).name": WireStamped(.string("Living room"), at: stamp),
                "\(other).name": WireStamped(.string("Phone"), at: stamp),
            ]),
        ] {
            inject(try LibraryWire.seal(.settings(row), keys: keys), into: old)
        }

        let carried = try await move(tv)
        let names = carried.rows.map(\.name)
        #expect(!names.contains("set:recovery"))
        let devices = try #require(carried.rows.compactMap(\.settings).first { $0.name == "devices" })
        #expect(Array(devices.values.keys) == ["\(device).name"])
    }

    @Test("a write after the move read the library copies it again; den-edge refuses a DELETE past the copy")
    func writesDuringTheMove() async throws {
        let old = FakeLibraryEdge(missing: true)
        let tv = try log(old, store: InMemoryLibraryStore([
            LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1)),
        ]))
        await tv.sync()
        let fresh = FakeLibraryEdge(missing: true)
        let next = try destination(fresh)
        let late = try LibraryWire.seal(.document(title(777)), keys: keys)

        // Written after the read, before the end: seen by the check before the DELETE.
        var carried = try await move(tv)
        #expect(await next.takeMoved(carried))
        inject(late, into: old)
        #expect(await tv.endMoved(carried, successor: next.libraryID) == .changed)

        // Written between that check and the DELETE: den-edge refuses it (`x-den-base`).
        carried = try await move(tv)
        #expect(await next.takeMoved(carried))
        old.state.withLock { $0.beforeDelete = { state in
            state.head += 1
            state.rows["ff"] = LibraryLogClient.Entry(k: "ff", seq: state.head, v: "x")
        } }
        #expect(await tv.endMoved(carried, successor: next.libraryID) == .changed)
        #expect(old.state.withLock(\.retired) == nil)

        old.state.withLock { $0.rows["ff"] = nil }
        carried = try await move(tv)
        #expect(await next.takeMoved(carried))
        #expect(await tv.endMoved(carried, successor: next.libraryID) == .deleted)
        await next.sync()
        #expect(await documents(next)["title:movie:777"] != nil)
    }

    @Test("a lost DELETE answer: the move is its own when den-edge names it; unknown while den-edge can't say")
    func lostAnswer() async throws {
        for unreachableAfter in [false, true] {
            let old = FakeLibraryEdge(missing: true)
            let tv = try log(old, store: InMemoryLibraryStore([
                LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1)),
            ]))
            await tv.sync()
            let next = try destination(FakeLibraryEdge(missing: true))
            let carried = try await move(tv)
            #expect(await next.takeMoved(carried))
            old.state.withLock {
                $0.loseDeleteAnswer = true
                if unreachableAfter { $0.beforeDelete = { $0.unreachable = true } }
            }
            #expect(await tv.endMoved(carried, successor: next.libraryID) == (unreachableAfter ? .unknown : .deleted))
        }
    }

    @Test("another device's reset ended the library first: this move lost; a 410 naming no one is never this move's")
    func concurrentReset() async throws {
        for (named, end) in [("f".repeated(64), LibraryMoveEnd.lost), (nil, .lostUnnamed)] {
            let copy = try await copied()
            copy.old.state.withLock { $0.retired = .some(named) }
            #expect(await copy.source.endMoved(copy.move, successor: copy.next.libraryID) == end)
        }
    }

    @Test("a DELETE that retired the library and then answered 500, or 410 to a replay, is this move's end")
    func deleteAnsweredAfterRetiring() async throws {
        for status in [500, 410] {
            let copy = try await copied()
            copy.old.state.withLock { $0.failDelete = (status, true) }
            #expect(await copy.source.endMoved(copy.move, successor: copy.next.libraryID) == .deleted, "\(status)")
            #expect(copy.old.state.withLock(\.retired) == .some(LibraryLog.successorTag(copy.next.libraryID)))
        }
    }

    @Test("a DELETE that failed with the library still there fences it, so a late copy of the DELETE is refused")
    func deleteFailedBeforeRetiring() async throws {
        let copy = try await copied()
        let head = copy.old.state.withLock(\.head)
        copy.old.state.withLock { $0.failDelete = (500, false) }
        #expect(await copy.source.endMoved(copy.move, successor: copy.next.libraryID) == .failed)
        #expect(copy.old.state.withLock(\.head) > head, "the head moved past the copy's base")
        #expect(copy.old.state.withLock(\.retired) == nil)
        // The same DELETE arriving late is refused.
        await #expect(throws: LibraryLogClient.LogError.headChanged) {
            try await LibraryLogClient(http: copy.old, baseURL: URL(string: "https://edge.example")!, keys: keys)
                .end(base: copy.move.head, successor: LibraryLog.successorTag(copy.next.libraryID),
                     generation: copy.move.generation)
        }
    }

    /// A library on `old`, read by `source` and copied into `next`: what the end of a move starts from.
    private struct Copied {
        let old: FakeLibraryEdge
        let source: LibraryLog
        let next: LibraryLog
        let move: LibraryMove
    }

    private func copied() async throws -> Copied {
        let old = FakeLibraryEdge(missing: true)
        let tv = try log(old, store: InMemoryLibraryStore([
            LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1)),
        ]))
        await tv.sync()
        let next = try destination(FakeLibraryEdge(missing: true))
        let carried = try await move(tv)
        #expect(await next.takeMoved(carried))
        return Copied(old: old, source: tv, next: next, move: carried)
    }
}

private extension String {
    func repeated(_ count: Int) -> String { String(repeating: self, count: count) }
}
