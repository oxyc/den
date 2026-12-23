import DenKit
import Foundation
import Testing
@testable import Den

/// TRACK-01 P3/P4 — the library ↔ watch-tracker wiring: user actions push; a pull reconciles in
/// (echo-safe — a pulled mark never loops back out).
@MainActor
@Suite("Library ↔ tracker sync (TRACK-01)")
struct LibraryTrackerSyncTests {
    private actor InterleavedStore: LibraryStore {
        let backing = InMemoryLibraryStore()
        var reads = 0
        func item(_ id: MediaIdentifier) async -> LibraryRecord? {
            reads += 1
            if reads == 2 {
                let row = LibraryRecord(id: id, addedAt: Date(timeIntervalSince1970: 1), at: Date(timeIntervalSince1970: 0))
                try? await backing.upsert(LibraryStateMachine.markWatched(row, at: Date(timeIntervalSince1970: 2000)))
            }
            return await backing.item(id)
        }
        func upsert(_ item: LibraryRecord) async throws { try await backing.upsert(item) }
        func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws { try await backing.commit(item, events: events) }
        func trackerEvents() async throws -> [TrackerEvent] { try await backing.trackerEvents() }
        func allActive() async -> [LibraryRecord] { await backing.allActive() }
        func allIncludingTombstones() async -> [LibraryRecord] { await backing.allIncludingTombstones() }
        func watchlist() async -> [LibraryRecord] { await backing.watchlist() }
        func continueWatching() async -> [LibraryRecord] { await backing.continueWatching() }
        func revision() async -> Int? { nil }
        func durableRevision() async -> Int? { nil }
    }

    @Test("a reaction cannot journal a concurrent Seen change as its own stale status")
    func concurrentReactionPreservesSeen() async throws {
        let store = InterleavedStore()
        let model = LibraryModel(store: store, now: { Date(timeIntervalSince1970: 1000) })
        await model.react(movie(42), .love)
        #expect(await store.item(MediaIdentifier(42, .movie))?.status.value == .watched)
        let events = try await store.trackerEvents()
        #expect(events.count == 1)
        #expect(events.first?.changes.keys.sorted() == ["reaction"])
    }

    @Test("local intent uses the injected installation identity")
    func injectedDeviceIdentity() async throws {
        let store = InMemoryLibraryStore()
        let device = "0011223344556677"
        var resolutions = 0
        let model = LibraryModel(store: store, deviceIdentity: {
            resolutions += 1
            return LibraryDeviceIdentityResolution(id: device)
        })

        await model.react(movie(42), .love)

        let event = try #require(try await store.trackerEvents().first)
        #expect(resolutions == 1)
        #expect(event.at.d == device)
        #expect(event.after.title?.status.at.d == device)
    }

