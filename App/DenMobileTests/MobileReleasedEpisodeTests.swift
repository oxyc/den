@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Testing

/// Dexter: Resurrection's shape on 2026-11-22: TMDB dates S2E4 two days on and still names S2E3 its last aired
/// episode, while den-atlas dates S2E4 to yesterday, when Paramount+ released it. Dates are relative to the run.
private enum ReleasedEpisodeFixture {
    static let series = MediaIdentifier(259_909, .tv)

    static func day(_ offset: Int) -> String {
        TMDBDate.day(Date().addingTimeInterval(TimeInterval(offset) * 86_400))
    }

    static var airing: SeriesAiring {
        SeriesAiring(
            status: .running, service: "Paramount+",
            next: .init(season: 2, episode: 5, date: TMDBDate.parse(day(6))!),
            previous: .init(season: 2, episode: 4, date: TMDBDate.parse(day(-1))!),
            upcoming: [.init(season: 2, episode: 5, date: TMDBDate.parse(day(6))!)],
            seasonPremiere: .init(season: 2, date: TMDBDate.parse(day(-22))!)
        )
    }

    /// TMDB's season 2: E1–E3 out, E4 dated two days on, E5–E10 weekly after it.
    static var season: String {
        let episodes = (1...10).map { number in
            let offset = number <= 3 ? -23 + 7 * number : 2 + 7 * (number - 4)
            return #"{"id":\#(900 + number),"episode_number":\#(number),"season_number":2,"name":"Episode \#(number)","#
                + #""overview":"","still_path":null,"air_date":"\#(day(offset))","runtime":55,"vote_average":8}"#
        }
        return #"{"id":2,"season_number":2,"episodes":[\#(episodes.joined(separator: ","))]}"#
    }

    static var detail: MediaDetail {
        MediaDetail(
            identifier: series, title: "Dexter: Resurrection", overview: "", tagline: nil,
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil,
            genres: [], runtime: 55, status: "Returning Series", homepage: nil,
            seasons: [
                Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "", posterPath: nil,
                       episodeCount: 10, airDate: nil),
                Season(id: TMDBID(2), seasonNumber: 2, name: "Season 2", overview: "", posterPath: nil,
                       episodeCount: 10, airDate: nil),
            ],
            lastEpisodeToAir: EpisodeCoord(season: 2, episode: 3)
        )
    }
}

private struct ReleasedEpisodeHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let found = request.url?.path.contains("/tv/259909/season/2") == true
        let response = HTTPURLResponse(
            url: request.url!, statusCode: found ? 200 : 404, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
        )!
        return (Data((found ? ReleasedEpisodeFixture.season : #"{"status_message":"Not found"}"#).utf8), response)
    }
}

@MainActor
@Suite("An episode out by den-atlas's date before TMDB's", .serialized)
struct MobileReleasedEpisodeTests {
    @Test("the title page lists it as aired, selects it, and Continue Watching offers it")
    func releasedEpisodeIsListedAndContinued() async throws {
        let episodes = try EpisodeLibraryModel(path: ":memory:", deviceID: "releasedepisode1")
        let item = ReleasedEpisodeFixture.detail.asItem
        try await episodes.note(ReleasedEpisodeFixture.detail)
        var at = Date().addingTimeInterval(-10 * 86_400)
        for (season, numbers) in [(1, 1...10), (2, 1...3)] {
            for number in numbers {
                at = at.addingTimeInterval(3600)
                #expect(try await episodes.record(series: item, season: season, episode: number, progress: 1, at: at))
            }
        }
        #expect(await episodes.continueWatching(library: []).isEmpty,
                "with TMDB's dates alone the series is caught up and off the row")

        let asked = AiringAsks()
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: ReleasedEpisodeHTTP(),
            edgeURL: URL(string: "https://released-episode.test")!,
            airing: { refs in
                await asked.note(refs)
                return [TMDBID(ReleasedEpisodeFixture.series.id.rawValue): ReleasedEpisodeFixture.airing]
            },
            testingLibrarySeed: [], testingEpisodes: episodes
        )
        let library = try #require(state.library)
        let model = MobileEpisodePresentation()
        let selected = await model.configure(
            state: state, library: library, detail: ReleasedEpisodeFixture.detail,
            context: MobileContentContext(state: state, library: library),
            allowsDiscovery: true, heldSelection: nil
        )

        let released = EpisodeCoord(season: 2, episode: 4)
        #expect(await asked.series.contains(259_909))
        #expect(model.selections.contains { $0.coord == released }, "the released episode is a selectable row")
        #expect(model.episodes.contains { $0.seasonNumber == 2 && $0.episodeNumber == 4 },
                "the released episode is listed, not dropped for being neither aired by TMDB nor upcoming")
        #expect(!model.episodes.contains { $0.seasonNumber == 2 && $0.episodeNumber == 4 && $0.releaseNotice() != nil })
        #expect(selected == released, "the title page lands on the next episode to watch")
        #expect(model.seriesState?.nextUp == released)
        #expect(state.airingRevision == 1, "Home's Continue Watching is projected again with the new dates")
        let entry = try #require(await episodes.continueWatching(library: []).first)
        #expect(entry.target.episode == released && entry.upcoming == nil)
    }
}

private actor AiringAsks {
    private(set) var series: [Int] = []
    func note(_ refs: [AiringRef]) { series += refs.map(\.tmdb) }
}
