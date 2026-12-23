import Foundation
import Testing
@testable import DenKit

@Suite("Shared TMDB title search")
struct TMDBTitleSearchTests {
    @Test("query normalization extracts only a parenthesized trailing year")
    func normalization() {
        #expect(TMDBTitleSearch.normalize("  Dune   (2021) ") == .init(text: "Dune", year: 2021))
        #expect(TMDBTitleSearch.normalize("Blade Runner 2049") == .init(text: "Blade Runner 2049", year: nil))
        #expect(TMDBTitleSearch.normalize("Amélie").text == "Amélie")
    }

    @Test("synced-library access never touches the remote client")
    func syncedOnlyMakesNoRequest() async throws {
        let http = CountingHTTP()
        let service = TitleSearchService(client: TMDBClient(httpClient: http, apiKey: "unused"))
        let matrix = item(603, .movie, "The Matrix")
        let series = item(1399, .tv, "The Last of Us")

        let all = try await service.search(
            "matrix", scope: .all, access: .syncedLibraryOnly([series, matrix])
        )
        let movies = try await service.search(
            "matrix", scope: .movies, access: .syncedLibraryOnly([series, matrix])
        )
        let wrongType = try await service.search(
            "last", scope: .movies, access: .syncedLibraryOnly([series, matrix])
        )

        #expect(all.map(\.identifier) == [matrix.identifier])
        #expect(movies.map(\.identifier) == [matrix.identifier])
        #expect(wrongType.isEmpty)
        #expect(http.requestCount == 0)
    }

    @Test("synced-library matching is case and diacritic insensitive")
    func localMatching() async throws {
        let http = CountingHTTP()
        let service = TitleSearchService(client: TMDBClient(httpClient: http, apiKey: "unused"))
        let result = try await service.search(
            "amelie", scope: .all,
            access: .syncedLibraryOnly([item(194, .movie, "Le Fabuleux Destin d’Amélie")])
        )
        #expect(result.map(\.tmdbID.rawValue) == [194])
        #expect(http.requestCount == 0)
    }

    @Test("synced-library results rank exact then prefix matches deterministically")
    func localRanking() async throws {
        let service = TitleSearchService(client: TMDBClient(httpClient: CountingHTTP(), apiKey: "unused"))
        let results = try await service.search(
            "alien", scope: .all,
            access: .syncedLibraryOnly([
                item(3, .movie, "My Alien Friend"), item(2, .movie, "Aliens"), item(1, .movie, "Alien")
            ])
        )

        #expect(results.map(\.title) == ["Alien", "Aliens", "My Alien Friend"])
    }

    @Test("queries shorter than two characters never reach TMDB")
    func shortRemoteQueryMakesNoRequest() async throws {
        let http = CountingHTTP()
        let service = TitleSearchService(client: TMDBClient(httpClient: http, apiKey: "unused"))

        let result = try await service.search("a", scope: .all, access: .remote)

        #expect(result.isEmpty)
        #expect(http.requestCount == 0)
    }

