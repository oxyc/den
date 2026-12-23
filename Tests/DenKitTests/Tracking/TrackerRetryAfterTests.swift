import Foundation
import Synchronization
import Testing
@testable import DenKit

/// A tracker's 429 names how long to stay away. The outbox used to retry at its own 10 s × 2ⁿ regardless, so a
/// SIMKL window of minutes was met with a retry every few seconds.
@Suite("Tracker Retry-After")
struct TrackerRetryAfterTests {
    private let marks = [WatchedMark(item: TrackedItem(id: MediaIdentifier(550, .movie)),
                                     watchedAt: Date(timeIntervalSince1970: 1))]

    @Test("SIMKL 429s carry the window the server named")
    func clientErrors() async {
        let limited = MockHTTPClient().setFallback(.status(429).with(headers: ["Retry-After": "60"]))
        await #expect(throws: SimklError.rateLimited(retryAfter: 60)) {
            try await SimklClient(httpClient: limited, clientID: "c").addWatched(marks, token: "tok")
        }
    }

    @Test("a tracker keeps its 429's window for the outbox, which reads it once")
    func trackerHint() async throws {
        let limited = MockHTTPClient().setFallback(.status(429).with(headers: ["Retry-After": "120"]))
        let tracker = SimklTracker(client: SimklClient(httpClient: limited, clientID: "c"), token: { "tok" })
        let before = Date()
        #expect(await tracker.pushWatched(marks) == false)
        let after = Date()
        let hint = try #require(await tracker.consumeRetryAfter())
        #expect(hint >= before.addingTimeInterval(120))
        #expect(hint <= after.addingTimeInterval(120))
        #expect(await tracker.consumeRetryAfter() == nil, "a window reaches the retry of the work that drew it, once")
    }

    /// Refuses every write, and names `hint` as when to come back.
    final class Limited: WatchTracker, @unchecked Sendable {
        let id = TrackerID.simkl
        private let hint: Mutex<Date?>
        init(hint: Date?) { self.hint = Mutex(hint) }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func journalSnapshot() async throws -> TrackerJournalSnapshot {
            TrackerJournalSnapshot(watched: [], watchlist: [], ratings: [], episodesComplete: true)
        }
        func pushWatched(_ marks: [WatchedMark]) async -> Bool { false }
        func consumeRetryAfter() async -> Date? { hint.withLock { value in defer { value = nil }; return value } }
    }

    private func push() -> PendingPush {
        var push = PendingPush(kind: .watched, id: MediaIdentifier(1, .movie), at: Date(timeIntervalSince1970: 1000),
                               enqueuedAt: Date(timeIntervalSince1970: 1000))
        push.eventID = "event-1"
        push.stamp = WireStamp(t: 1_000_000, c: 0, d: "tv")
        return push
    }

    /// What the retry was scheduled for, as the outbox saved it.
    private func scheduledRetry(hint: Date?, jitter: Double, now: Date) async throws -> TimeInterval {
        let saved = Mutex([PendingPush]())
        let outbox = PushOutbox(sync: WatchSync([Limited(hint: hint)]), initial: [push()],
                                persist: { rows in saved.withLock { $0 = rows } }, clock: { now }, jitter: { jitter })
        await outbox.drain()
        #expect(await outbox.hasDueWork == false)
        return try #require(saved.withLock { $0.first?.retryAfter }).timeIntervalSince(now)
    }

    @Test("a push a tracker rate-limited isn't retried before the window it named")
    func outboxWaitsOutTheWindow() async throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let wait = try await scheduledRetry(hint: now.addingTimeInterval(3600), jitter: 0, now: now)
        #expect(abs(wait - 3600) < 0.01, "retry due \(wait)s out, not the policy's 10 s")
    }

    @Test("without a window a retry keeps the policy's delay, pushed back by at most a quarter of it")
    func outboxJitter() async throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(abs(try await scheduledRetry(hint: nil, jitter: 0, now: now) - 10) < 0.01)
        #expect(abs(try await scheduledRetry(hint: nil, jitter: 1, now: now) - 12.5) < 0.01)
    }
}