    private func movie(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "M\(id)", overview: "",
                  posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    /// Wait for a fire-and-forget push to drain.
    ///
    /// These pushes are deliberately not awaited by the caller, so a test has to wait for them. A
    /// fixed sleep is a coin flip: it passed locally but failed intermittently once the rest of the
    /// suite's timing shifted, because 80 ms is not a guarantee under parallel test load. Polling
    /// makes the wait as long as it needs to be and no longer.
    private func eventually(
        timeout: Duration = .seconds(3),
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    @Test("syncFromTrackers marks a tracker-watched movie + restores a watchlist title")
    func test_pull_reconciles() async {
        let store = InMemoryLibraryStore()
        let library = LibraryModel(store: store)
        let stub = StubTracker(watched: [WatchedMark(item: TrackedItem(id: MediaIdentifier(603, .movie)),
                                                     watchedAt: Date(timeIntervalSince1970: 100))],
                               watchlist: [MediaIdentifier(550, .movie)])
        library.watchSync = WatchSync([stub])

        await library.syncFromTrackers(since: nil)
        #expect(library.isWatched(MediaIdentifier(603, .movie)))
        #expect(library.isInWatchlist(MediaIdentifier(550, .movie)))
        #expect(await stub.pushedWatched() == 0)   // echo guard: a pull never pushes back
        #expect(await stub.pushedList() == 0)      // …including the watchlist-restore path
    }

    @Test("a tracker rating maps to a local reaction (P5 two-way); echo-safe")
    func test_pull_ratingToReaction() async {
        let store = InMemoryLibraryStore()
        let library = LibraryModel(store: store)
        let id = MediaIdentifier(603, .movie)
        let stub = StubTracker(ratings: [RatingChange(id: id, rating: 10, ratedAt: Date(timeIntervalSince1970: 100))])
        library.watchSync = WatchSync([stub])

        await library.syncFromTrackers(since: nil)
        #expect(library.reaction(for: id) == .love)   // 10 → love
        #expect(await stub.pushedRating() == 0)        // echo guard: a pulled rating never pushes back
    }

    @Test("a fresher local reaction is not overwritten by an older tracker rating")
    func test_pull_ratingRespectsFresherLocal() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let id = MediaIdentifier(603, .movie)
        await library.react(movie(603), .dislike)   // local opinion now
        let stub = StubTracker(ratings: [RatingChange(id: id, rating: 10, ratedAt: Date(timeIntervalSince1970: 1))]) // old
        library.watchSync = WatchSync([stub])

        await library.syncFromTrackers(since: nil)
        #expect(library.reaction(for: id) == .dislike)   // fresher local wins
    }

    @Test("a pulled watched movie keeps the tracker's watch time, not now()")
    func test_pull_preservesWatchedAt() async {
        let store = InMemoryLibraryStore()
        let library = LibraryModel(store: store)
        let watchedAt = Date(timeIntervalSince1970: 100)
        library.watchSync = WatchSync([StubTracker(
            watched: [WatchedMark(item: TrackedItem(id: MediaIdentifier(603, .movie)), watchedAt: watchedAt)])])

        await library.syncFromTrackers(since: nil)
        #expect(await store.item(MediaIdentifier(603, .movie))?.watchedAt == watchedAt)
    }

    @Test("a locally-removed watchlist title is not resurrected by a pull (P4c tombstone)")
    func test_pull_respectsTombstone() async {
        let store = InMemoryLibraryStore()
        let library = LibraryModel(store: store)
        library.watchSync = WatchSync([StubTracker(watchlist: [MediaIdentifier(550, .movie)])])

        await library.addToWatchlist(movie(550))
        await library.remove(MediaIdentifier(550, .movie))   // tombstone
        await library.syncFromTrackers(since: nil)
        #expect(!library.isInWatchlist(MediaIdentifier(550, .movie)))
    }

    @Test("a local mark-watched pushes the movie to the trackers")
    func test_push_onUserAction() async {
        let stub = StubTracker()
        let library = LibraryModel(store: InMemoryLibraryStore())
        library.pushOutbox = PushOutbox(sync: WatchSync([stub]))   // writes route through the durable outbox

        await library.toggleWatched(movie(603))
        #expect(await eventually { await stub.pushedWatched() == 1 },
                "stub.pushedWatched() did not reach 1")
    }

