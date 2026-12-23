import Foundation
import Synchronization
import Testing
@testable import DenKit

/// Delivery is per-tracker, not all-or-nothing. A tracker that refuses everything — a revoked token, an API
/// key the service stopped accepting, a 403 that answers every call — used to retain the whole batch for the
/// trackers that had already taken it, and re-send it to them on every drain. The queue then never emptied
/// and never reported progress, which is what "0/25 delivered" looks like from the outside.
@Suite("PushOutbox — one refusing tracker doesn't block the others")
struct PushOutboxPerTrackerTests {
    private final class Spy: WatchTracker, @unchecked Sendable {
        let id: TrackerID
        private let accepts: Bool
        private let calls = Mutex(0)
        var sends: Int { calls.withLock { $0 } }

        init(id: TrackerID, accepts: Bool) {
            self.id = id
            self.accepts = accepts
        }
        func reachable() async -> Bool { accepts }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func pushList(_ changes: [ListChange]) async -> Bool {
            calls.withLock { $0 += 1 }
            return accepts
        }
    }

    private func add(_ n: Int) -> PendingPush {
        let at = Date(timeIntervalSince1970: 1_000)
        return PendingPush(kind: .list, id: MediaIdentifier(n, .movie), added: true, at: at, enqueuedAt: at)
    }

    @Test("a working tracker receives the push even though the other refuses")
    func test_workingTrackerStillGetsIt() async {
        let good = Spy(id: .simkl, accepts: true)
        let bad = Spy(id: .other, accepts: false)
        let outbox = PushOutbox(sync: WatchSync([good, bad]), initial: [add(1)])

        await outbox.drain()

        #expect(good.sends == 1)
        #expect(bad.sends == 1)
    }

    @Test("the retry goes only to the tracker that refused, and the push is kept for it")
    func test_retryTargetsOnlyTheFailure() async {
        let good = Spy(id: .simkl, accepts: true)
        let bad = Spy(id: .other, accepts: false)
        let outbox = PushOutbox(sync: WatchSync([good, bad]), initial: [add(1)])

        await outbox.drain()
        await outbox.drain()

        // Banked: the tracker that took it is never sent it twice...
        #expect(good.sends == 1)
        // ...while the one that refused is retried, and the push is retained so it can still land.
        #expect(bad.sends == 2)
        #expect(await outbox.count == 1)
    }

    @Test("a push every tracker accepts leaves the queue empty")
    func test_fullDeliveryClearsTheQueue() async {
        let good = Spy(id: .simkl, accepts: true)
        let alsoGood = Spy(id: .other, accepts: true)
        let outbox = PushOutbox(sync: WatchSync([good, alsoGood]), initial: [add(1)])

        await outbox.drain()

        #expect(await outbox.isEmpty)
    }
}
