import Foundation
import Testing
@testable import DenKit

/// The union reads: what Den believes when two trackers each hold part of the truth, and disagree. Every
/// rule here is a decision about the viewer's history — pick wrong and a film re-appears as unwatched, or
/// a rating from last year overwrites one from today.
@Suite("WatchSync union reads — merging trackers that disagree")
struct WatchSyncMergeTests {
    /// A tracker that returns exactly what it was handed. Async-safe by being immutable.
    private struct CannedTracker: WatchTracker {
        let id: TrackerID
        var movies: [WatchedMark] = []
        var episodes: [WatchedMark] = []
        var shows: [WatchedMark] = []
        var ratings: [RatingChange] = []
        var watchlist: [WatchlistEntry] = []

        /// Which pushes this tracker refuses, so a partial failure can be built.
        var refuses: Set<String> = []
        var watchlistComplete = true

        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func reachable() async -> Bool { !refuses.contains("reachable") }
        func pushWatched(_ marks: [WatchedMark]) async -> Bool { !refuses.contains("watched") }
        func pushUnwatched(_ items: [TrackedItem]) async -> Bool { !refuses.contains("unwatched") }
        func pushList(_ changes: [ListChange]) async -> Bool { !refuses.contains("list") }
        func pushRatings(_ changes: [RatingChange]) async -> Bool { !refuses.contains("ratings") }
        func consumeWatchlistWasComplete() async -> Bool { watchlistComplete }
        func pullWatchedMovies(since: Date?) async -> [WatchedMark] { movies }
        func pullWatchedEpisodes(since: Date?) async -> [WatchedMark] { episodes }
        func pullWatchedShows(since: Date?) async -> [WatchedMark] { shows }
        func pullRatings(since: Date?) async -> [RatingChange] { ratings }
        func pullWatchlist(since: Date?) async -> [WatchlistEntry] { watchlist }
    }

