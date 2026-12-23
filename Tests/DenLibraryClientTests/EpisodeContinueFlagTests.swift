@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@Suite("Continue Watching reads timeless watched episodes")
struct EpisodeContinueFlagTests {
    private let id = MediaIdentifier(1_393, .tv)

    /// A tracker pull leaves watched episodes stamped at the epoch. Read as ordinary rows they lost to any timed
    /// finish, so the row offered an episode the viewer had already watched.
    @Test("episodes watched with no time carry the series past the last timed finish")
    func timelessWatchedEpisodesAdvanceTheRow() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "0000000000000001")
        try await model.note(detail())
        _ = try await model.record(series: item(), season: 1, episode: 2, progress: 1,
                                   at: Date(timeIntervalSince1970: 100))
        let timeless = [3, 4].map {
            EpisodeState(series: id, season: 1, episode: $0, progress: 1, progressAt: Date(timeIntervalSince1970: 0))
        }
        #expect(await model.merge(episodes: timeless, extras: [:]))

        let entry = await model.continueEntry(for: id, library: [])
        #expect(entry?.target == ContinueTarget(episode: EpisodeCoord(season: 1, episode: 5), resumeFraction: 0,
                                                kind: .next))
    }

    /// Season 1 watched by a tracker pull, then episode 1 started again: the flag sitting ahead of the rewatch must
    /// not send the row on to season 2. The rewatch is the second viewing of that episode, which the policy reads.
    @Test("a part-watched rewatch resumes though a timeless watched flag sits ahead of it")
    func rewatchResumesBeforeTimelessFlag() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "0000000000000001")
        try await model.note(detail(seasons: 2))
        let timeless = (1...6).map {
            EpisodeState(series: id, season: 1, episode: $0, progress: 1, progressAt: Date(timeIntervalSince1970: 0))
        }
        #expect(await model.merge(episodes: timeless, extras: [:]))
        _ = try await model.record(series: item(), season: 1, episode: 1, progress: 0.5,
                                   at: Date(timeIntervalSince1970: 100))

        let rows = try #require(await model.seriesRecords(for: [id])[id]).rows
        let rewatched = try #require(rows.first { $0.season == 1 && $0.episode == 1 })
        #expect(rewatched.progress.value == 0.5 && rewatched.progress.viewing == 1)

        let entry = await model.continueEntry(for: id, library: [])
        #expect(entry?.target == ContinueTarget(episode: EpisodeCoord(season: 1, episode: 1), resumeFraction: 0.5,
                                                kind: .resume))
    }

    private func item() -> MediaItem {
        MediaItem(identifier: id, title: "The Office", overview: "A workplace comedy.",
                  posterPath: "/office.jpg", backdropPath: "/office-wide.jpg", voteAverage: 8.6,
                  releaseDate: Date(timeIntervalSince1970: 1_104_537_600), originalLanguage: "en")
    }

    private func detail(seasons count: Int = 1) -> MediaDetail {
        MediaDetail(identifier: id, title: "The Office", overview: "A workplace comedy.", tagline: nil,
                    posterPath: "/office.jpg", backdropPath: "/office-wide.jpg", voteAverage: 8.6,
                    releaseDate: Date(timeIntervalSince1970: 1_104_537_600), genres: [], runtime: 24,
                    status: "Ended", homepage: nil,
                    seasons: (1...count).map {
                        Season(id: TMDBID(10 + $0), seasonNumber: $0, name: "Season \($0)", overview: "",
                               posterPath: nil, episodeCount: 6, airDate: nil)
                    },
                    originalLanguage: "en", lastEpisodeToAir: EpisodeCoord(season: count, episode: 6))
    }
}
