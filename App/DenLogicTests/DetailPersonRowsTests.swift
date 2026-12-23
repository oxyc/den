import DenKit
import Foundation
import Testing
@testable import Den

/// The filmography rows a detail page streams in keep `TitleRelatedRows.personRows`' order (that rule's own cases are
/// in DenKit's `TitleRelatedRowsTests`).
@MainActor
@Suite("Detail filmography rows")
struct DetailPersonRowsTests {
    private static func crew(_ id: Int, _ name: String, _ job: String) -> CrewMember {
        CrewMember(id: TMDBID(id), name: name, job: job, department: "", profilePath: nil)
    }
    private static func cast(_ count: Int) -> [CastMember] {
        (0..<count).map { CastMember(id: TMDBID(500 + $0), name: "Lead \($0)", character: "", profilePath: nil, order: $0) }
    }

    /// Answers each person after a delay that makes the LAST-planned row resolve first.
    private struct ReversedTimingDiscovery: Discovery {
        let credits: Credits
        let creators: [CrewMember]
        func homeRows() async throws -> [MediaRow] { [] }
        func homeRecipeRows() async -> [MediaRow] { [] }
        func movies(_ c: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func series(_ c: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { [] }
        func discover(_ q: DiscoverQuery, page: Int) async throws -> [MediaItem] { [] }
        func recommendations(_ i: MediaIdentifier, page: Int) async throws -> [MediaItem] { [] }
        func search(_ q: String) async throws -> [SearchItem] { [] }
        func detail(_ id: MediaIdentifier) async throws -> DetailBundle {
            let detail = MediaDetail(identifier: id, title: "T", overview: "", tagline: nil, posterPath: nil,
                                     backdropPath: nil, voteAverage: 7, releaseDate: nil, genres: [], runtime: nil,
                                     status: nil, homepage: nil, seasons: [], creators: creators)
            return DetailBundle(detail: detail, credits: credits, related: [], imdb: nil, trailerKey: nil)
        }
        func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
            // Director (1) slowest, the last lead fastest.
            let delay: [Int: Int] = [1: 120, 4: 90, 2: 60, 500: 30, 501: 0]
            try await Task.sleep(for: .milliseconds(delay[id.rawValue] ?? 0))
            let film = MediaItem(identifier: MediaIdentifier(10_000 + id.rawValue, .movie), title: "F", overview: "",
                                 posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
            let person = Person(id: id, name: "P", biography: "", profilePath: nil, knownForDepartment: nil,
                                birthday: nil, placeOfBirth: nil)
            return (person, [FilmographyEntry(item: film, role: "", department: "Acting")])
        }
        func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { [] }
    }

    @Test("rows land in the planned order however the fetches finish")
    func orderSurvivesTiming() async {
        let credits = Credits(cast: Self.cast(3), crew: [Self.crew(1, "Dee", "Director"),
                                                          Self.crew(2, "Ray", "Writer")])
        let discovery = ReversedTimingDiscovery(credits: credits, creators: [Self.crew(4, "Co", "Creator")])
        let model = DetailModel(id: MediaIdentifier(1, .tv), discovery: discovery)
        await model.load()
        #expect(model.relatedRows.map(\.id) == ["director-1", "creator-4", "writer-2", "actor-500", "actor-501"])
    }
}
