import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Watchlist layout")
struct WatchlistLayoutTests {
    @Test("episode-only completed series enters shared watched history")
    func episodeOnlyHistory() throws {
        let suite = "WatchlistLayoutTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = EpisodeProgressStore(defaults: defaults)
        let id = MediaIdentifier(42, .tv)
        let watchedAt = Date(timeIntervalSince1970: 500)
        store.noteShape(MediaDetail(
            identifier: id, title: "Episode Only", overview: "", tagline: nil, posterPath: "/42.jpg",
            backdropPath: nil, voteAverage: 8, releaseDate: nil, genres: [], runtime: nil, status: nil, homepage: nil,
            seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "", overview: "", posterPath: nil,
                             episodeCount: 2, airDate: nil)],
            originalLanguage: "en", lastEpisodeToAir: EpisodeCoord(season: 1, episode: 2)))
        let row = EpisodeRow(
            schema: TitleRow.currentSchema, title: WireTitle(type: .tv, id: 42), season: 1, episode: 2,
            progress: WireProgress(
                value: 1, at: WireStamp(t: TitleRow.milliseconds(watchedAt), c: 0, d: "tv1"), viewing: 0
            )
        )
        #expect(store.mergeFromLog(episodes: [try #require(EpisodeState(row: row))], extras: [:]))

        let history = store.historyEntries(library: [])

        #expect(history.map(\.id) == [id])
        #expect(history.first?.watchedEpisodes == 1)
        #expect(history.first?.watchedAt == watchedAt)
    }

    @Test("offers a type filter only for a mixed collection")
    func mixedTypes() {
        #expect(WatchlistLayout.hasMixedTypes([record(1, .movie), record(2, .tv)]))
        #expect(!WatchlistLayout.hasMixedTypes([record(1, .movie), record(2, .movie)]))
        #expect(!WatchlistLayout.hasMixedTypes([]))
    }

    @Test("filters by media type and resets a meaningless selection")
    func filtering() {
        let items = [record(1, .movie), record(2, .tv), record(3, .movie)]
        #expect(WatchlistLayout.filtered(items, by: .all).map(\.id.id.rawValue) == [1, 2, 3])
        #expect(WatchlistLayout.filtered(items, by: .movies).map(\.id.id.rawValue) == [1, 3])
        #expect(WatchlistLayout.filtered(items, by: .series).map(\.id.id.rawValue) == [2])

        let movies = [record(1, .movie), record(3, .movie)]
        #expect(WatchlistLayout.normalisedFilter(.series, items: movies) == .all)
        #expect(WatchlistLayout.filtered(movies, by: .series).count == 2)
    }

    @Test("the watched grid reveals a page at a time, capped at the total, and a filter change resets it")
    func pagingDepth() {
        var paging = WatchlistPaging()
        paging.revealNext(total: 100)
        paging.revealNext(total: 100)
        #expect(paging.visibleCount == WatchlistLayout.pageSize * 3)

        paging.revealNext(total: 80)
        #expect(paging.visibleCount == 80)

        paging.reset()
        #expect(paging.visibleCount == WatchlistLayout.pageSize)
    }

    @Test("asking for more when everything is shown changes nothing")
    func pagingIdleWhenAllShown() {
        var paging = WatchlistPaging()
        paging.revealNext(total: 3)
        #expect(paging.visibleCount == WatchlistLayout.pageSize, "a short list is already all shown")
    }

    @Test("the billboard is the watchlist, most recently added first")
    func billboardOrder() {
        let watchlist = [record(1, .movie), record(3, .tv), record(2, .movie)]
        let slides = WatchlistLayout.billboard(watchlist) { _ in false }
        #expect(slides.map(\.tmdbID.rawValue) == [3, 2, 1])
    }

    @Test("the billboard leaves out a series with an episode seen; a film is never left out")
    func billboardSkipsStartedSeries() {
        let watchlist = [record(1, .movie), record(2, .tv), record(3, .tv)]
        let started: Set<MediaIdentifier> = [MediaIdentifier(1, .movie), MediaIdentifier(2, .tv)]
        let slides = WatchlistLayout.billboard(watchlist) { started.contains($0) }
        #expect(slides.map(\.tmdbID.rawValue) == [3, 1])
    }

    @Test("an empty watchlist has no billboard")
    func billboardEmpty() {
        #expect(WatchlistLayout.billboard([]) { _ in false }.isEmpty)
        #expect(WatchlistLayout.billboard([record(2, .tv)]) { _ in true }.isEmpty,
                "nothing is left once its only series is under Continue Watching")
    }

    @Test("saved focus chooses a surviving neighbour")
    func savedFocusRecovery() {
        let records = [record(1, .movie), record(2, .movie), record(3, .movie)]
        #expect(WatchlistLayout.savedFocusAfterRemoving(records[0].id, from: records) == records[1].id)
        #expect(WatchlistLayout.savedFocusAfterRemoving(records[1].id, from: records) == records[2].id)
        #expect(WatchlistLayout.savedFocusAfterRemoving(records[2].id, from: records) == records[1].id)
        #expect(WatchlistLayout.savedFocusAfterRemoving(records[0].id, from: [records[0]]) == nil)
        #expect(WatchlistLayout.savedFocusAfterRemoving(records[0].id, from: [records[0], records[2]])
            == records[2].id, "the caller's permitted projection skips a restricted neighbour")

        let series = record(4, .tv)
        #expect(WatchlistLayout.savedFocusTarget(
            afterRemoving: records[0].id, source: .saved(.movie), records: [records[0], series]
        ) == series.id, "an emptied saved row hands focus to the other visible row")
    }

    @Test("saved menus use the actual record while watched menus preserve projected history")
    func menuRecordAuthority() {
        let saved = record(1, .movie)
        var actualWatched = record(2, .tv)
        actualWatched.status = Stamped(.watched, at: Date(timeIntervalSince1970: 4))
        var projected = record(2, .tv)
        projected.title = "Episode-derived history"
        projected.status = Stamped(.watched, at: Date(timeIntervalSince1970: 5))

        #expect(WatchlistLayout.menuRecord(
            saved.id, source: .saved(.movie), libraryRecord: saved, watchedRecords: []
        ) == saved)
        #expect(WatchlistLayout.menuRecord(
            saved.id, source: .saved(.tv), libraryRecord: saved, watchedRecords: []
        ) == nil)
        #expect(WatchlistLayout.menuRecord(
            projected.id, source: .watched, libraryRecord: actualWatched, watchedRecords: [projected]
        ) == projected)
        #expect(WatchlistLayout.menuRecord(
            projected.id, source: .watched, libraryRecord: nil, watchedRecords: [projected]
        ) == projected)
    }

    private func record(_ id: Int, _ type: MediaType) -> LibraryRecord {
        let date = Date(timeIntervalSince1970: TimeInterval(id))
        return LibraryRecord(id: MediaIdentifier(id, type), status: .watchlist, addedAt: date,
                             title: "Title \(id)", posterPath: "/\(id).jpg", at: date)
    }
}

