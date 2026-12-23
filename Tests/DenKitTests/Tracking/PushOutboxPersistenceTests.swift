import Foundation
import Synchronization
import Testing
@testable import DenKit

/// The outbox does work in proportion to what changed. Every library sync hands it every command reconciliation
/// implies — thousands on a watched library, nearly all of them already delivered — and it used to read the tracker's
/// credential from the Keychain once per command and re-encode the whole queue three times, whatever had changed.
@Suite("Outbox: work only when the queue changes")
struct PushOutboxPersistenceTests {
    private final class Spy: WatchTracker, @unchecked Sendable {
        let id = TrackerID.simkl
        let sent = Mutex(0)
        let credentialReads = Mutex(0)
        var deliveryIdentity: String? {
            credentialReads.withLock { $0 += 1 }
            return "simkl"
        }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func journalSnapshot() async throws -> TrackerJournalSnapshot {
            .init(watched: [], watchlist: [], ratings: [], episodesComplete: true)
        }
        let accepts = Mutex(true)
        func pushWatched(_ marks: [WatchedMark]) async -> Bool {
            guard accepts.withLock({ $0 }) else { return false }
            sent.withLock { $0 += marks.count }
            return true
        }
    }

    @Test("the same commands over the same queue are not walked again; over a queue that changed they are")
    func test_repeatedReconcileWalksNothing() async {
        let spy = Spy()
        let outbox = PushOutbox(sync: WatchSync([spy]), requireJournal: true, sleep: RecordingSleeper().sleep)
        let known = pushes(200)
        await outbox.reconcileEvents(known)   // delivers them all
        await outbox.reconcileEvents(known)   // over the queue the delivery emptied
        let walked = await outbox.reconcilesApplied
        await outbox.reconcileEvents(known)
        #expect(await outbox.reconcilesApplied == walked, "nothing moved, so nothing is walked")
        #expect(spy.sent.withLock { $0 } == 200)

        // A command queued since, which the reconcile no longer implies, is superseded by the next one as before.
        spy.accepts.withLock { $0 = false }
        await outbox.enqueueEvents(pushes(1, from: 500))
        #expect(await outbox.count == 1)
        await outbox.reconcileEvents(known)
        #expect(await outbox.reconcilesApplied == walked + 1)
        #expect(await outbox.isEmpty, "superseded: the reconcile does not imply it")
    }

    private func pushes(_ count: Int, from first: Int = 0) -> [PendingPush] {
        (first..<(first + count)).map { n in
            var push = PendingPush(kind: .watched, id: MediaIdentifier(5000, .tv), season: 1, episode: n + 1,
                                   at: Date(timeIntervalSince1970: 1_789_000_000 + Double(n)),
                                   enqueuedAt: Date(timeIntervalSince1970: 1_789_000_000))
            push.eventID = "baseline:ep-\(n)"
            push.baseline = true
            return push
        }
    }

    @Test("a reconcile with nothing new neither saves the queue nor reads the credential per command")
    func test_unchangedReconcileDoesNoWork() async {
        let spy = Spy()
        let saves = Mutex(0)
        let outbox = PushOutbox(sync: WatchSync([spy]), requireJournal: true,
                                durablePersist: { _ in saves.withLock { $0 += 1 } }, sleep: RecordingSleeper().sleep)
        let known = pushes(200)
        await outbox.reconcileEvents(known)
        #expect(spy.sent.withLock { $0 } == 200)
        let saved = saves.withLock { $0 }
        let reads = spy.credentialReads.withLock { $0 }

        await outbox.reconcileEvents(known)
        #expect(saves.withLock { $0 } == saved, "nothing changed, so nothing is encoded or written")
        #expect(spy.credentialReads.withLock { $0 } - reads <= 1, "not a Keychain read per command")
        #expect(spy.sent.withLock { $0 } == 200, "and nothing is sent twice")

        await outbox.reconcileEvents(known + pushes(1, from: 200))
        #expect(spy.sent.withLock { $0 } == 201, "a new command beside them is delivered")
        #expect(saves.withLock { $0 } > saved, "and the queue that changed is saved")
    }

    @Test("the saved queue is decoded on the outbox's first use, not when it is built")
    func test_savedQueueLoadsOnFirstUse() async {
        let loads = Mutex(0)
        var waiting = pushes(3)
        for index in waiting.indices { waiting[index].retryAfter = Date().addingTimeInterval(86_400) }
        let saved = waiting
        let outbox = PushOutbox(sync: WatchSync([Spy()]), load: {
            loads.withLock { $0 += 1 }
            return saved
        }, requireJournal: true)
        #expect(loads.withLock { $0 } == 0, "building the outbox decodes nothing")
        #expect(await outbox.count == 3)
        #expect(await outbox.hasDueWork == false)
        #expect(loads.withLock { $0 } == 1, "read once, on first use")
    }
}
