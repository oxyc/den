import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Person adult credits")
struct PersonAdultCreditsTests {
    private struct Source: Discovery {
        let filmography: [FilmographyEntry]
        func homeRows() async throws -> [MediaRow] { [] }
        func homeRecipeRows() async -> [MediaRow] { [] }
        func movies(_ c: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> {
            Page(items: [], page: 1, totalPages: 1)
        }
        func series(_ c: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> {
            Page(items: [], page: 1, totalPages: 1)
        }
        func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { [] }
        func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] { [] }
        func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem] { [] }
        func search(_ query: String) async throws -> [SearchItem] { [] }
        func detail(_ id: MediaIdentifier) async throws -> DetailBundle { throw TMDBError.notFound }
        func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { [] }
        func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
            (Person(id: id, name: "Name", biography: "", profilePath: nil, knownForDepartment: "Acting",
                    birthday: nil, placeOfBirth: nil), filmography)
        }
    }

    @Test("an adult credit is not published to the tvOS person sections")
    func adultCreditIsNotShown() async {
        func entry(_ id: Int, adult: Bool) -> FilmographyEntry {
            FilmographyEntry(item: MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)", overview: "",
                                             posterPath: "/p.jpg", backdropPath: nil, voteAverage: 0,
                                             releaseDate: nil, adult: adult), role: "Role")
        }
        let model = PersonModel(id: TMDBID(1), discovery: Source(filmography: [entry(1, adult: true), entry(2, adult: false)]))
        await model.load()
        #expect(model.sections.flatMap(\.entries).map(\.item.title) == ["T2"])
    }
}
