import Foundation
import Testing
@testable import DenKit

/// Delivery on a library with nothing to deliver: no lease taken or renewed, so the log's head stays
/// where it is, and no pass is asked for again.
@Suite("Library v4 delivery: a quiet library")
struct LibraryV4QuietDeliveryTests: LibraryV4Testing {
    @Test("once everything is delivered, a pass writes nothing — not even the lease — and asks for no other")
    func test_quietPassWritesNothing() async throws {
        let edge = FakeLibraryEdge()
        let tracker = V4Tracker()
        let tv = try await currentLibrary(edge, store: InMemoryLibraryStore([
            LibraryRecord(id: dune, status: .watched, progress: 1, addedAt: at(0), watchedAt: at(2), at: at(2)),
        ]))
        #expect(await deliverAfterNewStore(tv, tracker, at: 30))
        #expect(tracker.sent.withLock(\.watched) == 1)
        #expect(await tv.deliveryNeedsAnotherPass, "a pass that sent asks for one more, to see it through")

        let writes = edge.state.withLock(\.writes)
        let head = await tv.head
        for pass in 1...20 {
            #expect(await deliverAfterNewStore(tv, tracker, at: 30 + Double(pass) * 25))
        }
        #expect(edge.state.withLock(\.writes) == writes, "no lease renewal, no receipt")
        #expect(await tv.head == head)
        #expect(await !tv.deliveryNeedsAnotherPass)
        #expect(tracker.sent.withLock(\.watched) == 1)
    }

    @Test("an edit after a quiet spell takes the lease again and is delivered")
    func test_workAfterQuiet() async throws {
        let edge = FakeLibraryEdge()
        let tracker = V4Tracker()
        let store = InMemoryLibraryStore([
            LibraryRecord(id: dune, status: .watched, progress: 1, addedAt: at(0), watchedAt: at(2), at: at(2)),
        ])
        let tv = try await currentLibrary(edge, store: store)
        #expect(await deliverAfterNewStore(tv, tracker, at: 30))
        #expect(await deliverAfterNewStore(tv, tracker, at: 400))   // quiet: the lease lapses
        try await store.upsert(LibraryStateMachine.addToWatchlist(
            LibraryRecord(id: MediaIdentifier(603, .movie), addedAt: at(500), title: "The Matrix", at: at(500)),
            at: at(500)))
        await tv.sync()
        #expect(await deliverAfterNewStore(tv, tracker, at: 520))
        #expect(tracker.sent.withLock(\.listed) == 1)
        let lease = await tv.known[tv.rowKey("set:deliver:simkl:42")]?.row.settings?.values["lease"]?.value?
            .stringArrayValue
        #expect(lease?.first == device)
    }
}
