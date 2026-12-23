@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@Suite("Episode history builder")
struct EpisodeHistoryBuilderTests {
    private let series = MediaIdentifier(7, .tv)

    private func item(_ id: MediaIdentifier) -> MediaItem {
        MediaItem(identifier: id, title: "Series \(id.id.rawValue)", overview: "", posterPath: nil,
                  backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    private func seen(_ id: MediaIdentifier, _ season: Int, _ episode: Int, _ at: TimeInterval?) -> SeenEpisode {
        SeenEpisode(series: id, coord: EpisodeCoord(season: season, episode: episode),
                    at: at.map(Date.init(timeIntervalSince1970:)))
    }

    private func entries(_ seen: [SeenEpisode], library: [LibraryRecord] = [],
                         layout: (seasons: [Season], lastAired: EpisodeCoord?)? = nil) -> [EpisodeHistoryEntry] {
        EpisodeHistoryBuilder.entries(seen: seen, library: library, display: item, layout: { _ in layout })
    }

    @Test("an episode seen in several places counts once, at its latest time, and a flag with no time adds none")
    func oneEpisodeCountsOnce() throws {
        let history = entries([seen(series, 1, 1, nil), seen(series, 1, 1, 300), seen(series, 1, 1, 200),
                               seen(series, 1, 2, 100)])
        let entry = try #require(history.first)
        #expect(entry.watchedEpisodes == 2)
        #expect(entry.watchedAt == Date(timeIntervalSince1970: 300))
        #expect(entry.latestEpisode == EpisodeCoord(season: 1, episode: 2))
    }

    @Test("a series known only by untimed flags and not watched as a whole has no history entry")
    func untimedFlagsAlone() {
        #expect(entries([seen(series, 1, 1, nil)]).isEmpty)
    }

    @Test("a series watched as a whole counts with no episode seen, dated by the later of its first watch and status")
    func titleWatchedAsWhole() throws {
        var record = LibraryRecord(id: series, status: .watched, addedAt: Date(timeIntervalSince1970: 1),
                                   title: "S", posterPath: nil, at: Date(timeIntervalSince1970: 500))
        record.watchedAt = Date(timeIntervalSince1970: 400)
        let history = entries([], library: [record])
        #expect(try #require(history.first).watchedAt == Date(timeIntervalSince1970: 500))
        #expect(history.first?.watchedEpisodes == 0)
    }

    @Test("a series with no display is left out")
    func noDisplay() {
        let history = EpisodeHistoryBuilder.entries(seen: [seen(series, 1, 1, 100)], library: [],
                                                    display: { _ in nil }, layout: { _ in nil })
        #expect(history.isEmpty)
    }

    @Test("the layout gives the aired total; Specials never count towards it")
    func layoutTotal() throws {
        let seasons = [Season(id: TMDBID(1), seasonNumber: 1, name: "", overview: "", posterPath: nil,
                              episodeCount: 4, airDate: nil)]
        let history = entries([seen(series, 1, 1, 100), seen(series, 0, 1, 200)],
                              layout: (seasons, EpisodeCoord(season: 1, episode: 4)))
        let entry = try #require(history.first)
        #expect(entry.watchedEpisodes == 1)
        #expect(entry.totalEpisodes == 4)
        #expect(entry.watchedAt == Date(timeIntervalSince1970: 200), "a Special still dates the series")
    }

    @Test("newest first, and one watched at the same moment is ordered by id")
    func ordering() {
        let other = MediaIdentifier(3, .tv)
        let third = MediaIdentifier(9, .tv)
        let history = entries([seen(series, 1, 1, 100), seen(other, 1, 1, 100), seen(third, 1, 1, 900)])
        #expect(history.map(\.id) == [third, other, series])
    }
}
