@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@Suite("Episode-aware library collections")
@MainActor
struct EpisodeLibraryCollectionsTests {
    @Test("episode-only progress joins title Continue Watching and sorts by activity")
    func episodeOnlyContinueWatching() async throws {
        let movie = MediaItem(
            identifier: MediaIdentifier(10, .movie), title: "Movie", overview: "",
            posterPath: "/movie.jpg", backdropPath: nil, voteAverage: 7,
            releaseDate: Date(timeIntervalSince1970: 1_000)
        )
        let movieRecord = LibraryRecord(
            id: movie.identifier, status: .inProgress, progress: 0.2, timeSeconds: 600,
            addedAt: Date(timeIntervalSince1970: 100), title: movie.title,
            posterPath: movie.posterPath, at: Date(timeIntervalSince1970: 100)
        )
        let library = LibraryModel(store: InMemoryLibraryStore([movieRecord]))
        await library.refresh()

        let episodes = try EpisodeLibraryModel(path: ":memory:", deviceID: "0000000000000001")
        try await episodes.note(seriesDetail())
        _ = try await episodes.record(
            series: seriesItem(), season: 1, episode: 2, progress: 0.4, seconds: 900,
            at: Date(timeIntervalSince1970: 200)
        )

        let collections = await EpisodeLibraryCollections.load(library: library, episodes: episodes)

        #expect(collections.continueWatching.map(\.id) == [seriesItem().identifier, movie.identifier])
        #expect(collections.continueWatching.first?.progress.value == 0.4)
        #expect(collections.continueWatching.first?.timeSeconds == 900)
        #expect(collections.continueSubtitle(for: seriesItem().identifier) == "S1 · E2")
        // What the card's long-press Play resumes: the series' episode, never a film's.
        #expect(collections.resumeEpisodes == [seriesItem().identifier: EpisodeCoord(season: 1, episode: 2)])
        #expect(collections.posterSeriesSizes[seriesItem().identifier] == .episodes(4))
    }

    @Test("episode history replaces a duplicate title row and keeps its summary")
    func episodeHistoryWins() {
        let date = Date(timeIntervalSince1970: 300)
        let title = LibraryRecord(
            id: seriesItem().identifier, status: .watched, progress: 1,
            addedAt: date, watchedAt: date, title: "Stale title", at: date
        )
        let history = EpisodeLibraryModel.HistoryEntry(
            series: seriesItem(), watchedEpisodes: 3, totalEpisodes: 8,
            latestEpisode: EpisodeCoord(season: 1, episode: 3), watchedAt: date
        )

        let collections = EpisodeLibraryCollections(titleWatched: [title], episodeHistory: [history])

        #expect(collections.watched.count == 1)
        #expect(collections.watched.first?.title == "Series")
        #expect(collections.historySubtitle(for: seriesItem().identifier) == "3 of 8 episodes seen")
    }

    @Test("history captions omit a total when exact episode state outruns cached metadata")
    func staleShapeCaption() async throws {
        let episodes = try EpisodeLibraryModel(path: ":memory:", deviceID: "0000000000000001")
        try await episodes.note(seriesDetail())
        _ = try await episodes.record(
            series: seriesItem(), season: 1, episode: 5, progress: 1, seconds: nil,
            at: Date(timeIntervalSince1970: 400)
        )

        let history = await episodes.history(library: [])
        let collections = EpisodeLibraryCollections(titleWatched: [], episodeHistory: history)

        #expect(history.first?.watchedEpisodes == 1)
        #expect(history.first?.totalEpisodes == nil)
        #expect(collections.historySubtitle(for: seriesItem().identifier) == "1 episodes seen")
    }

    private func seriesItem() -> MediaItem {
        MediaItem(
            identifier: MediaIdentifier(20, .tv), title: "Series", overview: "Overview",
            posterPath: "/series.jpg", backdropPath: nil, voteAverage: 8,
            releaseDate: Date(timeIntervalSince1970: 2_000)
        )
    }

    private func seriesDetail() -> MediaDetail {
        MediaDetail(
            identifier: seriesItem().identifier, title: "Series", overview: "Overview", tagline: nil,
            posterPath: "/series.jpg", backdropPath: nil, voteAverage: 8,
            releaseDate: Date(timeIntervalSince1970: 2_000), genres: [], runtime: 24,
            status: "Returning", homepage: nil,
            seasons: [
                Season(
                    id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "",
                    posterPath: nil, episodeCount: 4, airDate: nil
                ),
            ],
            lastEpisodeToAir: EpisodeCoord(season: 1, episode: 4)
        )
    }
}
