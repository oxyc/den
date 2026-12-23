import Foundation
import Synchronization
import Testing
@testable import DenKit

/// Work bound to an account the provider no longer has (#33).
///
/// A queued push records the account it is owed to, and is offered to a tracker only where that binding still
/// equals the tracker's identity. SIMKL's identity is its token's fingerprint, so a reconnect leaves the whole
/// queue bound to a value nothing will ever match again — never sent, never acknowledged, never counted.
@Suite("Outbox work bound to an account that is gone")
struct PushOutboxOrphanTests {
    /// Everything but `id` and `scrobble` has a protocol default, including `deliveryIdentity`, which answers
    /// the tracker's own raw value while connected and nil while not — which is the whole distinction here.
    private final class Spy: WatchTracker, @unchecked Sendable {
        let id: TrackerID
        let connected: Bool
        let sent = Mutex(0)
        var isConnected: Bool { connected }
        init(_ id: TrackerID = .simkl, connected: Bool = true) { self.id = id; self.connected = connected }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func journalSnapshot() async throws -> TrackerJournalSnapshot {
            .init(watched: [], watchlist: [], ratings: [], episodesComplete: true)
        }
        func pushWatched(_ marks: [WatchedMark]) async -> Bool { sent.withLock { $0 += marks.count }; return true }
    }

    private func push(boundTo bindings: [String: String]) -> PendingPush {
        var push = PendingPush(kind: .watched, id: MediaIdentifier(603, .movie),
                               at: Date(timeIntervalSince1970: 1000), enqueuedAt: Date(timeIntervalSince1970: 1000))
        push.eventID = "event-603-watched"
        push.accounts = bindings
        return push
    }

    /// Retired rather than rebound. Rebinding to whatever account is connected now is the one thing the
    /// binding exists to prevent, and the token hash cannot tell a new token from a different person.
    @Test("a push bound to a replaced token is retired, not delivered to whoever is connected now")
    func test_staleBindingIsRetired() async {
        let spy = Spy()
        let outbox = PushOutbox(sync: WatchSync([spy]),
                                initial: [push(boundTo: ["simkl": "fingerprint-of-a-token-since-replaced"])],
                                requireJournal: true)
        await outbox.drain()
        #expect(await outbox.isEmpty, "it can never be delivered, so it stops being counted as work")
        #expect(spy.sent.withLock { $0 } == 0, "and it is not handed to the account that happens to be here")
    }

    /// The case that makes a naive version destructive: a tracker that is merely offline reports no identity,
    /// and reading that as a mismatch would empty the queue every time SIMKL was down at launch.
    @Test("a disconnected provider is not evidence that the binding is stale")
    func test_disconnectedProviderAbstains() async {
        let outbox = PushOutbox(sync: WatchSync([Spy(connected: false)]),
                                initial: [push(boundTo: ["simkl": "fingerprint-of-a-token-since-replaced"])],
                                requireJournal: true)
        await outbox.drain()
        #expect(await outbox.count == 1, "held for when SIMKL answers again, exactly as an outage is held")
    }

    @Test("a binding that still matches is delivered as before")
    func test_matchingBindingIsUntouched() async {
        let spy = Spy()
        let outbox = PushOutbox(sync: WatchSync([spy]), initial: [push(boundTo: ["simkl": "simkl"])],
                                requireJournal: true)
        await outbox.drain()
        #expect(spy.sent.withLock { $0 } == 1)
        #expect(await outbox.isEmpty, "delivered and retired, not retired for being orphaned")
    }
}