@MainActor
@Suite("Watched grouping and captions")
struct WatchedCaptionTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    private let locale = Locale(identifier: "en_US")

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func watched(_ id: Int, _ at: Date?, _ type: MediaType = .movie) -> LibraryRecord {
        let added = Date(timeIntervalSince1970: 1_600_000_000)
        var record = LibraryRecord(id: MediaIdentifier(id, type), status: .watched, addedAt: added,
                                   title: "Title \(id)", posterPath: "/\(id).jpg", at: added)
        record.watchedAt = at
        record.status.at = at ?? .init(timeIntervalSince1970: 0)
        return record
    }

    private func months(_ records: [LibraryRecord]) -> [WatchedMonth] {
        WatchlistLayout.months(records, calendar: calendar, locale: locale)
    }

    @Test("a month per calendar month, newest first, across a year boundary")
    func monthsAcrossYearBoundary() {
        let groups = months([watched(1, date(2026, 1, 2)), watched(2, date(2026, 1, 1, hour: 0)),
                             watched(3, date(2025, 12, 31, hour: 23)), watched(4, date(2025, 11, 30))])
        #expect(groups.map(\.title) == ["January 2026", "December 2025", "November 2025"])
        #expect(groups.map { $0.records.map(\.id.id.rawValue) } == [[1, 2], [3], [4]])
    }

    @Test("the same month in two years is two groups")
    func sameMonthDifferentYears() {
        let groups = months([watched(1, date(2026, 3, 1)), watched(2, date(2025, 3, 1))])
        #expect(groups.map(\.id) == ["2026-03", "2025-03"])
    }

    @Test("a watch with no time goes under Earlier, after every month")
    func undatedIsEarlier() {
        let groups = months([watched(1, date(2026, 3, 1)), watched(2, nil),
                             watched(3, Date(timeIntervalSince1970: 0))])
        #expect(groups.map(\.title) == ["March 2026", "Earlier"])
        #expect(groups.last?.records.map(\.id.id.rawValue) == [2, 3])
    }

    /// Mark Unwatched takes the record out of `library.watched`; the grouping is recomputed from that list,
    /// so the card leaves its month, and a month left empty disappears rather than keeping a bare heading.
    @Test("marking a title unwatched removes it, and an emptied month goes with it")
    func unmarkRegroups() {
        let all = [watched(1, date(2026, 3, 5)), watched(2, date(2026, 2, 5)), watched(3, date(2026, 2, 1))]
        #expect(months(all).map(\.id) == ["2026-03", "2026-02"])
        #expect(months(all.filter { $0.id.id.rawValue != 1 }).map(\.id) == ["2026-02"])
        #expect(months(all.filter { $0.id.id.rawValue != 2 }).map { $0.records.count } == [1, 1])
    }

    @Test("progress counts aired episodes when known, and never invents a total")
    func progressText() {
        #expect(WatchlistLayout.progressText(seen: 4, aired: 10) == "4 of 10 episodes")
        #expect(WatchlistLayout.progressText(seen: 4, aired: nil) == "4 episodes")
        #expect(WatchlistLayout.progressText(seen: 1, aired: nil) == "1 episode")
        #expect(WatchlistLayout.progressText(seen: 3, aired: 0) == "3 episodes")
        #expect(WatchlistLayout.progressText(seen: 0, aired: 10) == nil)
    }

    @Test("a caption joins progress and the day watched; VoiceOver hears the full date")
    func captionChoice() {
        let day = date(2026, 3, 3)
        let series = WatchlistLayout.watchedCaption(progress: "4 of 10 episodes", watchedAt: day,
                                                    calendar: calendar, locale: locale)
        #expect(series?.text == "4 of 10 episodes · Mar 3")
        #expect(series?.spoken == "4 of 10 episodes, watched March 3, 2026")

        let movie = WatchlistLayout.watchedCaption(progress: nil, watchedAt: day, calendar: calendar, locale: locale)
        #expect(movie?.text == "Mar 3")

        let undated = WatchlistLayout.watchedCaption(progress: "2 episodes", watchedAt: nil,
                                                     calendar: calendar, locale: locale)
        #expect(undated?.text == "2 episodes")
        #expect(WatchlistLayout.watchedCaption(progress: nil, watchedAt: nil) == nil, "nothing known: the year")
        #expect(WatchlistLayout.watchedCaption(progress: nil, watchedAt: Date(timeIntervalSince1970: 0)) == nil)
    }

    @Test("the caption reaches the spoken poster label")
    func captionIsSpoken() {
        let caption = PosterCaption(text: "Mar 3", spoken: "watched March 3, 2026")
        let item = watched(1, nil).displayItem
        #expect(PosterCard.voiceOverLabel(item, caption: caption, score: nil).contains("watched March 3, 2026"))
    }

    @Test("VoiceOver names the rating the badge shows, and none when its source is switched off")
    func spokenRatingFollowsTheBadge() {
        let item = MediaItem(identifier: MediaIdentifier(7, .movie), title: "Rated", overview: "",
                             posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7.4, releaseDate: nil)
        let off = RatingSource.cardScore(item: item, enabled: [.imdb], cachedIMDb: nil)
        #expect(!PosterCard.voiceOverLabel(item, score: off).contains("rated"))
        let imdb = RatingSource.cardScore(item: item, enabled: Set(RatingSource.allCases), cachedIMDb: 8.1)
        #expect(PosterCard.voiceOverLabel(item, score: imdb).contains("IMDb rated 8.1"))
    }

    /// What the grid controller does with an update: `isFresh` resets its scroll and focus memory. Unmarking
    /// the newest title of a month changes the grid's first item but not its identity, and must not reset;
    /// a type-filter switch changes the identity, and must.
    @Test("unmarking a month's first title keeps the grid's focus memory; a filter switch resets it")
    func focusIdentity() {
        let month = WatchedMonth(id: "2026-03", title: "March 2026",
                                 records: [watched(1, date(2026, 3, 5)), watched(2, date(2026, 3, 4))])
        var unmarked = month
        unmarked.records.removeFirst()
        let identity = WatchlistLayout.gridIdentity(filter: .all, month: month)
        #expect(!FocusMemoryContentChange.isFresh(previousItems: month.records.map(\.id),
                                                  items: unmarked.records.map(\.id),
                                                  previousIdentity: identity,
                                                  identity: WatchlistLayout.gridIdentity(filter: .all, month: unmarked)))
        #expect(FocusMemoryContentChange.isFresh(previousItems: month.records.map(\.id),
                                                 items: month.records.map(\.id),
                                                 previousIdentity: identity,
                                                 identity: WatchlistLayout.gridIdentity(filter: .movies, month: month)))
    }

    /// Grids without an identity keep the old rule: a new first item is a new set.
    @Test("without an identity, a new first item still resets")
    func noIdentityKeepsFirstItemRule() {
        #expect(FocusMemoryContentChange.isFresh(previousItems: [1, 2], items: [2], previousIdentity: nil, identity: nil))
        #expect(!FocusMemoryContentChange.isFresh(previousItems: [1, 2], items: [1], previousIdentity: nil, identity: nil))
        #expect(!FocusMemoryContentChange.isFresh(previousItems: [1], items: [Int](), previousIdentity: nil, identity: nil))
    }

    @Test("a library change keeps the type filter and loaded depth while the collection stays mixed")
    func mutationKeepsFilterAndDepth() {
        let items = [watched(1, date(2026, 3, 5)), watched(2, date(2026, 3, 4), .tv), watched(3, date(2026, 3, 3)),
                     watched(4, date(2026, 3, 2), .tv)]
        var paging = WatchlistPaging()
        paging.revealNext(total: 100)
        paging.revealNext(total: 100)
        let depth = paging.visibleCount

        let unmarkedMovie = items.filter { $0.id.id.rawValue != 1 }
        #expect(WatchlistLayout.afterLibraryChange(.series, paging: &paging, items: unmarkedMovie) == .series)
        #expect(paging.visibleCount == depth, "unmarking one card keeps the pages already loaded")

        let noSeries = items.filter { $0.id.mediaType == .movie }
        #expect(WatchlistLayout.afterLibraryChange(.series, paging: &paging, items: noSeries) == .all)
        #expect(paging.visibleCount == WatchlistLayout.pageSize, "a filter that no longer applies starts over")
    }

    @Test("focus goes to the next card in the month, else the previous, else the neighbouring month")
    func focusAfterRemoving() {
        let march = WatchedMonth(id: "2026-03", title: "March 2026",
                                 records: [watched(1, date(2026, 3, 5)), watched(2, date(2026, 3, 4))])
        let february = WatchedMonth(id: "2026-02", title: "February 2026", records: [watched(3, date(2026, 2, 5))])
        let january = WatchedMonth(id: "2026-01", title: "January 2026",
                                   records: [watched(4, date(2026, 1, 5)), watched(5, date(2026, 1, 4))])
        let months = [march, february, january]
        func after(_ id: Int) -> Int? {
            WatchlistLayout.focusAfterRemoving(MediaIdentifier(id, .movie), from: months)?.id.rawValue
        }
        #expect(after(1) == 2, "next in the month")
        #expect(after(2) == 1, "the month's last card: the one before it")
        #expect(after(3) == 4, "a month's only card: the next month's first")
        #expect(WatchlistLayout.focusAfterRemoving(MediaIdentifier(9, .movie),
                                                   from: [march, WatchedMonth(id: "2026-02", title: "",
                                                                              records: [watched(9, nil)])])?
            .id.rawValue == 2, "the last month's only card: the previous month's last")
        #expect(WatchlistLayout.focusAfterRemoving(MediaIdentifier(3, .movie), from: [february]) == nil)
    }

    @Test("a grid pages only when a cell near its end is laid out near the viewport")
    func pagingNeedsVisibleTail() {
        #expect(!FocusMemoryPaging.reachedEnd(nearViewport: [], count: 3), "an off-screen short grid does not page")
        #expect(FocusMemoryPaging.reachedEnd(nearViewport: [0, 1, 2], count: 3), "a short grid in view does")
        #expect(!FocusMemoryPaging.reachedEnd(nearViewport: [0, 5, 10], count: 40))
        #expect(FocusMemoryPaging.reachedEnd(nearViewport: [30, 32], count: 40))
    }
}

