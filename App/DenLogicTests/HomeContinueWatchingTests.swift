import DenKit
import Foundation
import Testing
@testable import Den

/// V2-36 — Continue Watching is Home's first row and includes in-progress series (episode-aware).
@MainActor
@Suite("Home Continue Watching")
struct HomeContinueWatchingTests {
    @Test("Continue Watching is row 1 and lists an in-progress series")
    func test_home_continueWatchingFirstWithSeries() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let episodeProgress = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let seriesID = MediaIdentifier(101, .tv)
        let seriesItem = MediaItem(identifier: seriesID, title: "Mock Show", overview: "",
                                   posterPath: "/mock.jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil)
        episodeProgress.record(series: seriesID, season: 1, episode: 2, fraction: 0.5, seriesItem: seriesItem)

        let model = HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(),
                              library: library, reco: RecoPipeline([]), episodeProgress: episodeProgress)
        await model.load()

        // Continue Watching is its own row above the discovery rows (AUD-03), built from episode entries.
        #expect(model.continueItems.contains { $0.id == seriesID }, "in-progress series shown in Continue Watching")
        if case .episode(let entry) = model.continueItems.first(where: { $0.id == seriesID }) {
            #expect(entry.coord == EpisodeCoord(season: 1, episode: 2), "resumes the watched episode")
        } else {
            Issue.record("expected an episode continue item")
        }
    }

    /// A film paused an hour ago leads a series last watched two days ago, and a film from last month follows it:
    /// one order for both kinds, newest first. With series always ahead of films, a film being watched right now
    /// sat behind every started series, however old, at the far end of the row.
    @Test("Films and series share one newest-first order")
    func test_continueWatching_filmsAndSeriesInterleaveByActivity() async {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let clock = Clock(start.addingTimeInterval(-30 * 86_400))
        let library = LibraryModel(store: InMemoryLibraryStore(), now: { clock.now })
        let episodeProgress = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let item = { (id: MediaIdentifier, title: String) in
            MediaItem(identifier: id, title: title, overview: "", posterPath: "/\(id.id).jpg", backdropPath: nil,
                      voteAverage: 7, releaseDate: nil)
        }
        let oldFilm = MediaIdentifier(550, .movie)
        let series = MediaIdentifier(1399, .tv)
        let newFilm = MediaIdentifier(65057, .movie)

        await library.addToWatchlist(item(oldFilm, "Last Month's Film"))
        await library.updateProgress(oldFilm, to: 0.3, timeSeconds: 1_800)
        episodeProgress.record(series: series, season: 1, episode: 2, fraction: 0.5,
                               seriesItem: item(series, "A Series"), at: start.addingTimeInterval(-2 * 86_400))
        clock.now = start.addingTimeInterval(-3_600)
        await library.addToWatchlist(item(newFilm, "The Descendants"))
        await library.updateProgress(newFilm, to: 0.67, timeSeconds: 4_626)

        let row = await ContinueItem.list(episodeProgress: episodeProgress, library: library)
        #expect(row.map(\.id) == [newFilm, series, oldFilm])
        // The facet pages keep one kind each, in the same order.
        #expect(await ContinueItem.list(episodeProgress: episodeProgress, library: library, mediaType: .movie).map(\.id)
                == [newFilm, oldFilm])
        #expect(await ContinueItem.list(episodeProgress: episodeProgress, library: library, mediaType: .tv).map(\.id)
                == [series])
    }

    private final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }
}
