import Foundation
import Testing
@testable import DenKit

/// TRACK-01 P3/P4/P5 — the SIMKL push/pull data ops + the WatchSync fan-out/union.
@Suite("Tracker sync (TRACK-01 P3-P5)")
struct TrackerSyncTests {
    private func mediaID(_ id: Int, _ type: MediaType = .movie) -> MediaIdentifier { MediaIdentifier(id, type) }
    private func mark(_ id: Int, at: TimeInterval) -> WatchedMark {
        WatchedMark(item: TrackedItem(id: mediaID(id)), watchedAt: Date(timeIntervalSince1970: at))
    }

    // MARK: SIMKL

    @Test("SIMKL pushWatched posts to /sync/history")
    func test_simkl_pushWatched() async {
        let mock = MockHTTPClient().on("/sync/history", .json("{}"))
        let tracker = SimklTracker(client: SimklClient(httpClient: mock, clientID: "c"), token: { "tok" })
        #expect(await tracker.pushWatched([mark(603, at: 1_700_000_000)]))
        let body = String(decoding: mock.lastRequest?.httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains("\"tmdb\":603"))
    }

    @Test("SIMKL pull is activities-gated: skips the fetch when unchanged since `since`")
    func test_simkl_pull_gated() async {
        let activities = #"{"movies":{"completed":"2026-01-01T00:00:00Z","plantowatch":"2026-01-01T00:00:00Z"}}"#
        let items = #"{"movies":[{"status":"completed","last_watched_at":"2026-01-03T00:00:00Z","movie":{"ids":{"tmdb":42}}}]}"#
        let mock = MockHTTPClient().on("/sync/activities", .json(activities)).on("/sync/all-items/movies", .json(items))
        let tracker = SimklTracker(client: SimklClient(httpClient: mock, clientID: "c"), token: { "tok" })

        // `since` after the completed stamp → unchanged → no all-items fetch, no marks.
        let none = await tracker.pullWatchedMovies(since: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(none.isEmpty)
        // `since` = nil → full pull → the one completed movie.
        let all = await tracker.pullWatchedMovies(since: nil)
        #expect(all.map(\.item.id) == [mediaID(42)])
    }

    @Test("SIMKL pushList adds with to:plantowatch")
    func test_simkl_pushList() async {
        let mock = MockHTTPClient().on("/sync/add-to-list", .json("{}"))
        let tracker = SimklTracker(client: SimklClient(httpClient: mock, clientID: "c"), token: { "tok" })
        #expect(await tracker.pushList([ListChange(id: mediaID(7), added: true)]))
        let body = String(decoding: mock.lastRequest?.httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains("plantowatch"))
        #expect(body.contains("\"tmdb\":7"))
    }

    @Test("SIMKL watchlist-remove of a show posts a bare show id (not an episode-shaped body)")
    func test_simkl_pushList_removeShow() async {
        let mock = MockHTTPClient().on("/sync/history/remove", .json("{}"))
        let tracker = SimklTracker(client: SimklClient(httpClient: mock, clientID: "c"), token: { "tok" })
        #expect(await tracker.pushList([ListChange(id: mediaID(1399, .tv), added: false)]))
        let body = String(decoding: mock.lastRequest?.httpBody ?? Data(), as: UTF8.self)
        #expect(mock.lastRequest?.url?.absoluteString.contains("/sync/history/remove") == true)
        #expect(body.contains("\"shows\""))
        #expect(body.contains("\"tmdb\":1399"))
        #expect(!body.contains("seasons"))   // a whole show leaves the list — no episode nesting to drop it
    }

    @Test("SIMKL pullRatings is activities-gated + reads user_rating from all-items")
    func test_simkl_pullRatings() async {
        let activities = #"{"movies":{"rated_at":"2026-01-02T00:00:00Z"}}"#
        let movies = #"{"movies":[{"status":"completed","user_rating":9,"movie":{"ids":{"tmdb":42}}},{"status":"plantowatch","movie":{"ids":{"tmdb":7}}}]}"#
        let mock = MockHTTPClient().on("/sync/activities", .json(activities))
            .on("/sync/all-items/movies", .json(movies)).on("/sync/all-items/shows", .json(#"{"shows":[]}"#))
        let tracker = SimklTracker(client: SimklClient(httpClient: mock, clientID: "c"), token: { "tok" })
        // Unchanged since the rated stamp → no ratings.
        #expect(await tracker.pullRatings(since: Date(timeIntervalSince1970: 1_800_000_000)).isEmpty)
        // Full pull → only the rated movie (42), not the unrated plantowatch (7).
        let changes = await tracker.pullRatings(since: nil)
        #expect(changes.map(\.id) == [mediaID(42)])
        #expect(changes.first?.rating == 9)
        // Epoch-stamped: SIMKL has no per-item rating time, so a pulled rating never clobbers a real one.
        #expect(changes.first?.ratedAt == Date(timeIntervalSince1970: 0))
    }

    @Test("SIMKL pullWatchedShows returns completed shows as series-level marks")
    func test_simkl_pullWatchedShows() async {
        let activities = #"{"tv_shows":{"completed":"2026-01-01T00:00:00Z"}}"#
        let shows = #"""
            {"shows":[{"status":"completed","last_watched_at":"2026-01-02T00:00:00Z","show":{"ids":{"tmdb":1399}}},{
            "status":"plantowatch","show":{"ids":{"tmdb":99}}}]}
        """#
        let mock = MockHTTPClient().on("/sync/activities", .json(activities)).on("/sync/all-items/shows", .json(shows))
        let tracker = SimklTracker(client: SimklClient(httpClient: mock, clientID: "c"), token: { "tok" })
        let marks = await tracker.pullWatchedShows(since: nil)
        #expect(marks.map(\.item.id) == [mediaID(1399, .tv)])   // only the completed show, not plantowatch
    }

    @Test("SIMKL pullWatchlist unions plantowatch shows with movies")
    func test_simkl_pullWatchlist_shows() async {
        let activities = #"{"tv_shows":{"plantowatch":"2026-01-01T00:00:00Z"}}"#
        let movies = #"{"movies":[]}"#
        let shows = #"{"shows":[{"status":"plantowatch","show":{"ids":{"tmdb":1399}}}]}"#
        let mock = MockHTTPClient().on("/sync/activities", .json(activities))
            .on("/sync/all-items/movies", .json(movies)).on("/sync/all-items/shows", .json(shows))
        let tracker = SimklTracker(client: SimklClient(httpClient: mock, clientID: "c"), token: { "tok" })
        let ids = await tracker.pullWatchlist(since: nil).map(\.id)
        #expect(ids.contains(mediaID(1399, .tv)))
    }

    // MARK: WatchSync fan-out / union

    @Test("WatchSync unions watched pulls across trackers, keeping the earliest watchedAt")
    func test_watchsync_union() async {
        let a = StubTracker(id: .other, watched: [mark(1, at: 200), mark(2, at: 100)])
        let b = StubTracker(id: .simkl, watched: [mark(1, at: 50)])   // same id, earlier stamp wins
        let synced = WatchSync([a, b])
        let marks = await synced.pullWatchedMovies(since: nil).sorted { $0.item.id.id.rawValue < $1.item.id.id.rawValue }
        #expect(marks.map(\.item.id) == [mediaID(1), mediaID(2)])
        #expect(marks.first { $0.item.id == mediaID(1) }?.watchedAt == Date(timeIntervalSince1970: 50))
    }

    @Test("WatchSync fans a mark out to every tracker")
    func test_watchsync_fanout() async {
        let a = StubTracker(id: .other), b = StubTracker(id: .simkl)
        await WatchSync([a, b]).markWatched([mark(9, at: 1)])
        #expect(await a.pushedCount() == 1)
        #expect(await b.pushedCount() == 1)
    }

    @Test("WatchSync.reachable is true if any tracker responds, false if none do")
    func test_watchsync_reachable() async {
        #expect(await WatchSync([StubTracker(id: .other, up: false), StubTracker(id: .simkl, up: true)]).reachable())
        #expect(await WatchSync([StubTracker(id: .other, up: false), StubTracker(id: .simkl, up: false)]).reachable() == false)
    }

    @Test("WatchSync unions ratings across trackers, keeping the latest ratedAt")
    func test_watchsync_ratingsUnion() async {
        let rating = { (id: Int, value: Int, at: TimeInterval) in
            RatingChange(id: self.mediaID(id), rating: value, ratedAt: Date(timeIntervalSince1970: at))
        }
        let a = StubTracker(id: .other, ratings: [rating(1, 7, 100)])
        let b = StubTracker(id: .simkl, ratings: [rating(1, 10, 200)])   // same id, later stamp wins
        let changes = await WatchSync([a, b]).pullRatings(since: nil)
        #expect(changes.count == 1)
        #expect(changes.first?.rating == 10)
    }

    /// A minimal in-memory WatchTracker for the facade tests.
    private actor Counter { var n = 0; func bump() { n += 1 }; func value() -> Int { n } }
    private struct StubTracker: WatchTracker {
        let id: TrackerID
        var watched: [WatchedMark] = []
        var ratings: [RatingChange] = []
        var up = false
        private let counter = Counter()
        func reachable() async -> Bool { up }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func pushWatched(_ marks: [WatchedMark]) async -> Bool { await counter.bump(); return true }
        func pullWatchedMovies(since: Date?) async -> [WatchedMark] { watched }
        func pullRatings(since: Date?) async -> [RatingChange] { ratings }
        func pushedCount() async -> Int { await counter.value() }
    }
}

/// TRACK-01 P3 durable outbox — a failed push is retained + retried; delivered ones drop; coalesced by axis.
@Suite("Push outbox (TRACK-01 P3)")
struct PushOutboxTests {
    private func mediaID(_ id: Int) -> MediaIdentifier { MediaIdentifier(id, .movie) }
    private func watched(_ id: Int) -> PendingPush {
        PendingPush(kind: .watched, id: mediaID(id), at: Date(timeIntervalSince1970: 1), enqueuedAt: Date(timeIntervalSince1970: 1))
    }

    /// A tracker that fails until `failing` is flipped off — models a transient 5xx.
    private actor FlakyTracker: WatchTracker {
        let id = TrackerID.other
        private var failing: Bool
        private var delivered = 0
        init(failing: Bool) { self.failing = failing }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func pushWatched(_ marks: [WatchedMark]) async -> Bool { if failing { return false }; delivered += marks.count; return true }
        func pushUnwatched(_ items: [TrackedItem]) async -> Bool { failing ? false : true }
        func pushList(_ changes: [ListChange]) async -> Bool { failing ? false : true }
        func pushRatings(_ changes: [RatingChange]) async -> Bool { failing ? false : true }
        func recover() { failing = false }
        func deliveredCount() -> Int { delivered }
    }

    @Test("a push that fails is retained; a later drain after recovery delivers it")
    func test_retryAfterFailure() async {
        let tracker = FlakyTracker(failing: true)
        let outbox = PushOutbox(sync: WatchSync([tracker]))
        await outbox.enqueue(watched(603))
        #expect(await outbox.count == 1)          // not delivered → still queued
        await tracker.recover()
        await outbox.drain()
        #expect(await outbox.isEmpty)          // delivered on retry
        #expect(await tracker.deliveredCount() == 1)
    }

    @Test("a delivered push drops from the queue")
    func test_deliveredDrops() async {
        let outbox = PushOutbox(sync: WatchSync([FlakyTracker(failing: false)]))
        await outbox.enqueue(watched(1))
        #expect(await outbox.isEmpty)
    }

    @Test("two writes on the same title+axis coalesce to the latest")
    func test_coalesce() async {
        let tracker = FlakyTracker(failing: true)   // keep them queued so we can inspect
        let outbox = PushOutbox(sync: WatchSync([tracker]))
        await outbox.enqueue(PendingPush(kind: .watched, id: mediaID(5), at: Date(timeIntervalSince1970: 1), enqueuedAt: Date(timeIntervalSince1970: 1)))
        await outbox.enqueue(PendingPush(kind: .unwatched, id: mediaID(5), at: Date(timeIntervalSince1970: 2), enqueuedAt: Date(timeIntervalSince1970: 2)))
        #expect(await outbox.count == 1)   // same watched axis for title 5 → the un-watch supersedes
    }

    @Test("initial persisted pushes are restored and drained")
    func test_restoreOnLaunch() async {
        let outbox = PushOutbox(sync: WatchSync([FlakyTracker(failing: false)]), initial: [watched(1), watched(2)])
        await outbox.drain()
        #expect(await outbox.isEmpty)
    }

    @Test("an episode watched push carries season/episode through to the tracker")
    func test_episodeCoordsDelivered() async {
        let tracker = CapturingTracker()
        let outbox = PushOutbox(sync: WatchSync([tracker]))
        await outbox.enqueue(PendingPush(kind: .watched, id: MediaIdentifier(1399, .tv), season: 2, episode: 5,
                                         at: Date(timeIntervalSince1970: 1), enqueuedAt: Date(timeIntervalSince1970: 1)))
        let captured = await tracker.captured()
        #expect(captured.first?.item.season == 2)
        #expect(captured.first?.item.episode == 5)
    }

    @Test("drain batches same-kind pending into one call, not one POST per item")
    func test_batchesByKind() async {
        func ep(_ n: Int) -> PendingPush {
            PendingPush(kind: .watched, id: MediaIdentifier(1399, .tv), season: 1, episode: n,
                        at: Date(timeIntervalSince1970: 1), enqueuedAt: Date(timeIntervalSince1970: 1))
        }
        let tracker = CapturingTracker()
        let outbox = PushOutbox(sync: WatchSync([tracker]), initial: [ep(1), ep(2), ep(3)])
        await outbox.drain()
        #expect(await tracker.captured().count == 3)   // all three episodes in a single pushWatched call…
        #expect(await tracker.watchedCalls() == 1)      // …one POST, not three
        #expect(await outbox.isEmpty)
    }

    /// Records the marks it was handed + counts calls, so a test can assert coords survive + batching.
    private actor CapturingTracker: WatchTracker {
        nonisolated let id = TrackerID.other
        private var watched: [WatchedMark] = []
        private var calls = 0
        nonisolated func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func pushWatched(_ marks: [WatchedMark]) async -> Bool { watched = marks; calls += 1; return true }
        func captured() -> [WatchedMark] { watched }
        func watchedCalls() -> Int { calls }
    }
}
