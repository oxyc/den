import Foundation
import Synchronization
import Testing
@testable import DenKit

@Suite("Durable tracker journal delivery")
struct TrackerJournalDeliveryTests {
    final class Spy: WatchTracker, @unchecked Sendable {
        let id: TrackerID
        let state: TrackerJournalSnapshot
        let available = Mutex(true)
        let refusing = Mutex(false)
        let sent = Mutex([Int]())
        var isConnected: Bool { available.withLock { $0 } }
        func refusesCredential() async -> Bool { refusing.withLock { $0 } }
        init(_ id: TrackerID = .simkl, state: TrackerJournalSnapshot = .init(watched: [], watchlist: [], ratings: [], episodesComplete: true)) {
            self.id = id; self.state = state
        }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func journalSnapshot() async throws -> TrackerJournalSnapshot {
            guard isConnected else { throw LibraryStoreError() }; return state
        }
        func pushWatched(_ marks: [WatchedMark]) async -> Bool { sent.withLock { $0.append(marks.count) }; return true }
        func pushUnwatched(_ items: [TrackedItem]) async -> Bool { sent.withLock { $0.append(items.count) }; return true }
        func pushList(_ items: [ListChange]) async -> Bool { sent.withLock { $0.append(items.count) }; return true }
        func pushRatings(_ items: [RatingChange]) async -> Bool { sent.withLock { $0.append(items.count) }; return true }
    }

    func push(_ id: Int = 1, kind: PendingPush.Kind = .watched, at: Double = 1000) -> PendingPush {
        var push = PendingPush(kind: kind, id: MediaIdentifier(id, .movie), at: Date(timeIntervalSince1970: at), enqueuedAt: Date(timeIntervalSince1970: at))
        push.eventID = "event-\(id)-\(at)-\(kind.rawValue)"
        push.stamp = WireStamp(t: Int64(at * 1000), c: 0, d: "web")
        return push
    }

    @Test("outage retains commands and per-provider acknowledgement survives restart")
    func outage() async {
        let good = Spy(.simkl), offline = Spy(.other)
        offline.available.withLock { $0 = false }
        let saved = Mutex([PendingPush]())
        let outbox = PushOutbox(sync: WatchSync([good, offline]), initial: [push()], persist: { value in saved.withLock { $0 = value } })
        await outbox.drain()
        #expect(await outbox.count == 1)
        #expect(saved.withLock { $0.first?.deliveredTo } == ["simkl"])
        offline.available.withLock { $0 = true }
        let restored = PushOutbox(sync: WatchSync([good, offline]), initial: saved.withLock { $0 }, clock: { Date(timeIntervalSince1970: 9_999_999_999) })
        await restored.drain()
        #expect(await restored.isEmpty)
        #expect(good.sent.withLock { $0 } == [1])
        #expect(offline.sent.withLock { $0 } == [1])
    }

    /// The other half of the outage rule. A refused credential is not a bad minute: it answers every call the
    /// same way for as long as the key stays bad, so a tracker in that state must stop being owed — otherwise
    /// nothing the healthy tracker accepts can ever complete, and the queue is re-attempted forever.
    @Test("a tracker refusing the credential stops being owed and the rest drains")
    func refusedCredential() async {
        let good = Spy(.simkl), refused = Spy(.other)
        refused.available.withLock { $0 = false }   // a 403 fails its preflight snapshot too
        refused.refusing.withLock { $0 = true }
        let outbox = PushOutbox(sync: WatchSync([good, refused]), initial: [push()])
        await outbox.drain()
        #expect(await outbox.isEmpty)
        #expect(good.sent.withLock { $0 } == [1])
        #expect(refused.sent.withLock { $0.isEmpty })
    }

    /// Having nobody left to acknowledge is not permission to drop the work. This is the guard against
    /// simplifying the owed set to a plain `all.subtracting(refusing)`: that leaves it empty when every
    /// tracker refuses, `isSuperset(of: [])` is true of everything, and the whole backlog would complete and
    /// retire without one write leaving the device.
    @Test("every tracker refusing retains the whole backlog")
    func allRefusing() async {
        let first = Spy(.simkl), second = Spy(.other)
        for spy in [first, second] {
            spy.available.withLock { $0 = false }
            spy.refusing.withLock { $0 = true }
        }
        let outbox = PushOutbox(sync: WatchSync([first, second]), initial: [push()])
        await outbox.drain()
        #expect(await outbox.count == 1)
    }

