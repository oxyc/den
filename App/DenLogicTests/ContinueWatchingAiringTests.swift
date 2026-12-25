import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

/// A caught-up series on the TV's Continue Watching row while its next episode is due (den-core `continue_entry`'s
/// `upcoming`), through the off-main projection the row is drawn from.
///
/// Dexter: Resurrection on Saturday 31 October 2026: S2E1, the only aired episode of season 2, was finished yesterday;
/// den-atlas dates S2E2 Friday 6 November.
@MainActor
@Suite("Continue Watching waits for a series' next episode")
struct ContinueWatchingAiringTests {
    private static let dexter = MediaIdentifier(259_909, .tv)
    private static let other = MediaIdentifier(1_399, .tv)
    /// Noon UTC: the 31st in every zone a test machine is in.
    private static let saturday = Date(timeIntervalSince1970: 1_793_448_000)

    private static func store() throws -> EpisodeProgressStore {
        let store = EpisodeProgressStore(defaults: try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)")),
                                         now: { saturday })
        let yesterday = saturday.addingTimeInterval(-86_400)
        let dexterItem = MediaItem(identifier: dexter, title: "Dexter: Resurrection", overview: "", posterPath: "/d.jpg",
                                   backdropPath: nil, voteAverage: 8, releaseDate: nil)
        let otherItem = MediaItem(identifier: other, title: "Other", overview: "", posterPath: "/o.jpg",
                                  backdropPath: nil, voteAverage: 7, releaseDate: nil)
        store.record(series: dexter, season: 2, episode: 1, fraction: 1, seriesItem: dexterItem, timeSeconds: 3_000,
                     at: yesterday)
        // A series part-way through, watched three days ago: behind Dexter in the row's order.
        store.record(series: other, season: 1, episode: 3, fraction: 0.4, seriesItem: otherItem, timeSeconds: 900,
                     at: saturday.addingTimeInterval(-3 * 86_400))
        store.noteShape(series: dexter, seasons: [season(1, 10), season(2, 10)],
                        lastAired: EpisodeCoord(season: 2, episode: 1), backdropPath: nil)
        store.noteShape(series: other, seasons: [season(1, 8)], lastAired: EpisodeCoord(season: 1, episode: 8),
                        backdropPath: nil)
        return store
    }

    private static func season(_ number: Int, _ episodes: Int) -> Season {
        Season(id: TMDBID(number), seasonNumber: number, name: "Season \(number)", overview: "", posterPath: nil,
               episodeCount: episodes, airDate: nil)
    }

    private static func airing(next date: String, status: String = "running") throws -> SeriesAiring {
        let json = """
        {"source": "tvmaze", "status": "\(status)", "service": "Paramount+",
         "previous": {"season": 2, "episode": 1, "date": "2026-10-30"},
         "next": {"season": 2, "episode": 2, "date": "\(date)"}, "upcoming": []}
        """
        return try JSONDecoder().decode(SeriesAiring.self, from: Data(json.utf8))
    }

    private static func row(_ airing: [TMDBID: SeriesAiring]) async throws -> [EpisodeProgressStore.Entry] {
        let library = LibraryModel(store: InMemoryLibraryStore([]))
        await library.refresh()
        let projection = WatchedProjection(episodes: try store(), library: library)
        projection.start()
        projection.airing = airing
        var entries: [EpisodeProgressStore.Entry] = []
        for case .episode(let entry) in await projection.continueItems(mediaType: .tv) { entries.append(entry) }
        return entries
    }

    @Test("caught up, the next episode out in 6 days: Dexter leads the row with S2E2, \"Out Fri 6 Nov\"")
    func keptWhileTheNextEpisodeIsDue() async throws {
        let row = try await Self.row([TMDBID(Self.dexter.id.rawValue): try Self.airing(next: "2026-11-06")])
        #expect(row.map(\.id) == [Self.dexter, Self.other], "ordered by when each was last watched")
        let dexter = try #require(row.first)
        #expect(dexter.coord == EpisodeCoord(season: 2, episode: 2))
        #expect(dexter.fraction == 0)
        let notice = try #require(dexter.upcoming)
        #expect(notice.text(locale: Locale(identifier: "en_GB")) == "Out Fri 6 Nov")
        #expect(row.last?.upcoming == nil)
    }

    @Test("the title page is offered nothing to play for the waiting series")
    func titlePageHasNothingToPlay() async throws {
        let library = LibraryModel(store: InMemoryLibraryStore([]))
        await library.refresh()
        let projection = WatchedProjection(episodes: try Self.store(), library: library)
        projection.start()
        projection.airing = [TMDBID(Self.dexter.id.rawValue): try Self.airing(next: "2026-11-06")]
        _ = await projection.continueItems()
        #expect(projection.continueEntry(Self.dexter) == nil)
        #expect(projection.continueEntry(Self.other)?.coord == EpisodeCoord(season: 1, episode: 3))
    }

    @Test("following: a caught-up series off the row is followed, one part way and with no dates is not")
    func followingFromTheProjection() async throws {
        let library = LibraryModel(store: InMemoryLibraryStore([]))
        await library.refresh()
        let store = try Self.store()
        let projection = WatchedProjection(episodes: store, library: library)
        projection.start()
        let airing = [TMDBID(Self.dexter.id.rawValue): try Self.airing(next: "2026-11-20")]
        projection.airing = airing
        var continuing: [FollowedSeries.RowEntry] = []
        for case .episode(let entry) in await projection.continueItems(mediaType: .tv) {
            continuing.append(.init(item: entry.series, episode: entry.coord, upcoming: entry.upcoming != nil))
        }
        // Dexter waits 20 days out, off the row: watched up to its newest episode.
        #expect(projection.caughtUpSeries == [Self.dexter])
        #expect(projection.caughtUpItems[Self.dexter]?.title == "Dexter: Resurrection",
                "named from the episode store: the library holds no record of it, as Coming Up needs")
        #expect(projection.dismissedSeries.isEmpty)
        let dexter = MediaItem(identifier: Self.dexter, title: "Dexter: Resurrection", overview: "", posterPath: nil,
                               backdropPath: nil, voteAverage: 0, releaseDate: nil)
        let candidates = FollowedSeries.from(watchlist: [], continuing: continuing, caughtUp: [dexter],
                                             dismissed: projection.dismissedSeries)
        #expect(NewEpisodePolicy.decide(candidates, airing: airing, now: Self.saturday)?.followed.map(\.id)
            == [TMDBID(Self.dexter.id.rawValue)])

        // Taken off: dismissed, and not caught up any more (den-core answers "dismissed" first).
        store.dismiss(Self.dexter)
        _ = await projection.continueItems()
        #expect(projection.dismissedSeries == [Self.dexter])
        #expect(projection.caughtUpSeries.isEmpty)

        // Watched again after that: neither.
        store.record(series: Self.dexter, season: 2, episode: 1, fraction: 1, timeSeconds: 3_010,
                     at: Self.saturday.addingTimeInterval(3_600))
        _ = await projection.continueItems()
        #expect(projection.dismissedSeries.isEmpty)
        #expect(projection.caughtUpSeries == [Self.dexter])
    }

    @Test("following: a series marked Seen as a whole is followed for its new season until it is taken off")
    func followingASeenSeries() async throws {
        let breakingBad = MediaIdentifier(1_396, .tv)
        let t = Self.saturday.addingTimeInterval(-30 * 86_400)
        let library = LibraryModel(store: InMemoryLibraryStore([
            LibraryRecord(id: breakingBad, status: .watched, addedAt: t, title: "Breaking Bad",
                          posterPath: "/b.jpg", at: t),
        ]))
        await library.refresh()
        let store = try Self.store()
        let projection = WatchedProjection(episodes: store, library: library)
        projection.start()
        let premiere = try JSONDecoder().decode(SeriesAiring.self, from: Data("""
        {"source": "tvmaze", "status": "running", "service": "AMC", "upcoming": [],
         "previous": {"season": 5, "episode": 16, "date": "2013-09-29"},
         "next": {"season": 6, "episode": 1, "date": "2026-11-20"}, "seasonPremiere": {"season": 6, "date": "2026-11-20"}}
        """.utf8))
        let airing = [TMDBID(breakingBad.id.rawValue): premiere]
        _ = await projection.continueItems()
        func followed() -> [TMDBID] {
            let candidates = FollowedSeries.from(watchlist: [], continuing: [], caughtUp: [],
                                                 seen: library.watched.map(\.displayItem),
                                                 dismissed: projection.dismissedSeries)
            return NewEpisodePolicy.decide(candidates, airing: airing, now: Self.saturday)?.followed.map(\.id) ?? []
        }
        #expect(followed() == [TMDBID(breakingBad.id.rawValue)], "Seen, no episode marked: caught up")

        // Remove on Coming up: no mark to weigh the dismissal against, so it holds.
        store.dismiss(breakingBad)
        _ = await projection.continueItems()
        #expect(projection.dismissedSeries.contains(breakingBad))
        #expect(followed().isEmpty)
    }

    @Test("20 days out, ended, or no airing answer: the caught-up series stays off the row")
    func droppedOtherwise() async throws {
        let id = TMDBID(Self.dexter.id.rawValue)
        #expect(try await Self.row([id: try Self.airing(next: "2026-11-20")]).map(\.id) == [Self.other])
        #expect(try await Self.row([id: try Self.airing(next: "2026-11-06", status: "ended")]).map(\.id) == [Self.other])
        #expect(try await Self.row([:]).map(\.id) == [Self.other])
    }

    @Test("Coming Up captions lead with the date and stay compact while keeping descriptive VoiceOver text")
    func comingUpCaptionIsDateFirstAndCompact() throws {
        let locale = Locale(identifier: "en_US")
        let otherID = TMDBID(Self.other.id.rawValue)
        let dexterID = TMDBID(Self.dexter.id.rawValue)
        let premiere = try JSONDecoder().decode(SeriesAiring.self, from: Data("""
        {"source": "tvmaze", "status": "running", "service": "AMC", "upcoming": [],
         "previous": {"season": 2, "episode": 10, "date": "2026-09-01"},
         "next": {"season": 3, "episode": 1, "date": "2026-11-20"},
         "seasonPremiere": {"season": 3, "date": "2026-11-20"}}
        """.utf8))
        let airing: [TMDBID: SeriesAiring] = [
            dexterID: try Self.airing(next: "2026-11-06"),
            otherID: premiere,
        ]
        let items: [MediaIdentifier: MediaItem] = [
            Self.dexter: MediaItem(identifier: Self.dexter, title: "Dexter: Resurrection", overview: "",
                                   posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil),
            Self.other: MediaItem(identifier: Self.other, title: "Other Show", overview: "",
                                  posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil),
        ]
        let entries = NewEpisodePolicy.comingUpRow(airing, now: Self.saturday, timeZone: .gmt) { items[$0] }
        let episode = try #require(entries.first { $0.item.identifier == Self.dexter })
        let seasonPremiere = try #require(entries.first { $0.item.identifier == Self.other })

        let epDay = ReleaseNotice.day(episode.release.date, locale: locale)
        let premDay = ReleaseNotice.day(seasonPremiere.release.date, locale: locale)
        #expect(episode.caption(locale: locale) == epDay)
        #expect(episode.spokenCaption(locale: locale) == "New episode · \(epDay)")
        #expect(seasonPremiere.caption(locale: locale) == "\(premDay) · S3")
        #expect(seasonPremiere.spokenCaption(locale: locale) == "Season 3 · \(premDay)")
    }
}
