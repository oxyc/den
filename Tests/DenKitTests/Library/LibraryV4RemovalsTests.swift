import Foundation
import Testing
@testable import DenKit

/// The removals latch and unverified receipts on v4 (den-spec wire/library-v4.md §9 *Account settings*, v3 §6).
@Suite("Library v4 removals latch")
struct LibraryV4RemovalsTests: LibraryV4Testing {
    private let films = (0..<21).map { MediaIdentifier(600 + $0, .movie) }

    /// The list receipt each film's delivery document holds.
    private func lists(_ tv: LibraryLog) async -> [String] {
        await tv.known.values.compactMap { $0.row.document }
            .filter { $0.name.hasPrefix("dlv:simkl:42:movie:6") }
            .compactMap { $0.body["entries"]?.object?["list"]?.array?.first?.string }
    }

    @Test("more than 20 removals are held, said so on set:deliver, and decided once a person approves them")
    func approvedRemovalsAreDecided() async throws {
        let edge = FakeLibraryEdge()
        let store = InMemoryLibraryStore(films.map { LibraryRecord(id: $0, status: .watchlist, addedAt: at(0), at: at(1)) })
        let tv = try await currentLibrary(edge, store: store)
        let tracker = V4Tracker()
        #expect(await deliverAfterNewStore(tv, tracker, at: 30))
        #expect(await lists(tv) == Array(repeating: "in", count: 21))

        for film in films {
            try await store.upsert(LibraryStateMachine.remove(try #require(await store.item(film)), at: at(700)))
        }
        await tv.sync()
        #expect(await tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(710)))
        #expect(await lists(tv) == Array(repeating: "in", count: 21), "held, pass after pass")
        let held = await tv.heldRemovals(provider: "simkl", account: "42", now: at(710))
        #expect(Set(held.titles) == Set(films))
        // The approval is the latest stamp among what was shown, not a fresh one.
        #expect(held.approval?.t == TitleRow.milliseconds(at(700)))
        let key = await tv.rowKey("set:deliver:simkl:42")
        let row = try #require(await tv.known[key]?.row.settings)
        #expect(try LibraryLog.deliveryRemovals(row).object?["held"] != nil)

        #expect(await tv.approveRemovals(provider: "simkl", account: "42", held, now: at(720)))
        #expect(await tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(730)))
        #expect(await lists(tv) == Array(repeating: "gone", count: 21))
        #expect(await tv.heldRemovals(provider: "simkl", account: "42", now: at(730)).titles.isEmpty)
    }

    @Test("a removal made after the list was shown is not approved with it")
    func approvalCoversOnlyWhatWasShown() async throws {
        let late = MediaIdentifier(800, .movie)
        let edge = FakeLibraryEdge()
        let store = InMemoryLibraryStore((films + [late]).map {
            LibraryRecord(id: $0, status: .watchlist, addedAt: at(0), at: at(1))
        })
        let tv = try await currentLibrary(edge, store: store)
        #expect(await deliverAfterNewStore(tv, V4Tracker(), at: 30))
        for film in films {
            try await store.upsert(LibraryStateMachine.remove(try #require(await store.item(film)), at: at(700)))
        }
        await tv.sync()
        let shown = await tv.heldRemovals(provider: "simkl", account: "42", now: at(710))
        // One more removal lands between showing the list and pressing Approve.
        try await store.upsert(LibraryStateMachine.remove(try #require(await store.item(late)), at: at(715)))
        await tv.sync()
        #expect(await tv.approveRemovals(provider: "simkl", account: "42", shown, now: at(720)))
        // The approval stops at the latest removal shown (700 s), so the one at 715 s still counts toward the latch.
        let key = await tv.rowKey("set:deliver:simkl:42")
        let latch = try LibraryLog.deliveryRemovals(try #require(await tv.known[key]?.row.settings))
        let approved = latch.object?["approved"]?.array?.first?.number
        #expect(approved == Double(TitleRow.milliseconds(at(700))))
    }

    @Test("the latch's closing removal undone: approving the other 24 still opens it, and they are decided")
    func approvalOpensALatchWhoseClosingRemovalWasUndone() async throws {
        let many = (0..<25).map { MediaIdentifier(900 + $0, .movie) }
        let edge = FakeLibraryEdge()
        let store = InMemoryLibraryStore(many.map { LibraryRecord(id: $0, status: .watchlist, addedAt: at(0), at: at(1)) })
        let tv = try await currentLibrary(edge, store: store)
        let tracker = V4Tracker()
        #expect(await deliverAfterNewStore(tv, tracker, at: 30))

        // 25 removals, a second apart, close the latch at the 25th's stamp.
        for (index, film) in many.enumerated() {
            try await store.upsert(LibraryStateMachine.remove(try #require(await store.item(film)),
                                                              at: at(700 + TimeInterval(index))))
        }
        await tv.sync()
        #expect(await tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(730)))
        // The 25th goes back on the watchlist: 24 stay held, and the approval reaches the stored `held`.
        let last = try #require(many.last)
        try await store.upsert(LibraryStateMachine.addToWatchlist(try #require(await store.item(last)), at: at(735)))
        await tv.sync()
        let shown = await tv.heldRemovals(provider: "simkl", account: "42", now: at(740))
        #expect(Set(shown.titles) == Set(many.dropLast()))
        #expect(shown.approval?.t == TitleRow.milliseconds(at(724)))

        #expect(await tv.approveRemovals(provider: "simkl", account: "42", shown, now: at(745)))
        #expect(await tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(750)))
        #expect(await tv.heldRemovals(provider: "simkl", account: "42", now: at(750)).titles.isEmpty)
        let gone = await tv.known.values.compactMap { $0.row.document }
            .filter { $0.name.hasPrefix("dlv:simkl:42:movie:9") }
            .compactMap { $0.body["entries"]?.object?["list"]?.array?.first?.string }
            .filter { $0 == "gone" }
        #expect(gone.count == 24)
    }

    @Test("list removals sent survive a relaunch, so the 120-second window still counts them")
    func removalsSentSurviveARelaunch() async throws {
        try await withLibraryLogFixture(prefix: "library-v4-removals") { fixture in
            let edge = FakeLibraryEdge()
            let tv = try fixture.log { try log(edge, statePath: $0) }
            await tv.sync()
            await tv.setRemovalsSent(["simkl:42": [at(700), at(701)]])
            let relaunched = try fixture.log { try log(edge, statePath: $0) }
            #expect(await relaunched.removalsSent["simkl:42"] == [at(700), at(701)])
        }
    }

    @Test("21 more removals after an approval are held alone: the 21 approved still go out")
    func approvalSurvivesALaterBatch() async throws {
        let later = (0..<21).map { MediaIdentifier(700 + $0, .movie) }
        let edge = FakeLibraryEdge()
        let store = InMemoryLibraryStore((films + later).map {
            LibraryRecord(id: $0, status: .watchlist, addedAt: at(0), at: at(1))
        })
        let tv = try await currentLibrary(edge, store: store)
        // SIMKL lists all 42, added long before any removal, so a decided removal is a request.
        let tracker = V4Tracker(watchlist: (films + later).map { WatchlistEntry(id: $0, addedAt: at(-1000)) })
        #expect(await deliverAfterNewStore(tv, tracker, at: 30))

        for film in films {
            try await store.upsert(LibraryStateMachine.remove(try #require(await store.item(film)), at: at(700)))
        }
        await tv.sync()
        let shown = await tv.heldRemovals(provider: "simkl", account: "42", now: at(710))
        #expect(await tv.approveRemovals(provider: "simkl", account: "42", shown, now: at(720)))
        for film in later {
            try await store.upsert(LibraryStateMachine.remove(try #require(await store.item(film)), at: at(730)))
        }
        await tv.sync()

        // A pass whose requests fail closes the latch on the later batch; the approval must stand beside it.
        tracker.listFails.withLock { $0 = true }
        #expect(await tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(740)))
        let key = await tv.rowKey("set:deliver:simkl:42")
        let latch = try LibraryLog.deliveryRemovals(try #require(await tv.known[key]?.row.settings))
        #expect(latch.object?["approved"] != nil && latch.object?["held"] != nil)

        tracker.listFails.withLock { $0 = false }
        #expect(await tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(750)))
        #expect(tracker.sent.withLock(\.listed) == 21, "the approved 21, and none of the later batch")
        #expect(Set(await tv.heldRemovals(provider: "simkl", account: "42", now: at(750)).titles) == Set(later))
    }

    @Test("an epoch two devices settled under is written to unverified, and its receipts are decided again")
    func unverifiedIsWritten() async throws {
        let edge = FakeLibraryEdge()
        let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1)),
                                          LibraryRecord(id: MediaIdentifier(550, .movie), status: .watchlist,
                                                        addedAt: at(0), at: at(1))])
        let tv = try await currentLibrary(edge, store: store)
        let tracker = V4Tracker()
        #expect(await deliverAfterNewStore(tv, tracker, at: 30))
        #expect(tracker.sent.withLock(\.listed) == 2)

        // A restore rolled the lease back, and another device settled one of them under this TV's epoch.
        let receipt = try #require(await tv.known.values.compactMap { $0.row.document }
            .first { $0.name == "dlv:simkl:42:movie:550" })
        var entries = receipt.body["entries"]?.object ?? [:]
        guard case .array(var list)? = entries["list"], case .array(var order)? = list.last else {
            Issue.record("no list receipt"); return
        }
        order[2] = .string("bbbbbbbbbbbbbbbb")
        list[list.count - 1] = .array(order)
        entries["list"] = .array(list)
        var body = receipt.body
        body["entries"] = .object(entries)
        inject(try LibraryWire.seal(.document(try LibraryDocument(body: body)), keys: keys), into: edge)
        await tv.sync()

        #expect(await tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(700)))
        let key = await tv.rowKey("set:deliver:simkl:42")
        let row = try #require(await tv.known[key]?.row.settings)
        #expect(LibraryLog.deliveryUnverified(row) != .array([]), "the shared epoch is listed")
        #expect(tracker.sent.withLock(\.listed) == 4, "both receipts at that epoch decided against the snapshot")
    }
}
