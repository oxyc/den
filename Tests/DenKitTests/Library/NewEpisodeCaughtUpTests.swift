import Foundation
import Synchronization
import Testing
@testable import DenKit

/// "New episode" only for a viewer caught up to it (den-core `new_episodes`, through `NewEpisodePolicy.decide`), and
/// as the episode that plays: the viewer's Continue Watching entry, the newest episode itself week to week, S2E1 for
/// a season out at once.
@Suite("New episode, caught up")
struct NewEpisodeCaughtUpTests {
    private let dexter = TMDBID(259909)
    private let helsinki = TimeZone(identifier: "Europe/Helsinki")!

    private func day(_ string: String) -> Date { TMDBDate.parse(string)! }
    private func at(_ season: Int, _ episode: Int) -> EpisodeCoord { EpisodeCoord(season: season, episode: episode) }
    private func morning(_ day: String) -> Date { ISO8601DateFormatter().date(from: "\(day)T07:00:00Z")! }

    /// Dexter: Resurrection weekly, as atlas answers it: S2E1 out 30 Oct, S2E2 on 6 Nov, the season's premiere 30 Oct.
    private var weekly: SeriesAiring {
        SeriesAiring(status: .running, service: "Paramount+",
                     next: .init(season: 2, episode: 2, date: day("2026-11-06")),
                     previous: .init(season: 2, episode: 1, date: day("2026-10-30")),
                     seasonPremiere: .init(season: 2, date: day("2026-10-30")))
    }

    /// All of season 2 released on 30 Oct.
    private var drop: SeriesAiring {
        SeriesAiring(status: .running, service: "Netflix", next: nil,
                     previous: .init(season: 2, episode: 10, name: "Finale", date: day("2026-10-30")),
                     seasonPremiere: .init(season: 2, date: day("2026-10-30")))
    }

    private final class Calls: Sendable {
        private let value = Mutex<[String]>([])
        func record(_ call: String) { value.withLock { $0.append(call) } }
        var all: [String] { value.withLock { $0 } }
    }

    private final class Clock: Sendable {
        private let value = Mutex(ISO8601DateFormatter().date(from: "2026-10-31T07:00:00Z")!)
        var now: Date { value.withLock { $0 } }
        func advance(_ seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    private func monitor(suite: String, clock: Clock = Clock()) -> NewEpisodeMonitor {
        NewEpisodeMonitor(suiteName: suite, scope: "owner", now: { clock.now })
    }

    private func freshSuite() -> String {
        let name = "den.tests.newEpisodes.\(UUID().uuidString)"
        UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        return name
    }

    /// Dexter's new episode for a viewer whose row entry is `entry` (none: only on the Watchlist), on `now`'s day.
    private func news(_ entry: EpisodeCoord?, _ airing: SeriesAiring, now: Date,
                      progress: NewEpisodePolicy.Progress? = nil) -> [NewEpisodePolicy.New] {
        let standing: FollowedSeries.Standing = entry.map { .onRow($0, upcoming: false) } ?? .watchlist
        let series = [FollowedSeries(id: dexter, title: "Dexter: Resurrection", standing: standing)]
        return NewEpisodePolicy.decide(series, entries: entry.map { [dexter: $0] } ?? [:], airing: [dexter: airing],
                                       progress: progress.map { [dexter: $0] } ?? [:], now: now,
                                       timeZone: helsinki)?.new ?? []
    }

    @Test("a new episode is new only to a viewer caught up to it: weekly on the episode itself, or a season out at once")
    func test_caughtUp() {
        let saturday = morning("2026-10-31"), friday = morning("2026-11-06")
        #expect(news(at(2, 1), weekly, now: saturday).map(\.coord) == [at(2, 1)], "season 1 finished: on the premiere")
        #expect(news(at(2, 2), weekly, now: friday).map(\.coord) == [at(2, 2)], "S2E1 watched: on S2E2")
        #expect(news(at(2, 1), weekly, now: friday).isEmpty, "S2E1 came out a week before S2E2 and is unwatched")
        #expect(news(at(1, 2), weekly, now: saturday).isEmpty, "season 1 unfinished")
        #expect(news(nil, weekly, now: saturday).isEmpty, "not on the row")

        #expect(news(at(2, 1), drop, now: saturday).map(\.released) == [at(2, 10)],
                "season 1 finished: S2 came out at once")
        #expect(news(at(2, 4), drop, now: saturday).map(\.coord) == [at(2, 4)], "part way into the dropped season")
        #expect(news(at(1, 9), drop, now: saturday).isEmpty, "season 1 unfinished")

        // Weekly, behind: on S4E2 when S4E5 comes out, the season having premiered a month earlier.
        let behind = SeriesAiring(status: .running, service: nil, next: nil,
                                  previous: .init(season: 4, episode: 5, date: day("2026-10-30")),
                                  seasonPremiere: .init(season: 4, date: day("2026-10-02")))
        #expect(news(at(4, 2), behind, now: saturday).isEmpty)
        // Grey's Anatomy, left at S10E3 while S22E5 comes out.
        let greys = SeriesAiring(status: .running, service: "ABC", next: nil,
                                 previous: .init(season: 22, episode: 5, date: day("2026-10-30")),
                                 seasonPremiere: .init(season: 22, date: day("2026-10-02")))
        #expect(news(at(10, 3), greys, now: saturday).isEmpty)
    }

