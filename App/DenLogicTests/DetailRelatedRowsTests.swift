import DenKit
import Testing
@testable import Den

/// A person's filmography keeps a title once per department, so someone who acted in and produced the same
/// work lists it twice. The detail page's "More from" / "Starring" rows flatten every department, and a row
/// with a repeated identifier traps the diffable data source — the app crashed on opening the page.
@MainActor
@Suite("Detail related rows hold each title once")
struct DetailRelatedRowsTests {
    private struct DoubleCreditedDiscovery: Discovery {
        func homeRows() async throws -> [MediaRow] { [] }
        func homeRecipeRows() async -> [MediaRow] { [] }
        func movies(_ c: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func series(_ c: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { [] }
        func discover(_ q: DiscoverQuery, page: Int) async throws -> [MediaItem] { [] }
        func recommendations(_ i: MediaIdentifier, page: Int) async throws -> [MediaItem] { [] }
        func search(_ q: String) async throws -> [SearchItem] { [] }
        func detail(_ id: MediaIdentifier) async throws -> DetailBundle { try await MockDiscovery().detail(id) }
        func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
            let (person, _) = try await MockDiscovery().person(id)
            let film = MediaItem(identifier: MediaIdentifier(4242, .movie), title: "Both Roles", overview: "",
                                 posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
            return (person, [FilmographyEntry(item: film, role: "Self", department: "Acting"),
                             FilmographyEntry(item: film, role: "Executive Producer", department: "Production")])
        }
        func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { [] }
    }

    @Test("a film credited in two departments appears once in a person's row")
    func doubleCreditIsListedOnce() async throws {
        let model = DetailModel(id: MediaIdentifier(1, .movie), discovery: DoubleCreditedDiscovery())
        await model.load()

        let rows = model.relatedRows.filter { $0.id.hasPrefix("actor-") || $0.id.hasPrefix("director-") }
        #expect(!rows.isEmpty, "the stub's person must reach the rows, or this test proves nothing")
        for row in rows {
            let ids = row.items.map(\.identifier)
            #expect(ids.count == Set(ids).count, "\(row.id) repeats a title")
            #expect(ids.contains(MediaIdentifier(4242, .movie)))
        }
    }
}
