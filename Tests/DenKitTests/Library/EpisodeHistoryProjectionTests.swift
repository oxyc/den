@testable import DenKit
import Testing

@Suite("Episode history projection")
struct EpisodeHistoryProjectionTests {
    @Test("Specials do not inflate watched or aired history captions")
    func specialsAreExtras() {
        let tally = EpisodeHistoryProjection.tally(
            watched: [EpisodeCoord(season: 0, episode: 1), EpisodeCoord(season: 1, episode: 1)],
            seasons: [season(0, episodes: 5), season(1, episodes: 2)],
            lastAired: EpisodeCoord(season: 1, episode: 2)
        )

        #expect(tally == EpisodeHistoryTally(
            watchedEpisodes: 1, totalEpisodes: 2, latestEpisode: EpisodeCoord(season: 1, episode: 1)
        ))
    }

    @Test("an exact watched coordinate beyond cached metadata suppresses the total")
    func exactCoordinateBeyondShape() {
        let tally = EpisodeHistoryProjection.tally(
            watched: [EpisodeCoord(season: 1, episode: 1), EpisodeCoord(season: 1, episode: 3)],
            seasons: [season(1, episodes: 3)], lastAired: EpisodeCoord(season: 1, episode: 2)
        )

        #expect(tally.watchedEpisodes == 2)
        #expect(tally.totalEpisodes == nil)
        #expect(tally.latestEpisode == EpisodeCoord(season: 1, episode: 3))
    }

    private func season(_ number: Int, episodes: Int) -> Season {
        Season(id: TMDBID(number), seasonNumber: number, name: "", overview: "", posterPath: nil,
               episodeCount: episodes, airDate: nil)
    }
}
