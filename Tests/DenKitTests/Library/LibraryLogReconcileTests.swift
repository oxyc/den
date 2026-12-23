import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import DenKit

/// Tracker reconciliation: every row this device can speak for, turned into the commands it still implies.
///
/// This is the catch-up path for Seen and Like saved before journals existed. It is additive ON PURPOSE —
/// replaying historical removals would delete at the provider what was removed here months ago — and it runs
/// after every sync, so it judges against freshly merged state rather than what the device happened to hold.
@Suite("Library log: tracker reconciliation")
struct LibraryLogReconcileTests {
    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32)))
    private let dune = MediaIdentifier(693134, .movie)
    private let severance = MediaIdentifier(95396, .tv)
    private let alien = MediaIdentifier(348, .movie)

    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_789_000_000 + seconds) }

    private func record(_ id: MediaIdentifier, title: String = "Title") -> LibraryRecord {
        LibraryRecord(id: id, addedAt: at(0), title: title, at: at(0))
    }

    /// The pushes one sync hands the feed. `wired: false` leaves `reconcileEvents` unset, which is how a
    /// device with no outbox behind it is configured.
    private func reconciled(_ records: [LibraryRecord], wired: Bool = true) async throws -> [PendingPush] {
        let captured = Mutex<[PendingPush]>([])
        var feed = LibraryLog.TrackerFeed(since: at(0), send: { _ in })
        if wired { feed.reconcileEvents = { pushes in captured.withLock { $0 = pushes } } }
        let client = LibraryLogClient(http: FakeLibraryEdge(),
                                      baseURL: URL(string: "https://edge.example")!, keys: keys)
        let log = try LibraryLog(store: InMemoryLibraryStore(records), client: client, keys: keys,
                                 device: "tv1", statePath: ":memory:", trackerFeed: feed)
        _ = await log.sync()
        return captured.withLock { $0 }
    }

    /// Reconciling folds every row the device can speak for, 3 s on a large library at launch, and with no tracker
    /// connected its commands have nowhere to go.
    @Test("no reconcile runs while the feed says no tracker wants it, and one does once it does")
    func test_skippedWithNoTrackerConnected() async throws {
        let calls = Mutex(0)
        let wanted = Mutex(false)
        var feed = LibraryLog.TrackerFeed(since: at(0), send: { _ in })
        feed.reconcileEvents = { _ in calls.withLock { $0 += 1 } }
        feed.wantsEvents = { wanted.withLock { $0 } }
        let client = LibraryLogClient(http: FakeLibraryEdge(), baseURL: URL(string: "https://edge.example")!, keys: keys)
        let log = try LibraryLog(store: InMemoryLibraryStore([
            LibraryStateMachine.addToWatchlist(record(dune, title: "Dune"), at: at(1)),
        ]), client: client, keys: keys, device: "tv1", statePath: ":memory:", trackerFeed: feed)
        _ = await log.sync()
        #expect(calls.withLock { $0 } == 0, "reconciled with no tracker to send to")
        wanted.withLock { $0 = true }
        _ = await log.sync()
        #expect(calls.withLock { $0 } == 1, "a connected tracker is reconciled on the next sync")
    }

    @Test("watchlist and watched state already on the device becomes catch-up commands")
    func test_baselineCommandsFromLocalState() async throws {
        let pushes = try await reconciled([
            LibraryStateMachine.addToWatchlist(record(dune, title: "Dune"), at: at(1)),
            LibraryStateMachine.markWatched(record(alien, title: "Alien"), at: at(2)),
        ])
        #expect(pushes.contains { $0.kind == .list && $0.id == dune && $0.added })
        #expect(pushes.contains { $0.kind == .watched && $0.id == alien })
        #expect(!pushes.isEmpty)
        #expect(pushes.allSatisfy { $0.baseline == true },
                "every one is a catch-up, so the outbox may check presence before writing")
        #expect(pushes.allSatisfy { $0.eventID?.hasPrefix("baseline:") == true },
                "and each carries a derived id, so a repeat reconcile is recognised rather than re-sent")
    }

    /// A series' watched state is its episodes' business. A title-level "watched" command for a show would
    /// claim at the tracker what the episode rows have not said, and no episode mark could then correct it.
    @Test("a series marked watched goes as its episodes, never as the title")
    func test_watchedSeriesIsNotATitleCommand() async throws {
        let pushes = try await reconciled([
            LibraryStateMachine.markWatched(record(severance, title: "Severance"), at: at(2)),
        ])
        #expect(pushes.isEmpty)
    }

    @Test("a reaction becomes a rating, on the same scale the trackers are given elsewhere")
    func test_baselineRatings() async throws {
        func rating(_ reaction: Reaction) async throws -> Int? {
            let pushes = try await reconciled([
                LibraryStateMachine.react(record(alien, title: "Alien"), reaction, at: at(3)),
            ])
            return pushes.first { $0.kind == .rating }?.rating
        }
        #expect(try await rating(.love) == 10)
        #expect(try await rating(.like) == 7)
        #expect(try await rating(.dislike) == 2)
    }

    /// The asymmetry is the point: a title added here propagates, a title REMOVED here does not reach out and
    /// remove it at the provider. Catch-up runs against state of unknown age, and a stale removal replayed at
    /// SIMKL is data the user cannot get back.
    @Test("a removed title produces no command at all")
    func test_removalsAreNotReplayed() async throws {
        let listed = LibraryStateMachine.addToWatchlist(record(dune, title: "Dune"), at: at(1))
        let pushes = try await reconciled([LibraryStateMachine.remove(listed, at: at(4))])
        #expect(!pushes.contains { $0.id == dune },
                "the tombstone is read — it just implies nothing additive")
    }

    @Test("un-watching locally is likewise not replayed as a removal")
    func test_unwatchIsNotReplayed() async throws {
        let watched = LibraryStateMachine.markWatched(record(severance, title: "Severance"), at: at(2))
        let pushes = try await reconciled([LibraryStateMachine.unwatch(watched, at: at(5))])
        #expect(!pushes.contains { $0.kind == .unwatched })
        #expect(!pushes.contains { $0.kind == .watched && $0.id == severance })
    }

    @Test("a part-watched movie is not claimed as seen")
    func test_partialProgressIsNotWatched() async throws {
        let started = LibraryStateMachine.updateProgress(record(alien, title: "Alien"), to: 0.4, at: at(6))
        let pushes = try await reconciled([started])
        #expect(!pushes.contains { $0.kind == .watched }, "0.4 is not a completed view")
    }

    /// With nothing to hand them to, the whole reconcile is skipped rather than computed and dropped: it reads
    /// the journal and the library and asks the policy per event, which is not work to do for no one.
    @Test("no outbox behind the feed means no reconcile at all")
    func test_noReconcileWithoutAFeed() async throws {
        let pushes = try await reconciled([
            LibraryStateMachine.addToWatchlist(record(dune, title: "Dune"), at: at(1)),
        ], wired: false)
        #expect(pushes.isEmpty)
    }

    /// Journalled actions are the non-catch-up half: each goes out under its own event id, and only while
    /// its field still wins the merged state — a later undo supersedes it without deleting the history.
    ///
    /// One log across both syncs, because the log remembers each event's verdict while its row holds still:
    /// the undo changes the row, so the remembered "deliver seen" must not survive into the second sync.
    @Test("a journalled action is delivered under its own id, and an undo journalled after it wins")
    func test_journalledEvents() async throws {
        let base = record(alien, title: "Alien")
        let before = TitleRow(record: base, device: "tv1", known: nil)
        let watched = LibraryStateMachine.markWatched(base, at: at(1))
        let seenRow = TitleRow(record: watched, device: "tv1", known: before)
        let seen = try #require(try TrackerEvent.capture(before: .title(before), after: .title(seenRow),
                                                        at: seenRow.status.at, id: "seen"))
        let store = InMemoryLibraryStore()
        try await store.commit(watched, events: [seen])
        let captured = Mutex<[PendingPush]>([])
        var feed = LibraryLog.TrackerFeed(since: at(0), send: { _ in })
        feed.reconcileEvents = { pushes in captured.withLock { $0 = pushes } }
        let client = LibraryLogClient(http: FakeLibraryEdge(),
                                      baseURL: URL(string: "https://edge.example")!, keys: keys)
        let log = try LibraryLog(store: store, client: client, keys: keys,
                                 device: "tv1", statePath: ":memory:", trackerFeed: feed)

        _ = await log.sync()
        let first = captured.withLock { $0 }
        // A push is named for the event and the field it moves.
        #expect(first.contains { $0.eventID == "seen:status" && $0.kind == .watched && $0.id == alien })
        #expect(!first.contains { $0.id == alien && $0.kind == .watched && $0.baseline == true },
                "the journalled action covers the axis, so no catch-up duplicate is sent beside it")

        let unwatched = LibraryStateMachine.unwatch(watched, at: at(2))
        let unseenRow = TitleRow(record: unwatched, device: "tv1", known: seenRow)
        let unseen = try #require(try TrackerEvent.capture(before: .title(seenRow), after: .title(unseenRow),
                                                          at: unseenRow.status.at, id: "unseen"))
        try await store.commit(unwatched, events: [unseen])

        _ = await log.sync()
        let second = captured.withLock { $0 }
        #expect(!second.contains { $0.eventID == "seen:status" }, "the undo won the merge, so the old seen is stale")
        #expect(second.contains { $0.eventID == "unseen:status" && $0.kind == .unwatched && $0.id == alien })
    }

    /// Episode progress kept outside the library, as the TV's episode store keeps it: the journal and each
    /// episode's canonical row.
    private struct Episodes: EpisodeProgressSyncing {
        let events: [TrackerEvent]
        let states: [EpisodeState]
        func trackerEvents() async throws -> [TrackerEvent] { events }
        func episodeStates() async -> [EpisodeState] { states }
        func titleExtras() async -> [MediaIdentifier: TitleExtras] { [:] }
        func merge(episodes: [EpisodeState], extras: [MediaIdentifier: TitleExtras]) async -> Bool { false }
        func revision() async -> Int? { nil }
        func durableRevision() async -> Int? { nil }
    }

    /// A household's history: per film an add, a watch and a reaction, each journalled; per episode a watch
    /// journalled, and for some a later rewatch that left the canonical row ahead of its event.
    private func history(films: Int, episodes: Int) async throws -> (InMemoryLibraryStore, Episodes) {
        let store = InMemoryLibraryStore()
        for n in 0..<films {
            var record = record(MediaIdentifier(1000 + n, .movie), title: "Film \(n)")
            var row = TitleRow(record: record, device: "tv1", known: nil)
            let steps: [(LibraryRecord, Date) -> LibraryRecord] = [
                LibraryStateMachine.addToWatchlist, LibraryStateMachine.markWatched,
                { LibraryStateMachine.react($0, .like, at: $1) },
            ]
            for (index, step) in steps.enumerated() {
                let next = step(record, at(Double(n * 10 + index + 1)))
                let after = TitleRow(record: next, device: "tv1", known: row)
                let event = try #require(try TrackerEvent.capture(before: .title(row), after: .title(after),
                                                                 at: after.newestStamp, id: "film-\(n)-\(index)"))
                try await store.commit(next, events: [event])
                (record, row) = (next, after)
            }
        }
        var events: [TrackerEvent] = []
        var states: [EpisodeState] = []
        for n in 0..<episodes {
            let title = WireTitle(type: .tv, id: 5000 + n / 10)
            let unseen = EpisodeRow(schema: 2, title: title, season: 1, episode: n % 10 + 1,
                                    progress: WireProgress(value: 0, at: .zero, viewing: 0))
            var seen = unseen
            seen.progress = WireProgress(value: 1, at: WireStamp(t: Int64(1_789_000_000_000 + n), c: 0, d: "tv1"),
                                         viewing: 0)
            let event = try #require(try TrackerEvent.capture(before: .episode(unseen), after: .episode(seen),
                                                             at: seen.progress.at, id: "ep-\(n)"))
            events.append(event)
            var canonical = seen
            if n.isMultiple(of: 3) {
                canonical.progress = WireProgress(value: 0.3, at: WireStamp(t: seen.progress.at.t + 60_000, c: 0, d: "tv1"),
                                                  viewing: 1, seconds: 600)
            }
            states.append(try #require(EpisodeState(row: canonical)))
        }
        return (store, Episodes(events: events, states: states))
    }

    /// The reconcile runs after every sync, and the TV syncs every 30 s while it is in use. With a journal of a
    /// household's history behind it, a sync with nothing new must not fold that whole history through den-core
    /// again — and the pushes it hands the outbox must be the ones a full replay gives.
    @Test("a sync with nothing new merges nothing, however long the history")
    func test_quietSyncMergesNothing() async throws {
        let (store, episodes) = try await history(films: 40, episodes: 60)
        let edge = FakeLibraryEdge()
        let captured = Mutex<[PendingPush]>([])
        func open() throws -> LibraryLog {
            var feed = LibraryLog.TrackerFeed(since: at(0), send: { _ in })
            feed.reconcileEvents = { pushes in captured.withLock { $0 = pushes } }
            let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
            return try LibraryLog(store: store, episodes: episodes, client: client, keys: keys,
                                  device: "tv1", statePath: ":memory:", trackerFeed: feed)
        }
        /// What a reconcile handed the outbox, without the time each push was queued at.
        func pushes() -> Set<String> {
            Set(captured.withLock { $0 }.map {
                "\($0.eventID ?? "-") \($0.kind) \($0.id) \($0.added) \($0.rating ?? -1) \($0.at.timeIntervalSince1970)"
            })
        }
        let log = try open()
        _ = await log.sync()
        let first = pushes()
        #expect(!first.isEmpty)

        let quiet = SyncCoreTally()
        await SyncCoreTally.$current.withValue(quiet) {
            for _ in 0..<10 { _ = await log.sync() }
        }
        #expect(quiet.byOp["merge"] == nil, "ten syncs with nothing new: \(quiet.byOp)")
        #expect(pushes() == first, "the same pushes as the sync that folded everything")

        // One more action on a film with history: its event and its record still reach the reconcile.
        let film = MediaIdentifier(1000, .movie)
        let watched = try #require(await store.item(film))
        let unwatched = LibraryStateMachine.unwatch(watched, at: at(10_000))
        let before = TitleRow(record: watched, device: "tv1", known: nil)
        let after = TitleRow(record: unwatched, device: "tv1", known: before)
        let undo = try #require(try TrackerEvent.capture(before: .title(before), after: .title(after),
                                                        at: after.status.at, id: "film-0-undo"))
        try await store.commit(unwatched, events: [undo])
        let changed = SyncCoreTally()
        await SyncCoreTally.$current.withValue(changed) { _ = await log.sync() }
        #expect(changed.byOp["merge"] ?? 0 <= 4, "only the film that moved is folded again: \(changed.byOp)")
        let incremental = pushes()
        #expect(incremental.contains { $0.hasPrefix("film-0-undo:status unwatched") }, "\(incremental)")
        #expect(!incremental.contains { $0.hasPrefix("film-0-1:status") }, "the undo supersedes the watch")

        // A fresh log folds everything from nothing, as a relaunch does: the same answer.
        _ = await (try open()).sync()
        #expect(pushes() == incremental)
    }

    @Test("an empty library reconciles to nothing")
    func test_emptyLibrary() async throws {
        #expect(try await reconciled([]).isEmpty)
    }
}
