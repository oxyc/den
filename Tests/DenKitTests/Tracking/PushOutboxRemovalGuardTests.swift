import Foundation
import Synchronization
import Testing
@testable import DenKit

/// The outgoing-removal circuit breaker. A watchlist removal is the only push that DESTROYS data on the far
/// side, and it reaches the outbox only from an explicit one-title-at-a-time user action — so a burst of them
/// is a bug, a bad migration, or a restore replaying an empty library, not a person. Unguarded, such a burst
/// would faithfully empty the user's tracker watchlists.
@Suite("PushOutbox — outgoing removal guard")
struct PushOutboxRemovalGuardTests {
    private struct Counts: Sendable { var added = 0; var removed = 0 }

    private final class Spy: WatchTracker, @unchecked Sendable {
        let id = TrackerID.other
        private let counts = Mutex(Counts())
        var removed: Int { counts.withLock { $0.removed } }
        var added: Int { counts.withLock { $0.added } }
        func reachable() async -> Bool { true }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func pushList(_ changes: [ListChange]) async -> Bool {
            counts.withLock { c in
                for change in changes { if change.added { c.added += 1 } else { c.removed += 1 } }
            }
            return true
        }
    }

    /// A clock the test can advance from a `@Sendable` closure.
    private final class TestClock: @unchecked Sendable {
        private let value: Mutex<Date>
        init(_ start: Date) { value = Mutex(start) }
        var now: Date { value.withLock { $0 } }
        func advance(_ by: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(by) } }
    }

    private func id(_ n: Int) -> MediaIdentifier { MediaIdentifier(n, .movie) }

    private func removal(_ n: Int, at: Date) -> PendingPush {
        PendingPush(kind: .list, id: id(n), added: false, at: at, enqueuedAt: at)
    }

    @Test("removals below the burst limit all propagate")
    func test_normalRemovalsPropagate() async {
        let spy = Spy()
        let now = Date(timeIntervalSince1970: 1_000)
        let outbox = PushOutbox(sync: WatchSync([spy]), clock: { now })
        for n in 0..<5 { await outbox.enqueue(removal(n, at: now)) }
        #expect(spy.removed == 5)
        #expect(await outbox.removalGuardTripped == false)
    }

    /// The scenario: something wipes the local library and every title enqueues a removal.
    @Test("a burst of removals trips the guard and stops propagating")
    func test_burstIsDropped() async {
        let spy = Spy()
        let now = Date(timeIntervalSince1970: 1_000)
        let outbox = PushOutbox(sync: WatchSync([spy]), clock: { now })
        for n in 0..<200 { await outbox.enqueue(removal(n, at: now)) }
        #expect(await outbox.removalGuardTripped)
        #expect(spy.removed <= PushOutbox.removalBurstLimit,
                "a local wipe must not empty the trackers")
        #expect(spy.removed < 200)
    }

    /// Additions must never be caught by the guard — re-adding a title is harmless, and blocking them would
    /// break normal use for a safety property that only removals need.
    @Test("additions are never blocked, even after the guard trips")
    func test_additionsUnaffected() async {
        let spy = Spy()
        let now = Date(timeIntervalSince1970: 1_000)
        let outbox = PushOutbox(sync: WatchSync([spy]), clock: { now })
        for n in 0..<200 { await outbox.enqueue(removal(n, at: now)) }
        #expect(await outbox.removalGuardTripped)
        for n in 500..<510 {
            await outbox.enqueue(PendingPush(kind: .list, id: id(n), added: true, at: now, enqueuedAt: now))
        }
        #expect(spy.added == 10)
    }

    /// Removals spread over time are a person tidying up, not a wipe — the window must forget old ones.
    @Test("removals spread beyond the window keep propagating")
    func test_slowRemovalsAreNotThrottled() async {
        let spy = Spy()
        let clock = TestClock(Date(timeIntervalSince1970: 1_000))
        let outbox = PushOutbox(sync: WatchSync([spy]), clock: { clock.now })
        for n in 0..<60 {
            clock.advance(PushOutbox.removalWindow + 1)
            await outbox.enqueue(removal(n, at: clock.now))
        }
        #expect(await outbox.removalGuardTripped == false)
        #expect(spy.removed == 60)
    }

    /// A batch is for bulk ADDITIONS (marking a series watched). Bulk removal has no legitimate caller.
    @Test("a batch never carries removals")
    func test_batchRefusesRemovals() async {
        let spy = Spy()
        let now = Date(timeIntervalSince1970: 1_000)
        let outbox = PushOutbox(sync: WatchSync([spy]), clock: { now })
        await outbox.enqueueBatch((0..<30).map { removal($0, at: now) })
        #expect(spy.removed == 0)
    }
}