@MainActor
@Suite("Episode tally")
struct EpisodeTallyTests {
    private let series = MediaIdentifier(77, .tv)

    private func store() -> EpisodeProgressStore {
        EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
    }

    private func mark(_ store: EpisodeProgressStore, _ season: Int, _ episode: Int, fraction: Double) {
        store.record(series: series, season: season, episode: episode, fraction: fraction,
                     at: Date(timeIntervalSince1970: 1))
    }

    /// Bare watched bits, as a tracker pull leaves them.
    private func bits(_ store: EpisodeProgressStore, _ episodes: [(season: Int, episode: Int)], of id: MediaIdentifier? = nil) {
        store.noteWatchedFromTracker(episodes.map { (id ?? series, EpisodeCoord(season: $0.season, episode: $0.episode)) })
    }

    private func noteShape(_ store: EpisodeProgressStore, lastAired: EpisodeCoord) {
        store.noteShape(series: series,
                        seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "", overview: "", posterPath: nil,
                                         episodeCount: 8, airDate: nil),
                                  Season(id: TMDBID(2), seasonNumber: 2, name: "", overview: "", posterPath: nil,
                                         episodeCount: 8, airDate: nil)],
                        lastAired: lastAired, backdropPath: nil)
    }

    /// Seen comes from two places: the watched bits, and marks played to the end whose bit was never
    /// written. A mark still in progress is not seen, and one episode in both places counts once.
    @Test("without a season layout, seen regular-season episodes from bits and finished marks are counted")
    func withoutShape() {
        let store = store()
        mark(store, 1, 2, fraction: 1)
        mark(store, 1, 3, fraction: 0.99)
        mark(store, 1, 4, fraction: 0.3)
        bits(store, [(1, 1), (1, 2), (0, 1)])
        bits(store, [(1, 1)], of: MediaIdentifier(78, .tv))
        let tally = store.episodeTally(series: series)
        #expect(tally.seen == 3, "S1E1 and S1E2 from bits, S1E3 from a finished mark; not Specials or S1E4")
        #expect(tally.aired == nil)
    }

    @Test("with a current season layout, seen episodes are counted against those aired")
    func withShape() {
        let store = store()
        noteShape(store, lastAired: EpisodeCoord(season: 2, episode: 2))
        bits(store, [(1, 1), (1, 2), (2, 1)])
        let tally = store.episodeTally(series: series)
        #expect(tally.aired == 10, "eight in season one and two aired of season two")
        #expect(tally.seen == 3)
    }

    /// The stored layout is from when S2E2 was the newest episode; S2E5 has aired since and been watched. The
    /// layout would say "3 of 10" and drop an episode the viewer saw, so no total is shown until it refreshes.
    @Test("a layout older than what was watched gives the seen count and no total")
    func staleShape() {
        let store = store()
        noteShape(store, lastAired: EpisodeCoord(season: 2, episode: 2))
        bits(store, [(1, 1), (1, 2), (1, 3), (2, 5)])
        let tally = store.episodeTally(series: series)
        #expect(tally.seen == 4)
        #expect(tally.aired == nil)
    }
}
