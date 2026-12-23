@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

/// A bulk Seen (a season or the whole series) right after Unwatch All: the series' episode reset hides every row
/// stamped at or before it, so a live mark must land after the reset, as a single-episode edit already does.
@Suite("Bulk episode marks after a reset")
struct EpisodeBulkMarkResetTests {
    private let id = MediaIdentifier(1_393, .tv)

    @Test("a season marked in the reset's own millisecond lands after it, and re-asserts a row the reset hides")
    func seasonMarkLandsAfterReset() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "0000000000000001",
                                            now: { Date(timeIntervalSince1970: 300) })
        let detail = detail()
        try await model.note(detail)
        _ = try await model.record(series: detail.asItem, season: 1, episode: 1, progress: 1,
                                   at: Date(timeIntervalSince1970: 100))
        #expect(try await model.unwatchAll(id))
        // Already watched in storage, but at the reset's millisecond, so the reset hides it.
        _ = try await model.record(series: detail.asItem, season: 1, episode: 2, progress: 1,
                                   at: Date(timeIntervalSince1970: 300))
        #expect(await model.seriesState(for: id)?.watchedCount == 0)

        #expect(try await model.markSeasonWatched(detail, season: 1))
        #expect(await model.seriesState(for: id)?.isComplete == true,
                "every episode of the season is visible past the reset, the hidden one included")
    }

    private func detail() -> MediaDetail {
        MediaDetail(identifier: id, title: "The Office", overview: "", tagline: nil, posterPath: nil,
                    backdropPath: nil, voteAverage: 8.6, releaseDate: nil, genres: [], runtime: 24,
                    status: "Ended", homepage: nil,
                    seasons: [Season(id: TMDBID(11), seasonNumber: 1, name: "Season 1", overview: "",
                                     posterPath: nil, episodeCount: 3, airDate: nil)],
                    originalLanguage: "en", lastEpisodeToAir: EpisodeCoord(season: 1, episode: 3))
    }
}