    @Test("adding to the watchlist pushes a list change")
    func test_push_watchlist() async {
        let stub = StubTracker()
        let library = LibraryModel(store: InMemoryLibraryStore())
        library.pushOutbox = PushOutbox(sync: WatchSync([stub]))   // writes route through the durable outbox

        await library.addToWatchlist(movie(550))
        #expect(await eventually { await stub.pushedList() == 1 },
                "stub.pushedList() did not reach 1")
    }

    @Test("un-watching a movie mirrors a history-remove to the trackers")
    func test_push_unwatch() async {
        let stub = StubTracker()
        let library = LibraryModel(store: InMemoryLibraryStore())
        library.pushOutbox = PushOutbox(sync: WatchSync([stub]))   // writes route through the durable outbox

        await library.toggleWatched(movie(603))   // watched
        #expect(await eventually { await stub.pushedWatched() == 1 })
        await library.toggleWatched(movie(603))   // un-watched
        // Both pushes have to be waited for: the un-watch is queued behind the watch, so polling only
        // the first can observe it landing while the second is still in flight.
        #expect(await eventually {
            // Separate awaits: `&&` takes an autoclosure, which cannot be async.
            let watched = await stub.pushedWatched()
            let unwatched = await stub.pushedUnwatched()
            return watched == 1 && unwatched == 1
        }, "expected one watched push and one unwatched push")
    }

    @Test("removing a watched title does NOT push a de-watchlist (would wipe SIMKL history)")
    func test_remove_watchedDoesNotDewatchlist() async {
        let stub = StubTracker()
        let library = LibraryModel(store: InMemoryLibraryStore())
        library.pushOutbox = PushOutbox(sync: WatchSync([stub]))

        await library.toggleWatched(movie(603))              // now .watched (never watchlisted)
        await library.remove(MediaIdentifier(603, .movie))   // remove from library
        // A fixed wait, not `eventually`: this asserts a push does NOT happen, and polling for
        // "still zero" would succeed instantly without giving it a chance to.
        try? await Task.sleep(for: .milliseconds(200))
        #expect(await stub.pushedList() == 0)                // no de-watchlist → SIMKL history preserved
    }

    @Test("removing a watchlisted title DOES push a de-watchlist")
    func test_remove_watchlistedDewatchlists() async {
        let stub = StubTracker()
        let library = LibraryModel(store: InMemoryLibraryStore())
        library.pushOutbox = PushOutbox(sync: WatchSync([stub]))

        await library.addToWatchlist(movie(550))
        _ = await eventually { await stub.pushedList() > 0 }   // let the add fully drain first
        let afterAdd = await stub.pushedList()
        await library.remove(MediaIdentifier(550, .movie))
        // A removal is `status: none` (no tombstone), which den-core's event commands read as a list removal.
        #expect(await eventually { await stub.pushedList() > afterAdd },
                "the remove should have pushed a de-watchlist")
    }

    @Test("manually marking an episode watched pushes it to the trackers")
    func test_push_episodeWatched() async {
        let stub = StubTracker()
        let library = LibraryModel(store: InMemoryLibraryStore())
        library.pushOutbox = PushOutbox(sync: WatchSync([stub]))

        library.pushEpisodeWatched(series: MediaIdentifier(1399, .tv), season: 1, episode: 2, watched: true)
        #expect(await eventually { await stub.pushedWatched() == 1 },
                "stub.pushedWatched() did not reach 1")
    }

    @Test("marking a whole series Seen does not push (series watched flows from episode scrobbles)")
    func test_push_seriesNotPushed() async {
        let stub = StubTracker()
        let library = LibraryModel(store: InMemoryLibraryStore())
        library.pushOutbox = PushOutbox(sync: WatchSync([stub]))   // writes route through the durable outbox

        await library.markWatched(MediaIdentifier(1399, .tv))
        #expect(await eventually { await stub.pushedWatched() == 0 },
                "stub.pushedWatched() did not reach 0")
    }

    /// A WatchTracker double: returns canned pulls + counts pushes.
    private actor Counters {
        var watched = 0, unwatched = 0, list = 0, rating = 0
        var marks: [WatchedMark] = []
        var listed: [WatchlistEntry] = []
        func record(_ values: [WatchedMark]) { marks += values }
        func remove(_ values: [TrackedItem]) { marks.removeAll { values.contains($0.item) } }
        func record(_ values: [ListChange]) {
            for value in values {
                listed.removeAll { $0.id == value.id }
                if value.added { listed.append(WatchlistEntry(id: value.id, addedAt: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970)))) }
            }
        }
        func add(watched: Int = 0, unwatched: Int = 0, list: Int = 0, rating: Int = 0) {
            self.watched += watched; self.unwatched += unwatched; self.list += list; self.rating += rating
        }
    }
    private struct StubTracker: WatchTracker {
        let id = TrackerID.other
        var watched: [WatchedMark] = []
        var watchlist: [MediaIdentifier] = []
        var ratings: [RatingChange] = []
        private let counters = Counters()
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func pushWatched(_ marks: [WatchedMark]) async -> Bool { await counters.record(marks); await counters.add(watched: marks.count); return true }
        func pushUnwatched(_ items: [TrackedItem]) async -> Bool { await counters.remove(items); await counters.add(unwatched: items.count); return true }
        func pushList(_ changes: [ListChange]) async -> Bool { await counters.record(changes); await counters.add(list: changes.count); return true }
        func pushRatings(_ changes: [RatingChange]) async -> Bool { await counters.add(rating: changes.count); return true }
        func pullWatchedMovies(since: Date?) async -> [WatchedMark] { watched }
        func pullWatchlist(since: Date?) async -> [WatchlistEntry] {
            watchlist.map { WatchlistEntry(id: $0, addedAt: Date(timeIntervalSince1970: 100)) }
        }
        func pullRatings(since: Date?) async -> [RatingChange] { ratings }
        func journalSnapshot() async throws -> TrackerJournalSnapshot {
            let marks = await counters.marks
            let lists = await counters.listed
            return TrackerJournalSnapshot(watched: watched + marks,
                watchlist: lists + watchlist.map { WatchlistEntry(id: $0, addedAt: Date(timeIntervalSince1970: 100)) },
                ratings: ratings, episodesComplete: true)
        }
        func pushedWatched() async -> Int { await counters.watched }
        func pushedUnwatched() async -> Int { await counters.unwatched }
        func pushedList() async -> Int { await counters.list }
        func pushedRating() async -> Int { await counters.rating }
    }

    /// An in-memory baseline store, seeded with what the tracker "last reported".
    private final class MemorySnapshots: TrackerListSnapshotStore, @unchecked Sendable {
        private let lock = NSLock()
        private var byTracker: [TrackerID: Set<MediaIdentifier>]
        init(_ seed: [TrackerID: Set<MediaIdentifier>] = [:]) { byTracker = seed }
        func snapshot(for tracker: TrackerID) -> Set<MediaIdentifier> {
            lock.lock(); defer { lock.unlock() }
            return byTracker[tracker] ?? []
        }
        func setSnapshot(_ ids: Set<MediaIdentifier>, for tracker: TrackerID) {
            lock.lock(); defer { lock.unlock() }
            byTracker[tracker] = ids
        }
    }

    /// A tracker that reports an exact watchlist and whether it enumerated the whole thing.
    private struct ListTracker: WatchTracker {
        let id: TrackerID
        let entries: [MediaIdentifier]
        let complete: Bool
        func reachable() async -> Bool { true }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func pullWatchlist(since: Date?) async -> [WatchlistEntry] {
            entries.map { WatchlistEntry(id: $0, addedAt: Date(timeIntervalSince1970: 100)) }
        }
        func consumeWatchlistWasComplete() async -> Bool { complete }
        func journalSnapshot() async throws -> TrackerJournalSnapshot {
            guard complete else { throw LibraryStoreError() }
            return TrackerJournalSnapshot(
                watched: [],
                watchlist: entries.map { WatchlistEntry(id: $0, addedAt: Date(timeIntervalSince1970: 100)) },
                ratings: [], episodesComplete: true)
        }
    }

    private func seeded(_ ids: [MediaIdentifier]) async -> (LibraryModel, InMemoryLibraryStore) {
        let store = InMemoryLibraryStore()
        let library = LibraryModel(store: store)
        for id in ids { await library.addToWatchlist(movie(id.id.rawValue)) }
        return (library, store)
    }

    @Test("a title removed on a tracker is removed locally (P6)")
    func test_pull_mirrorsRemoval() async {
        let (library, _) = await seeded([MediaIdentifier(1, .movie), MediaIdentifier(2, .movie)])
        library.snapshotStore = MemorySnapshots([.other: [MediaIdentifier(1, .movie), MediaIdentifier(2, .movie)]])
        library.watchSync = WatchSync([ListTracker(id: .other, entries: [MediaIdentifier(1, .movie)],
                                                   complete: true)])

        await library.syncFromTrackers(since: nil)
        #expect(library.isInWatchlist(MediaIdentifier(1, .movie)))
        #expect(!library.isInWatchlist(MediaIdentifier(2, .movie)), "removed on the tracker")
    }

    /// The catastrophic case: a fetch that failed or was skipped returns nothing. Mirroring it would wipe
    /// the whole watchlist.
    @Test("an incomplete pull never removes anything (P6)")
    func test_pull_incompleteNeverRemoves() async {
        let (library, _) = await seeded([MediaIdentifier(1, .movie), MediaIdentifier(2, .movie)])
        library.snapshotStore = MemorySnapshots([.other: [MediaIdentifier(1, .movie), MediaIdentifier(2, .movie)]])
        library.watchSync = WatchSync([ListTracker(id: .other, entries: [], complete: false)])

        await library.syncFromTrackers(since: nil)
        #expect(library.isInWatchlist(MediaIdentifier(1, .movie)))
        #expect(library.isInWatchlist(MediaIdentifier(2, .movie)))
    }

    /// A pull must never push back — otherwise one tracker's removal would propagate to another as well.
    @Test("mirroring a removal does not push it back out (P6)")
    func test_pull_removalIsEchoSafe() async {
        let (library, _) = await seeded([MediaIdentifier(2, .movie)])
        let spy = StubTracker(watched: [], watchlist: [])   // stands in as the OTHER tracker
        library.snapshotStore = MemorySnapshots([.other: [MediaIdentifier(2, .movie)]])
        library.watchSync = WatchSync([ListTracker(id: .other, entries: [], complete: true)])
        library.pushOutbox = PushOutbox(sync: WatchSync([spy]))

        await library.syncFromTrackers(since: nil)
        #expect(!library.isInWatchlist(MediaIdentifier(2, .movie)))
        #expect(await spy.pushedList() == 0, "a pulled removal must not echo back to the trackers")
    }
}