    private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }
    private func movie(_ id: Int) -> MediaIdentifier { MediaIdentifier(id, .movie) }
    private func mark(_ id: Int, _ when: TimeInterval, season: Int? = nil, episode: Int? = nil) -> WatchedMark {
        WatchedMark(item: TrackedItem(id: MediaIdentifier(id, season == nil ? .movie : .tv),
                                      season: season, episode: episode),
                    watchedAt: at(when))
    }

    /// A film watched on both services was watched ONCE — and the earliest stamp is when.
    @Test("a movie in both trackers keeps the earliest watch time")
    func test_moviesKeepEarliest() async {
        let sync = WatchSync([
            CannedTracker(id: .other, movies: [mark(550, 2_000)]),
            CannedTracker(id: .simkl, movies: [mark(550, 1_000)]),
        ])
        let out = await sync.pullWatchedMovies(since: nil)
        #expect(out.count == 1, "one film, not two")
        #expect(out.first?.watchedAt == at(1_000))
    }

    /// The epoch sentinel means "watched, time unknown" — SIMKL emits it for a show marked complete. It
    /// must never beat a real timestamp, or every date collapses to 1970.
    @Test("a real timestamp beats the 'time unknown' sentinel, whichever arrives first")
    func test_epochSentinelNeverWins() async {
        let real = mark(550, 1_700_000_000)
        let unknown = mark(550, 0)

        let sentinelFirst = WatchSync([
            CannedTracker(id: .other, movies: [unknown]),
            CannedTracker(id: .simkl, movies: [real]),
        ])
        #expect(await sentinelFirst.pullWatchedMovies(since: nil).first?.watchedAt == at(1_700_000_000))

        // …and the same when the order is reversed, so the rule isn't an accident of iteration order.
        let realFirst = WatchSync([
            CannedTracker(id: .other, movies: [real]),
            CannedTracker(id: .simkl, movies: [unknown]),
        ])
        #expect(await realFirst.pullWatchedMovies(since: nil).first?.watchedAt == at(1_700_000_000))
    }

    @Test("a mark with only the sentinel still survives — it IS watched")
    func test_sentinelOnlyIsStillWatched() async {
        let sync = WatchSync([CannedTracker(id: .simkl, movies: [mark(550, 0)])])
        #expect(await sync.pullWatchedMovies(since: nil).count == 1)
    }

    /// Episodes dedupe on show+season+episode. The same number in a different season is a different
    /// episode — collapsing them would mark a whole series watched off one viewing.
    @Test("episodes dedupe per season+episode, not per show")
    func test_episodesKeyOnCoordinates() async {
        let sync = WatchSync([
            CannedTracker(id: .other, episodes: [mark(101, 2_000, season: 1, episode: 1),
                                                 mark(101, 2_000, season: 2, episode: 1)]),
            CannedTracker(id: .simkl, episodes: [mark(101, 1_000, season: 1, episode: 1),
                                                 mark(101, 3_000, season: 1, episode: 2)]),
        ])
        let out = await sync.pullWatchedEpisodes(since: nil)
        #expect(out.count == 3, "S1E1 merges; S2E1 and S1E2 are distinct")
        let s1e1 = out.first { $0.item.season == 1 && $0.item.episode == 1 }
        #expect(s1e1?.watchedAt == at(1_000), "the shared episode keeps the earliest stamp")
    }

    /// Ratings are the opposite rule: an opinion is replaced, so the LATEST wins.
    @Test("ratings keep the most recent opinion, not the earliest")
    func test_ratingsKeepLatest() async {
        let sync = WatchSync([
            CannedTracker(id: .other, ratings: [RatingChange(id: movie(550), rating: 6, ratedAt: at(1_000))]),
            CannedTracker(id: .simkl, ratings: [RatingChange(id: movie(550), rating: 9, ratedAt: at(2_000))]),
        ])
        let out = await sync.pullRatings(since: nil)
        #expect(out.count == 1)
        #expect(out.first?.rating == 9, "the newer rating wins")

        // Reversed order must give the same answer.
        let flipped = WatchSync([
            CannedTracker(id: .other, ratings: [RatingChange(id: movie(550), rating: 9, ratedAt: at(2_000))]),
            CannedTracker(id: .simkl, ratings: [RatingChange(id: movie(550), rating: 6, ratedAt: at(1_000))]),
        ])
        #expect(await flipped.pullRatings(since: nil).first?.rating == 9)
    }

    /// A removed rating (nil) is still an opinion with a time — it must be able to win.
    @Test("a cleared rating can be the freshest opinion")
    func test_clearedRatingWins() async {
        let sync = WatchSync([
            CannedTracker(id: .other, ratings: [RatingChange(id: movie(550), rating: 8, ratedAt: at(1_000))]),
            CannedTracker(id: .simkl, ratings: [RatingChange(id: movie(550), rating: nil, ratedAt: at(2_000))]),
        ])
        #expect(await sync.pullRatings(since: nil).first?.rating == nil)
    }

    @Test("whole watched shows merge on the same earliest-known rule")
    func test_showsKeepEarliest() async {
        let sync = WatchSync([
            CannedTracker(id: .simkl, shows: [mark(101, 0, season: 1)]),          // completed, time unknown
            CannedTracker(id: .other, shows: [mark(101, 1_500, season: 1)]),
        ])
        let out = await sync.pullWatchedShows(since: nil)
        #expect(out.count == 1)
        #expect(out.first?.watchedAt == at(1_500))
    }

    @Test("no trackers, or trackers with nothing, yield nothing rather than failing")
    func test_degenerate() async {
        let none = WatchSync([any WatchTracker]())
        #expect(await none.pullWatchedMovies(since: nil).isEmpty)
        #expect(await none.pullWatchedEpisodes(since: nil).isEmpty)
        #expect(await none.pullRatings(since: nil).isEmpty)
        #expect(await none.pullWatchedShows(since: nil).isEmpty)

        let empty = WatchSync([CannedTracker(id: .other)])
        #expect(await empty.pullWatchedMovies(since: nil).isEmpty)
        #expect(await empty.pullRatings(since: nil).isEmpty)
    }

    /// Disjoint histories must UNION — the whole point of holding two services.
    @Test("titles only one tracker knows about are all kept")
    func test_unionKeepsBoth() async {
        let sync = WatchSync([
            CannedTracker(id: .other, movies: [mark(1, 1_000), mark(2, 1_000)]),
            CannedTracker(id: .simkl, movies: [mark(3, 1_000)]),
        ])
        let ids = Set(await sync.pullWatchedMovies(since: nil).map(\.item.id.id.rawValue))
        #expect(ids == [1, 2, 3])
    }
}

