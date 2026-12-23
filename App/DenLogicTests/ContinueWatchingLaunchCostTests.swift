import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

/// What the TV's Continue Watching projection (`WatchedProjection`) costs at the den-core boundary over a launch, at the
/// household's size: 764 series with episode state, 38 of them on the row (device log 2026-11-19, "38 shown, 726
/// dropped"). The device measured 1,811 `continue_entry` calls in the first minute; the iPhone, on the same library,
/// asks about each series once.
///
/// Each step is one thing a launch does to the projection's inputs, in the order the app does it, and is counted on
/// its own so a re-ask is pinned to the input that caused it.
@MainActor
@Suite("Continue Watching at launch asks den-core once per series")
struct ContinueWatchingLaunchCostTests {
    private static let inProgress = 38
    private static let caughtUp = 400
    private static let dismissed = 326
    private static var series: Int { inProgress + caughtUp + dismissed }
    /// Noon UTC on a Thursday: the same day in every zone a test machine is in.
    private static let today = Date(timeIntervalSince1970: 1_795_003_200)

    private static func id(_ n: Int) -> MediaIdentifier { MediaIdentifier(10_000 + n, .tv) }

    /// The household: series part-way through an episode, series watched to the last episode TMDB lists, and series
    /// taken off the row after watching.
    private static func store() throws -> EpisodeProgressStore {
        let store = EpisodeProgressStore(defaults: try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)")),
                                         now: { today })
        for n in 0..<series {
            let id = id(n)
            let resuming = n < inProgress
            let at = today.addingTimeInterval(-Double(n + 1) * 3_600)
            let item = MediaItem(identifier: id, title: "Show \(n)", overview: "", posterPath: "/p\(n).jpg",
                                 backdropPath: nil, voteAverage: 7, releaseDate: nil)
            #expect(store.record(series: id, season: 3, episode: 8, fraction: resuming ? 0.4 : 1, seriesItem: item,
                                 timeSeconds: 900, at: at))
            // Several seasons, as most series have: the layout is a dictionary, and its order is not its content.
            store.noteShape(series: id, seasons: (1...3).map {
                Season(id: TMDBID($0), seasonNumber: $0, name: "", overview: "", posterPath: nil, episodeCount: 8,
                       airDate: nil)
            }, lastAired: EpisodeCoord(season: 3, episode: 8), backdropPath: nil)
        }
        for n in (inProgress + caughtUp)..<series { store.dismiss(id(n)) }
        return store
    }

    /// den-atlas's answer for a series whose next season is two months out: off the row either way.
    private static func airing() throws -> SeriesAiring {
        try JSONDecoder().decode(SeriesAiring.self, from: Data("""
        {"source": "tvmaze", "status": "running", "service": "Netflix", "upcoming": [],
         "previous": {"season": 3, "episode": 8, "date": "2026-01-10"},
         "next": {"season": 4, "episode": 1, "date": "2027-01-20"}, "seasonPremiere": {"season": 4, "date": "2027-01-20"}}
        """.utf8))
    }

    /// Every series the TV might follow and asks den-atlas about, as `AppModel.followCandidates` and
    /// `checkNewEpisodes` work them out from the row as it stands.
    private static func candidates(_ projection: WatchedProjection, library: LibraryModel) -> [TMDBID: SeriesAiring] {
        var continuing: [FollowedSeries.RowEntry] = []
        for case .episode(let entry) in projection.lastContinueItems(mediaType: .tv) {
            continuing.append(.init(item: entry.series, episode: entry.coord, upcoming: entry.upcoming != nil))
        }
        let caughtUp = projection.caughtUpSeries.map {
            MediaItem(identifier: $0, title: "", overview: "", posterPath: nil, backdropPath: nil, voteAverage: 0,
                      releaseDate: nil)
        }
        let followed = FollowedSeries.from(watchlist: library.watchlist.map(\.displayItem), continuing: continuing,
                                           caughtUp: caughtUp, seen: library.watched.map(\.displayItem),
                                           dismissed: projection.dismissedSeries)
        let answer = try? airing()
        return Dictionary(uniqueKeysWithValues: followed.compactMap { series in answer.map { (series.id, $0) } })
    }

    @Test("a launch at household size: each series is asked about once, and each step re-asks only what it changed")
    func launch() async throws {
        let store = try Self.store()
        // A few of the caught-up series are on the Watchlist too, as some always are.
        let listed = (Self.inProgress..<(Self.inProgress + 20)).map {
            LibraryRecord(id: Self.id($0), status: .watchlist, addedAt: Self.today, title: "Show \($0)",
                          posterPath: "/p\($0).jpg", at: Self.today)
        }
        let library = LibraryModel(store: InMemoryLibraryStore(listed))
        await library.refresh()
        let projection = WatchedProjection(episodes: store, library: library)
        let tally = SyncCoreTally()
        var asked: [(step: String, calls: Int)] = []
        func count(_ step: String) {
            let total = tally.byOp["continue_entry", default: 0]
            asked.append((step, total - asked.reduce(0) { $0 + $1.calls }))
        }

        let row = await SyncCoreTally.$current.withValue(tally) { () async -> [ContinueItem] in
            // Home's row: the first projection.
            var row = await projection.continueItems()
            count("first projection")
            // The new-episode pass at launch asks den-atlas about the candidates it has before the row has
            // landed in `followCandidates`, and again once it has.
            projection.airing = Self.candidates(projection, library: library)
            row = await projection.continueItems()
            count("airing for the candidates")
            projection.airing = Self.candidates(projection, library: library)
            row = await projection.continueItems()
            count("airing again, same candidates")
            // A season layout refreshed for one series.
            store.noteShape(series: Self.id(0), seasons: (1...3).map {
                Season(id: TMDBID($0), seasonNumber: $0, name: "", overview: "", posterPath: nil, episodeCount: 8,
                       airDate: nil)
            }, lastAired: EpisodeCoord(season: 3, episode: 8), backdropPath: nil)
            row = await projection.continueItems()
            count("one layout refreshed")
            // A library write about a film: no series' input moves.
            await library.updateProgress(MediaIdentifier(65_057, .movie), to: 0.3, timeSeconds: 600)
            row = await projection.continueItems()
            count("unrelated library write")
            return row
        }

        let report = asked.map { "\($0.step) \($0.calls)" }.joined(separator: ", ")
        print("MEASURE continue_entry at launch, \(Self.series) series: \(report); total \(tally.byOp)")
        #expect(row.filter { $0.id.mediaType == .tv }.count == Self.inProgress, "the series on the row: \(row.count)")
        #expect(asked.first?.calls == Self.series, "the first projection asks about every series once: \(report)")
        // Measured before the fix: 438, every follow candidate with episode state, though den-core reads the dates
        // only for the caught-up ones. The 38 being resumed are not asked again.
        let dated = asked.first { $0.step == "airing for the candidates" }?.calls
        #expect(dated == Self.caughtUp, "the dates re-ask only the caught-up series: \(report)")
        #expect(asked.dropFirst(2).reduce(0) { $0 + $1.calls } <= 1, "after that, only what changed: \(report)")
    }
}