    @Test("remote multi-search keeps people in All and removes them from title scopes")
    func peopleAreFirstClassResults() async throws {
        let http = MockHTTPClient()
            .on("/search/multi", .json(#"{"page":1,"total_pages":1,"results":[{"media_type":"person","id":287,"name":"Brad Pitt","profile_path":"/brad.jpg"}]}"#))
            .on("/person/287/combined_credits", .ok(try Fixtures.data("tmdb/person_287_combined_credits.json")))
        let service = TitleSearchService(client: TMDBClient(httpClient: http, apiKey: "unused"))

        let all = try await service.searchItems("brad pitt", scope: .all, access: .remote, atlas: nil)
        let movies = try await service.searchItems("brad pitt", scope: .movies, access: .remote, atlas: nil)

        #expect(all.first?.id == "person-287")
        #expect(all.dropFirst().contains { if case .media = $0 { true } else { false } })
        #expect(movies.allSatisfy { if case .media(let item) = $0 { item.mediaType == .movie } else { false } })
    }

    @Test("Atlas query ranking is drawable without replacing it with TMDB ranking")
    func atlasQueryLeads() async throws {
        let http = MockHTTPClient()
            .on("/index/query.json", .json(#"{"hits":[{"type":"movie","id":157336,"title":"Interstellar","posterPath":"/interstellar.jpg","year":2014}]}"#))
            .on("/catalog/movie/den-titles", .json(#"{"metas":[]}"#))
            .on("/catalog/series/den-titles", .json(#"{"metas":[]}"#))
            .on("/search/multi", .json(#"{"page":1,"total_pages":1,"results":[{"media_type":"movie","id":603,"title":"The Matrix","poster_path":"/matrix.jpg"}]}"#))
        let client = TMDBClient(httpClient: http, apiKey: "unused")
        let atlas = AtlasIndex(httpClient: http, baseURL: URL(string: "https://atlas.test/")!)

        let results = try await TitleSearchService(client: client).searchItems(
            "mind-bending space travel", scope: .all, access: .remote, atlas: atlas
        )

        #expect(results.first?.id == "movie-157336")
        #expect(results.map(\.id).contains("movie-603"))
    }

    @Test("Atlas-named people remain searchable when TMDB multi-search is unavailable")
    func atlasNamedPeople() async throws {
        let http = MockHTTPClient()
            .on("/index/query.json", .json(#"{"people":[{"id":287,"name":"Brad Pitt"}],"hits":[{"type":"movie","id":550,"title":"Fight Club","posterPath":"/fight.jpg"}]}"#))
            .on("/catalog/movie/den-titles", .json(#"{"metas":[]}"#))
            .on("/catalog/series/den-titles", .json(#"{"metas":[]}"#))
            .on("/person/287", .ok(try Fixtures.data("tmdb/person_287.json")))
            .on("/search/multi", .failure(URLError(.cannotConnectToHost)))
        let client = TMDBClient(httpClient: http, apiKey: "unused")
        let atlas = AtlasIndex(httpClient: http, baseURL: URL(string: "https://atlas.test/")!)

        let results = try await TitleSearchService(client: client).searchItems(
            "brad pitt", scope: .all, access: .remote, atlas: atlas
        )

        #expect(results.map(\.id) == ["person-287", "movie-550"])
        guard case .person(let person)? = results.first else {
            Issue.record("Expected a person result")
            return
        }
        #expect(person.profilePath != nil)
        #expect(!http.requestedURLs.contains { $0.contains("/search/multi") })
    }

    @Test("Atlas facet queries use the filtered lane")
    func atlasFacetLane() async throws {
        let http = MockHTTPClient()
            .on("/index/query.json", .json(#"{"hits":[],"parse":{"country":"KR","mediaType":"movie","facetContested":false,"leftover":"horror"}}"#))
            .on("/index/facets.json", .json(#"{"titles":[{"type":"movie","id":550}]}"#))
            .on("/catalog/movie/den-titles", .json(#"{"metas":[]}"#))
            .on("/catalog/series/den-titles", .json(#"{"metas":[]}"#))
            .on("/search/multi", .json(#"{"page":1,"total_pages":1,"results":[]}"#))
            .on("/movie/550", .ok(try Fixtures.data("tmdb/movie_550.json")))
        let client = TMDBClient(httpClient: http, apiKey: "unused")
        let atlas = AtlasIndex(httpClient: http, baseURL: URL(string: "https://atlas.test/")!)

        let results = try await TitleSearchService(client: client).searchItems(
            "korean horror", scope: .movies, access: .remote, atlas: atlas
        )

        #expect(results.map(\.id) == ["movie-550"])
        #expect(http.requestedURLs.contains { $0.contains("/index/facets.json") })
    }

    private func item(_ id: Int, _ type: MediaType, _ title: String) -> MediaItem {
        MediaItem(
            identifier: MediaIdentifier(id, type), title: title, overview: "", posterPath: "/p.jpg",
            backdropPath: nil, voteAverage: 7, releaseDate: nil
        )
    }
}

private final class CountingHTTP: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var requestCount: Int { lock.withLock { count } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { count += 1 }
        throw URLError(.cannotConnectToHost)
    }

    func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request)
    }

    func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int {
        lock.withLock { count += 1 }
        throw URLError(.cannotConnectToHost)
    }
}