/// The write half: fan-out, and the per-tracker delivery accounting that decides what the outbox keeps.
/// The bug this guards against is documented in `fanOut` — one account answering 403 to every call
/// left every other tracker's write queued and re-sent forever, because delivery was all-or-nothing.
@Suite("WatchSync fan-out — per-tracker delivery")
struct WatchSyncFanOutTests {
    private struct PushTracker: WatchTracker {
        let id: TrackerID
        var accepts: Bool = true
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func reachable() async -> Bool { accepts }
        func pushWatched(_ marks: [WatchedMark]) async -> Bool { accepts }
        func pushUnwatched(_ items: [TrackedItem]) async -> Bool { accepts }
        func pushList(_ changes: [ListChange]) async -> Bool { accepts }
        func pushRatings(_ changes: [RatingChange]) async -> Bool { accepts }
    }

    private let marks = [WatchedMark(item: TrackedItem(id: MediaIdentifier(550, .movie)),
                                     watchedAt: Date(timeIntervalSince1970: 1))]
    private let items = [TrackedItem(id: MediaIdentifier(550, .movie))]
    private let listChanges = [ListChange(id: MediaIdentifier(550, .movie), added: true)]
    private let ratings = [RatingChange(id: MediaIdentifier(550, .movie), rating: 7,
                                        ratedAt: Date(timeIntervalSince1970: 1))]

    @Test("a write is delivered only when EVERY tracker took it")
    func test_allMustDeliver() async {
        let bothOK = WatchSync([PushTracker(id: .other), PushTracker(id: .simkl)])
        #expect(await bothOK.markWatched(marks))
        #expect(await bothOK.markUnwatched(items))
        #expect(await bothOK.pushList(listChanges))
        #expect(await bothOK.pushRatings(ratings))

        let oneRefuses = WatchSync([PushTracker(id: .other, accepts: false), PushTracker(id: .simkl)])
        #expect(await oneRefuses.markWatched(marks) == false)
        #expect(await oneRefuses.markUnwatched(items) == false)
        #expect(await oneRefuses.pushList(listChanges) == false)
        #expect(await oneRefuses.pushRatings(ratings) == false)
    }

    /// Empty input is delivered without touching anything — an outbox drain with no work is routine.
    @Test("an empty write is a no-op, not a failure")
    func test_emptyWrites() async {
        let sync = WatchSync([PushTracker(id: .other, accepts: false)])
        #expect(await sync.markWatched([]))
        #expect(await sync.markUnwatched([]))
        #expect(await sync.pushList([]))
        #expect(await sync.pushRatings([]))
    }

    /// This is the fix for the cross-tracker retention bug: a tracker that already holds the write is
    /// skipped, and one that refuses simply isn't added — so the others' success is not lost.
    @Test("fanOut skips what is already delivered and reports who holds it now")
    func test_fanOutSkipsAndAccumulates() async {
        let sync = WatchSync([PushTracker(id: .other, accepts: false), PushTracker(id: .simkl)])

        var asked: [TrackerID] = []
        let held = await sync.fanOut(skipping: []) { tracker in
            asked.append(tracker.id)
            return await tracker.pushWatched(self.marks)
        }
        #expect(held == [.simkl], "the refusing tracker doesn't hold it; the accepting one does")
        #expect(asked == [.other, .simkl])

        // Next drain: SIMKL already has it, so it must not be asked again.
        var reAsked: [TrackerID] = []
        let after = await sync.fanOut(skipping: held) { tracker in
            reAsked.append(tracker.id)
            return await tracker.pushWatched(self.marks)
        }
        #expect(reAsked == [.other], "only the tracker still missing it is retried")
        #expect(after == [.simkl])
    }

    @Test("reachable() is true if ANY tracker answers; reachableTrackers names them")
    func test_reachability() async {
        let mixed = WatchSync([PushTracker(id: .other, accepts: false), PushTracker(id: .simkl)])
        #expect(await mixed.reachable(), "one live tracker is enough to advance anything")
        #expect(await mixed.reachableTrackers() == [.simkl], "…but only its OWN watermark may advance")

        let none = WatchSync([PushTracker(id: .other, accepts: false)])
        #expect(await none.reachable() == false)
        #expect(await none.reachableTrackers().isEmpty)

        let empty = WatchSync([any WatchTracker]())
        #expect(await empty.reachable() == false)
        #expect(empty.isEmpty)
        #expect(empty.trackerIDs.isEmpty)
    }

    @Test("trackerIDs lists every tracker the facade fans out to")
    func test_trackerIDs() {
        #expect(WatchSync([PushTracker(id: .other), PushTracker(id: .simkl)]).trackerIDs == [.other, .simkl])
    }
}