    @Test("new for 7 days, the day it came out included; started past the resume floor, or watched, it is not new")
    func test_freshAndStarted() {
        #expect(news(at(2, 1), weekly, now: morning("2026-11-05")).map(\.coord) == [at(2, 1)], "day 6")
        // On 6 Nov S2E2 is out too, so a viewer still on S2E1 is behind; with no S2E2 dated, S2E1 is new a week on.
        let once = SeriesAiring(status: .running, service: nil, next: nil,
                                previous: .init(season: 2, episode: 1, date: day("2026-10-30")))
        #expect(news(at(2, 1), once, now: morning("2026-11-06")).map(\.coord) == [at(2, 1)], "day 7")
        #expect(news(at(2, 1), once, now: morning("2026-11-07")).isEmpty, "day 8: an episode not watched, not news")

        let saturday = morning("2026-10-31")
        #expect(news(at(2, 1), weekly, now: saturday, progress: .init(fraction: 0.02, watched: false)).count == 1,
                "a two-second peek is not a start")
        #expect(news(at(2, 1), weekly, now: saturday, progress: .init(fraction: 0.03, watched: false)).isEmpty)
        #expect(news(at(2, 1), weekly, now: saturday, progress: .init(fraction: 0, watched: true)).isEmpty)
    }

    private func item(_ id: Int, _ title: String = "") -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .tv), title: title, overview: "", posterPath: nil, backdropPath: nil,
                  voteAverage: 0, releaseDate: nil)
    }

    @Test("following: the Watchlist, and series caught up on — never one sampled once or seasons behind")
    func test_following() {
        let greys = 1416, weeklyBehind = 2, dropped = 3, finished = 4, listed = 5, waiting = 6, dismissed = 7
        let candidates = FollowedSeries.from(
            watchlist: [item(listed), item(dismissed)],
            continuing: [
                .init(item: item(dexter.rawValue), episode: at(2, 1), upcoming: false), // S1 finished, S2E1 just out
                .init(item: item(greys), episode: at(10, 3), upcoming: false),          // left seasons back
                .init(item: item(weeklyBehind), episode: at(4, 2), upcoming: false),    // on S4E2 when S4E5 is out
                .init(item: item(dropped), episode: at(2, 1), upcoming: false),         // all of S2 out at once
                .init(item: item(waiting), episode: at(2, 2), upcoming: true),          // waiting for S2E2
            ],
            caughtUp: [item(finished)], dismissed: [MediaIdentifier(dismissed, .tv)])
        #expect(!candidates.contains { $0.id == TMDBID(dismissed) }, "taken off: not followed, Watchlist or not")
        let behind = SeriesAiring(status: .running, service: nil, next: nil,
                                  previous: .init(season: 4, episode: 5, date: day("2026-10-30")),
                                  seasonPremiere: .init(season: 4, date: day("2026-10-02")))
        let greysAiring = SeriesAiring(status: .running, service: nil, next: nil,
                                       previous: .init(season: 22, episode: 5, date: day("2026-10-30")),
                                       seasonPremiere: .init(season: 22, date: day("2026-10-02")))
        let airing: [TMDBID: SeriesAiring] = [dexter: weekly, TMDBID(greys): greysAiring,
                                              TMDBID(weeklyBehind): behind, TMDBID(dropped): drop]
        let decision = NewEpisodePolicy.decide(candidates, airing: airing, now: morning("2026-10-31"),
                                               timeZone: helsinki)
        let followed = Set((decision?.followed ?? []).map(\.id.rawValue))
        #expect(followed == [dexter.rawValue, dropped, finished, listed, waiting])
    }

    @Test("marked Seen as a whole: followed for a new season, unless the row says behind or it was removed")
    func test_seenAsAWhole() {
        let breakingBad = 1396, greys = 1416, removed = 8
        let candidates = FollowedSeries.from(
            watchlist: [],
            continuing: [.init(item: item(greys), episode: at(10, 3), upcoming: false)], // Seen, yet left seasons back
            caughtUp: [], seen: [item(breakingBad), item(greys), item(removed)],
            dismissed: [MediaIdentifier(removed, .tv)])
        #expect(candidates.map(\.id.rawValue) == [greys, breakingBad], "each once, the row's standing first")
        let premiere = SeriesAiring(status: .running, service: "AMC",
                                    next: .init(season: 6, episode: 1, date: day("2026-11-20")),
                                    previous: .init(season: 5, episode: 16, date: day("2013-09-29")),
                                    seasonPremiere: .init(season: 6, date: day("2026-11-20")))
        let greysAiring = SeriesAiring(status: .running, service: nil, next: nil,
                                       previous: .init(season: 22, episode: 5, date: day("2026-10-30")),
                                       seasonPremiere: .init(season: 22, date: day("2026-10-02")))
        let decision = NewEpisodePolicy.decide(
            candidates, airing: [TMDBID(breakingBad): premiere, TMDBID(greys): greysAiring],
            now: day("2026-11-03"), timeZone: helsinki)
        #expect(decision?.followed.map(\.id.rawValue) == [breakingBad])
        #expect(decision?.comingUp.map(\.series.rawValue) == [breakingBad], "its new season is coming up")
        #expect(decision?.comingUp.map(\.isPremiere) == [true])
    }

    @Test("Coming up: one card per series within 30 days, today included, soonest first, then by TMDB id")
    func test_comingUp() {
        let now = ISO8601DateFormatter().date(from: "2026-10-31T10:00:00Z")!
        func premiere(_ season: Int, _ date: String) -> SeriesAiring {
            SeriesAiring(status: .running, service: nil, next: nil, previous: nil,
                         seasonPremiere: .init(season: season, date: day(date)))
        }
        let airing: [TMDBID: SeriesAiring] = [
            dexter: weekly,                         // S2E1 out yesterday; S2E2 Friday
            TMDBID(9): premiere(3, "2026-11-20"),
            TMDBID(8): premiere(2, "2026-11-20"),   // the same day as 9: the lower id first
            TMDBID(11): premiere(5, "2026-11-30"),  // day 30, the window's last
            TMDBID(12): premiere(5, "2026-12-01"),  // day 31
            TMDBID(13): premiere(4, "2026-10-31"),  // today
        ]
        let row = NewEpisodePolicy.comingUp(airing, now: now, timeZone: helsinki)
        #expect(row.map(\.series.rawValue) == [13, dexter.rawValue, 8, 9, 11])
        #expect(row.map(\.isPremiere) == [true, false, true, true, true])
        #expect(row[1].coord == at(2, 2))
    }

    @Test("Coming up row: every followed series is named by the lookup, and one it cannot name is left out")
    func test_comingUpRow() {
        let now = ISO8601DateFormatter().date(from: "2026-10-31T10:00:00Z")!
        let premiere = SeriesAiring(status: .running, service: nil, next: nil, previous: nil,
                                    seasonPremiere: .init(season: 3, date: day("2026-11-20")))
        let airing: [TMDBID: SeriesAiring] = [dexter: weekly, TMDBID(9): premiere, TMDBID(10): premiere]
        // 9 is caught up with no title record: the lookup names it from the episode store's display.
        let named = [dexter.rawValue: item(dexter.rawValue, "Dexter"), 9: item(9, "Caught up")]
        let row = NewEpisodePolicy.comingUpRow(airing, now: now, timeZone: helsinki) {
            named[$0.id.rawValue]
        }
        #expect(row.map(\.item.title) == ["Dexter", "Caught up"], "10 has no name; soonest first")
        #expect(row.map(\.release.isPremiere) == [false, true])
        #expect(row.map(\.release.coord) == [at(2, 2), at(3, 1)])
    }

    @Test("a series the viewer is behind on is never searched or marked new, and a mark goes once they are behind")
    func test_behindNeverNew() async {
        let suite = freshSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let clock = Clock()
        let monitor = monitor(suite: suite, clock: clock)
        let searches = Calls()
        let search: @Sendable (TMDBID, EpisodeCoord) async -> Bool = { _, _ in searches.record("x"); return true }
        _ = await monitor.check(news(at(1, 2), weekly, now: clock.now), search: search)
        _ = await monitor.check(news(nil, weekly, now: clock.now), search: search)
        #expect(searches.all.isEmpty)
        #expect(await monitor.current().isEmpty)

        _ = await monitor.check(news(at(2, 1), weekly, now: clock.now), search: search)
        #expect(await monitor.current().map(\.code) == ["S2E1"])
        _ = await monitor.check(news(at(1, 2), weekly, now: clock.now), search: search)
        #expect(await monitor.current().isEmpty, "rewatching season 1: S2E1 is not new any more")
    }

    @Test("before the episode store opens a pass keeps every mark and starts no wait; the first one after decides")
    func test_coldStart() async {
        let (suite, otherSuite) = (freshSuite(), freshSuite())
        defer { for name in [suite, otherSuite] { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) } }
        let searches = Calls()
        let search: @Sendable (TMDBID, EpisodeCoord) async -> Bool = { _, _ in searches.record("x"); return true }

        // S2E1 found last time; the app relaunches and its first pass runs before the store is open.
        let clock = Clock()
        let caughtUp = news(at(2, 1), weekly, now: clock.now)
        let found = monitor(suite: suite, clock: clock)
        _ = await found.check(caughtUp, search: search)
        clock.advance(60)
        let relaunched = monitor(suite: suite, clock: clock)
        _ = await relaunched.check(nil, search: search)
        #expect(await relaunched.current().map(\.code) == ["S2E1"], "an unopened store says no one is behind")
        clock.advance(60)
        _ = await relaunched.check(caughtUp, search: search)
        #expect(await relaunched.current().map(\.code) == ["S2E1"])
        #expect(searches.all.count == 1, "found is found: not searched again")

        // Never searched: a pass before the store opens neither searches nor starts the 30-minute wait.
        let fresh = monitor(suite: otherSuite, clock: clock)
        _ = await fresh.check(nil, search: search)
        #expect(searches.all.count == 1)
        clock.advance(60)
        _ = await fresh.check(caughtUp, search: search)
        #expect(searches.all.count == 2, "searched as soon as the store is open")
        #expect(await fresh.current().map(\.code) == ["S2E1"])
    }

    @Test("a season out at once is new as the episode the viewer plays next, never its finale")
    func test_dropPlaysTheEntry() async {
        let suite = freshSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let clock = Clock()
        let monitor = monitor(suite: suite, clock: clock)
        let searches = Calls()
        let search: @Sendable (TMDBID, EpisodeCoord) async -> Bool = { _, coord in
            searches.record("S\(coord.season)E\(coord.episode)")
            return true
        }
        let found = await monitor.check(news(at(2, 1), drop, now: clock.now), search: search)
        #expect(searches.all == ["S2E1"], "the sources asked for are the episode that plays")
        #expect(found.map(\.code) == ["S2E1"])
        #expect(found.first?.released == at(2, 10))
        #expect(found.first?.name == nil, "the finale's name is not S2E1's")
        #expect(found.first?.service == "Netflix")

        // S2E1 watched: the row offers S2E2, and the S2E1 mark goes; S2E2 is new in its place.
        _ = await monitor.check(news(at(2, 2), drop, now: clock.now), search: search)
        #expect(await monitor.current().map(\.code) == ["S2E2"])
    }
}