    /// Finished work leaves the queue but not the record: the receipt is what a relaunch reads to know the
    /// command already landed. The assertions deliberately run against the save made AFTER retirement — the
    /// one that ends the drain — so retiring an entry without keeping it in what is persisted fails here,
    /// rather than silently re-delivering every completed push on the next launch.
    @Test("a completed push leaves the working set and is saved as a receipt")
    func completedBecomesAReceipt() async {
        let spy = Spy()
        let saved = Mutex([PendingPush]())
        let outbox = PushOutbox(sync: WatchSync([spy]), initial: [push()],
                                persist: { value in saved.withLock { $0 = value } })
        await outbox.drain()
        #expect(await outbox.isEmpty)
        #expect(saved.withLock { $0.count } == 1)
        #expect(saved.withLock { $0.first?.completed } == true)
        #expect(saved.withLock { $0.first?.at } == .distantPast,
                "the last save holds it in its retired shape, a receipt: the save came after retirement")
        let restored = PushOutbox(sync: WatchSync([spy]), initial: saved.withLock { $0 })
        await restored.reconcileEvents([push()])
        #expect(spy.sent.withLock { $0 } == [1], "a receipt must not be delivered a second time")
    }

    @Test("an acknowledgement records its stable account and the remote rating value")
    func settlementEvidence() async {
        let id = MediaIdentifier(7, .movie)
        let remote = RatingChange(id: id, rating: 9, ratedAt: Date(timeIntervalSince1970: 900))
        let spy = Spy(state: .init(watched: [], watchlist: [], ratings: [remote], episodesComplete: true))
        var rating = push(7, kind: .rating, at: 1_000)
        rating.rating = 10
        rating.baseline = true
        let outbox = PushOutbox(sync: WatchSync([spy]), initial: [rating], requireJournal: true)
        await outbox.drain()
        let receipt = await outbox.receipts.values.first
        #expect(receipt?.acknowledgedAccounts == ["simkl": "simkl"])
        #expect(receipt?.acknowledgedRemoteRatings == ["simkl": 9])
    }

    @Test("production upgrade drops legacy rows instead of bypassing preflight")
    func legacyUpgrade() async {
        let spy = Spy()
        let legacy = PendingPush(kind: .list, id: MediaIdentifier(1, .movie), added: false,
                                 at: Date(timeIntervalSince1970: 1000), enqueuedAt: Date())
        let queue = PushOutbox(sync: WatchSync([spy]), initial: [legacy], requireJournal: true)
        await queue.drain()
        #expect(spy.sent.withLock { $0.isEmpty }, "a row with no event id must never reach a tracker")
        #expect(await queue.isEmpty, "and it is dropped at load rather than retained forever")
    }

    @Test("250 queued actions recover in bounded batches, a second apart, and replay does not resend")
    func batches() async {
        let spy = Spy()
        let pushes = (1...250).map { push($0) }
        let pauses = RecordingSleeper()
        let outbox = PushOutbox(sync: WatchSync([spy]), initial: pushes, sleep: pauses.sleep)
        await outbox.drain()
        #expect(spy.sent.withLock { $0 } == [100, 100, 50])
        #expect(pauses.delays == [.seconds(1), .seconds(1)], "at most one POST a second")
        await outbox.reconcileEvents(pushes)
        #expect(spy.sent.withLock { $0 } == [100, 100, 50])
        #expect(await outbox.isEmpty)
    }

    @Test("an obsolete offline Seen is cancelled by a later Unseen")
    func supersession() async {
        let spy = Spy()
        let outbox = PushOutbox(sync: WatchSync([spy]), initial: [push()])
        await outbox.reconcileEvents([push(kind: .unwatched, at: 2000)])
        #expect(spy.sent.withLock { $0.isEmpty }) // absent remotely: no deletion request needed
        #expect(await outbox.isEmpty)
    }

    @Test("a newer remote watch prevents an old queued undo")
    func newerRemoteWins() async {
        let mark = WatchedMark(item: TrackedItem(id: MediaIdentifier(1, .movie)), watchedAt: Date(timeIntervalSince1970: 3000))
        let spy = Spy(state: .init(watched: [mark], watchlist: [], ratings: [], episodesComplete: true))
        let outbox = PushOutbox(sync: WatchSync([spy]), initial: [push(kind: .unwatched, at: 2000)])
        await outbox.drain()
        #expect(spy.sent.withLock { $0.isEmpty })
        #expect(await outbox.count == 1)
    }

    @Test("SIMKL undo cannot erase an independent rating")
    func safeUndo() async {
        let id = MediaIdentifier(1, .movie)
        let state = TrackerJournalSnapshot(watched: [WatchedMark(item: TrackedItem(id: id), watchedAt: Date(timeIntervalSince1970: 100))],
            watchlist: [], ratings: [RatingChange(id: id, rating: 10, ratedAt: Date(timeIntervalSince1970: 100))], episodesComplete: true)
        let spy = Spy(state: state)
        let outbox = PushOutbox(sync: WatchSync([spy]), initial: [push(kind: .unwatched)])
        await outbox.drain()
        #expect(spy.sent.withLock { $0.isEmpty })
        #expect(await outbox.count == 1)
    }

    @Test("partial HTTP success is not an acknowledgement for unresolved IDs")
    func partialReceipt() throws {
        // Which bucket, and how many — not a throw. An unresolved id is a permanent answer about that id, so
        // failing the whole write kept every command grouped with it queued for ever; naming it lets the rest
        // be accepted and says what did not land. Counts only: never a private response body.
        #expect(try TrackerWriteReceipt.unresolved(Data(#"{"not_found":{"movies":[{"ids":{"tmdb":1}}]}}"#.utf8))
            == ["movies ×1"])
        #expect(try TrackerWriteReceipt.unresolved(Data(#"{"not_found":{"movies":[],"shows":[]}}"#.utf8)).isEmpty)
        // A write that actually failed still throws.
        #expect(throws: (any Error).self) { try TrackerWriteReceipt.unresolved(Data(#"{"error":"bad"}"#.utf8)) }
    }

    @Test("a queue persistence failure prevents network writes")
    func failedPersistence() async {
        let spy = Spy()
        let outbox = PushOutbox(sync: WatchSync([spy]), initial: [push()], durablePersist: { _ in throw LibraryStoreError() })
        await outbox.drain()
        #expect(spy.sent.withLock { $0.isEmpty })
        #expect(await outbox.persistenceError != nil)
        #expect(await outbox.count == 1)
    }

    @Test("SQLite keeps a receipt as its event id, and legacy migration runs only once")
    func persistedReceipts() throws {
        let path = Self.temporaryStore()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let first = try TrackerOutboxStore(path: path, legacy: [push()])
        #expect(try first.load().count == 1)
        var receipt = push()
        receipt.completed = true
        receipt.deliveredTo = ["simkl", "other"]
        try first.save([receipt])
        let restored = try TrackerOutboxStore(path: path, legacy: [push(2)])
        // The id is the whole receipt: it is all the dedupe set is rebuilt from, and all that refuses a resend.
        #expect(try restored.load() == [PendingPush.receipt(eventID: receipt.eventID ?? "")])
    }

    /// The legacy queue is a UserDefaults blob no build removes, so a launch that decoded it whenever the store
    /// opened paid for it on the main thread every time, long after it had moved in.
    @Test("the legacy queue is read for the one-time move only")
    func legacyReadOnce() throws {
        let path = Self.temporaryStore()
        defer { try? FileManager.default.removeItem(atPath: path) }
        var reads = 0
        func legacy() -> [PendingPush] { reads += 1; return [push()] }
        _ = try TrackerOutboxStore(path: path, legacy: legacy())
        _ = try TrackerOutboxStore(path: path, legacy: legacy())
        #expect(reads == 1)
    }

    /// Receipts are durable for ever and cannot be evicted, so their COST is what has to be bounded. The queue
    /// on the user's device had reached 633 rows — one row per event ever delivered, each a whole `PendingPush`
    /// re-encoded on every single save.
    @Test("delivered pushes cost one durable row between them, not one row each")
    func receiptsCompactToOneRow() async throws {
        let path = Self.temporaryStore()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = try TrackerOutboxStore(path: path)
        let outbox = PushOutbox(sync: WatchSync([Spy()]), initial: (1...200).map { push($0) },
                                durablePersist: { try store.save($0) }, sleep: RecordingSleeper().sleep)
        await outbox.drain()
        await outbox.drain()   // retirement reaches the store on the save after it
        #expect(await outbox.isEmpty)
        let rows = try KeyValueTable(path: path, table: "tracker_outbox").readAll()
        #expect(Set(rows.keys) == ["migrated", "receipts"], "200 delivered pushes left \(rows.count) durable rows")
        #expect(try JSONDecoder().decode([PendingPush].self, from: rows["receipts"] ?? Data()).count == 200)
    }

    /// What the compaction must not cost. A baseline command's event id is minted from the library ROW's own
    /// stamp (`LibraryLog.baselinePushes`), so a reconciliation regenerates the identical id out of that row on
    /// every pass, for as long as the row keeps that state — indefinitely. The receipt is the only thing between
    /// that and writing the same play to SIMKL a second time, so it has to survive as an id alone.
    @Test("a receipt compacted to its id still refuses that event after a relaunch")
    func compactedReceiptRefusesRedelivery() async throws {
        let path = Self.temporaryStore()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let spy = Spy()
        let store = try TrackerOutboxStore(path: path)
        let outbox = PushOutbox(sync: WatchSync([spy]), initial: [push()], durablePersist: { try store.save($0) })
        await outbox.drain()
        await outbox.drain()
        #expect(spy.sent.withLock { $0 } == [1])
        // Relaunch: a fresh store over the same file, and a queue rebuilt from nothing but what it holds.
        let reopened = try TrackerOutboxStore(path: path)
        let restored = PushOutbox(sync: WatchSync([spy]), initial: try reopened.load(),
                                  durablePersist: { try reopened.save($0) })
        await restored.reconcileEvents([push()])
        #expect(spy.sent.withLock { $0 } == [1], "a compacted receipt must not be delivered a second time")
        #expect(await restored.isEmpty)
    }

    private static func temporaryStore() -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("outbox-\(UUID()).sqlite").path
    }
}
