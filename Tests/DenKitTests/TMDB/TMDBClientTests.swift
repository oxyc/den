import Foundation
import Synchronization
import Testing
@testable import DenKit

/// `TMDBClient` over the `MockHTTPClient` seam — the exemplar client suite
/// (TESTING §3): happy path + every enumerated failure mode, deterministic, no
/// network. Each AC links to its test name.
@Suite("TMDBClient")
struct TMDBClientTests {
    private func client(_ mock: MockHTTPClient, key: String = "test-key") -> TMDBClient {
        TMDBClient(httpClient: mock, apiKey: key)
    }
    private func fixture(_ path: String) throws -> Data { try Fixtures.data(path) }

    /// Builds a recorded detail response with the same nested keys TMDB emits for `append_to_response`.
    private func fullDetailFixture(detail: String, recommendations: String, mediaType: MediaType) throws -> Data {
        var root = try #require(JSONSerialization.jsonObject(with: fixture(detail)) as? [String: Any])
        root["credits"] = try JSONSerialization.jsonObject(with: fixture("tmdb/movie_550_credits.json"))
        root["recommendations"] = try JSONSerialization.jsonObject(with: fixture(recommendations))
        root["videos"] = try JSONSerialization.jsonObject(with: fixture("tmdb/movie_videos.json"))
        root["watch/providers"] = [
            "results": [
                "SE": [
                    "flatrate": [[
                        "provider_id": 8, "provider_name": "Netflix", "logo_path": "/netflix.png",
                        "display_priority": 1,
                    ]],
                ],
            ],
        ]
        if mediaType == .movie {
            root["release_dates"] = [
                "results": [[
                    "iso_3166_1": "SE", "release_dates": [["certification": "15"]],
                ]],
            ]
        } else {
            root["content_ratings"] = [
                "results": [["iso_3166_1": "SE", "rating": "15"]],
            ]
        }
        return try JSONSerialization.data(withJSONObject: root)
    }

    private func replacing(_ key: String, in data: Data, with value: Any?) throws -> Data {
        var root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        root[key] = value
        return try JSONSerialization.data(withJSONObject: root)
    }

    // AC1 — multi-search decodes movies+series+people from a fixture.
    @Test("searchMulti decodes mixed results")
    func test_tmdb_searchMultiDecodesMixed() async throws {
        let mock = MockHTTPClient().on("/search/multi", .ok(try fixture("tmdb/search_multi.json")))
        let page = try await client(mock).searchMulti(query: "fight")
        #expect(page.items.count == 3)
        #expect(page.totalPages == 1)
    }

    // Fuzzy query + parental default land in the request URL.
    @Test("searchMulti sends query + include_adult=false")
    func test_tmdb_searchMultiRequestParams() async throws {
        let mock = MockHTTPClient().on("/search/multi", .ok(try fixture("tmdb/search_multi.json")))
        _ = try await client(mock).searchMulti(query: "heatt")
        let url = try #require(mock.lastRequest?.url?.absoluteString)
        #expect(url.contains("query=heatt"))
        #expect(url.contains("include_adult=false"))
        #expect(url.contains("api_key=test-key"))
    }

    // SEARCH-01 AC7 — the per-type year-scoped search routes the parsed year to TMDB's year param.
    @Test("searchMovies sends primary_release_year + decodes")
    func test_tmdb_searchMoviesYearParam() async throws {
        let mock = MockHTTPClient().on("/search/movie", .ok(try fixture("tmdb/movie_popular.json")))
        let page = try await client(mock).searchMovies(query: "dune", year: 2021)
        #expect(!page.items.isEmpty)
        let url = try #require(mock.lastRequest?.url?.absoluteString)
        #expect(url.contains("query=dune"))
        #expect(url.contains("primary_release_year=2021"))
        #expect(url.contains("include_adult=false"))
    }

    @Test("searchSeries sends first_air_date_year + decodes")
    func test_tmdb_searchSeriesYearParam() async throws {
        let mock = MockHTTPClient().on("/search/tv", .ok(try fixture("tmdb/tv_popular.json")))
        let page = try await client(mock).searchSeries(query: "foundation", year: 2021)
        #expect(!page.items.isEmpty)
        let url = try #require(mock.lastRequest?.url?.absoluteString)
        #expect(url.contains("first_air_date_year=2021"))
    }

    // AC2 — externalIds yields imdb_id (the bridge).
    @Test("externalIDs resolves imdb id")
    func test_tmdb_externalIdsResolvesImdb() async throws {
        let mock = MockHTTPClient().on("/external_ids", .ok(try fixture("tmdb/movie_550_external_ids.json")))
        let ids = try await client(mock).externalIDs(MediaIdentifier(550, .movie))
        #expect(ids.imdb?.rawValue == "tt0137523")
    }

    // AC3 — missing imdb_id returns nil cleanly (no throw).
    @Test("externalIDs with null imdb is nil, not an error")
    func test_tmdb_externalIdsMissingImdbIsNil() async throws {
        let mock = MockHTTPClient().on("/external_ids", .ok(try fixture("tmdb/movie_no_imdb_external_ids.json")))
        let ids = try await client(mock).externalIDs(MediaIdentifier(999999, .movie))
        #expect(ids.imdb == nil)
    }

    // AC4 — detail + credits map cast/crew + director.
    @Test("detail + credits map director and top cast")
    func test_tmdb_detailMapsCreditsAndDirector() async throws {
        let mock = MockHTTPClient()
            .on("/movie/550/credits", .ok(try fixture("tmdb/movie_550_credits.json")))
            .on("/movie/550", .ok(try fixture("tmdb/movie_550.json")))
        let c = client(mock)
        let detail = try await c.detail(MediaIdentifier(550, .movie))
        let credits = try await c.credits(MediaIdentifier(550, .movie))
        #expect(detail.title == "Fight Club")
        #expect(credits.director?.name == "David Fincher")
        #expect(credits.topCast().first?.name == "Edward Norton")
    }

    @Test("series detail maps seasons")
    func test_tmdb_seriesDetailSeasons() async throws {
        let mock = MockHTTPClient().on("/tv/1399", .ok(try fixture("tmdb/tv_1399.json")))
        let detail = try await client(mock).detail(MediaIdentifier(1399, .tv))
        #expect(detail.seasons.count == 2)
    }

    @Test("poster-card hydration omits appended title-page payloads")
    func test_tmdb_itemUsesPlainDetailAndDecodesCardFields() async throws {
        let movieHTTP = MockHTTPClient().on("/movie/550", .ok(try fixture("tmdb/movie_550.json")))
        let movie = try await client(movieHTTP).item(MediaIdentifier(550, .movie))
        #expect(movie.title == "Fight Club")
        #expect(movie.posterPath != nil)
        #expect(!movie.genreIDs.isEmpty)
        #expect(movieHTTP.requestCount == 1)
        #expect(movieHTTP.lastRequest?.url?.query?.contains("append_to_response") != true)

        let tvHTTP = MockHTTPClient().on("/tv/1399", .ok(try fixture("tmdb/tv_1399.json")))
        let series = try await client(tvHTTP).item(MediaIdentifier(1399, .tv))
        #expect(series.title == "Game of Thrones")
        #expect(series.posterPath != nil)
        #expect(!series.genreIDs.isEmpty)
        #expect(tvHTTP.requestCount == 1)
        #expect(tvHTTP.lastRequest?.url?.query?.contains("append_to_response") != true)
    }

    @Test("detail resolves IMDb from the same request: movie top-level, TV appended")
    func test_tmdb_detailIncludesExternalIDsWithoutSecondRequest() async throws {
        let movieHTTP = MockHTTPClient().on("/movie/550", .ok(try fixture("tmdb/movie_550.json")))
        let movie = try await client(movieHTTP).detailWithExternalIDs(MediaIdentifier(550, .movie))
        #expect(movie.externalIDs.imdb?.rawValue == "tt0137523")
        #expect(movieHTTP.requestCount == 1)
        let movieURL = try #require(movieHTTP.lastRequest?.url?.absoluteString)
        #expect(!movieURL.contains("external_ids"), "movie detail already carries imdb_id")

        let tvHTTP = MockHTTPClient().on("/tv/1399", .ok(try fixture("tmdb/tv_1399.json")))
        let tv = try await client(tvHTTP).detailWithExternalIDs(MediaIdentifier(1399, .tv))
        #expect(tv.externalIDs.imdb?.rawValue == "tt0944947")
        #expect(tvHTTP.requestCount == 1)
        let tvURL = try #require(tvHTTP.lastRequest?.url?.absoluteString.removingPercentEncoding)
        #expect(tvURL.contains("append_to_response=content_ratings,watch/providers,external_ids"))
    }

    @Test("full movie detail decodes every title-screen output in one request")
    func test_tmdb_fullMovieDetailUsesOneRequest() async throws {
        let body = try fullDetailFixture(
            detail: "tmdb/movie_550.json", recommendations: "tmdb/movie_popular.json", mediaType: .movie)
        let mock = MockHTTPClient().on("/movie/550", .ok(body))
        let tmdb = TMDBClient(httpClient: mock, apiKey: "test-key", region: "SE")

        let bundle = try await tmdb.fullDetail(MediaIdentifier(550, .movie))

        #expect(mock.requestCount == 1)
        #expect(bundle.detail.title == "Fight Club")
        #expect(bundle.detail.certification == "15")
        #expect(bundle.detail.watchProviders.map(\.name) == ["Netflix"])
        #expect(bundle.externalIDs.imdb?.rawValue == "tt0137523")
        #expect(bundle.credits.director?.name == "David Fincher")
        #expect(bundle.recommendations.items.first?.mediaType == .movie)
        #expect(bundle.trailerKey == "officialTRAILER")
        let url = try #require(mock.lastRequest?.url)
        let appended = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "append_to_response" })?.value
        #expect(appended == "release_dates,watch/providers,credits,recommendations,videos")
    }

    @Test("full TV detail decodes every title-screen output in one request")
    func test_tmdb_fullTVDetailUsesOneRequest() async throws {
        let body = try fullDetailFixture(
            detail: "tmdb/tv_1399.json", recommendations: "tmdb/tv_popular.json", mediaType: .tv)
        let mock = MockHTTPClient().on("/tv/1399", .ok(body))
        let tmdb = TMDBClient(httpClient: mock, apiKey: "test-key", region: "SE")

        let bundle = try await tmdb.fullDetail(MediaIdentifier(1399, .tv))

        #expect(mock.requestCount == 1)
        #expect(bundle.detail.title == "Game of Thrones")
        #expect(bundle.detail.certification == "15")
        #expect(bundle.detail.watchProviders.map(\.name) == ["Netflix"])
        #expect(bundle.externalIDs.imdb?.rawValue == "tt0944947")
        #expect(bundle.credits.director?.name == "David Fincher")
        #expect(bundle.recommendations.items.first?.mediaType == .tv)
        #expect(bundle.trailerKey == "officialTRAILER")
        let url = try #require(mock.lastRequest?.url)
        let appended = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "append_to_response" })?.value
        #expect(appended == "content_ratings,watch/providers,external_ids,credits,recommendations,videos")
    }

    @Test("full detail preserves required rows and best-effort trailer failure semantics")
    func test_tmdb_fullDetailFailureSemantics() async throws {
        let valid = try fullDetailFixture(
            detail: "tmdb/movie_550.json", recommendations: "tmdb/movie_popular.json", mediaType: .movie)

        let noCredits = MockHTTPClient().on(
            "/movie/550", .ok(try replacing("credits", in: valid, with: nil)))
        await #expect(throws: TMDBError.self) {
            _ = try await client(noCredits).fullDetail(MediaIdentifier(550, .movie))
        }

        let noRecommendations = MockHTTPClient().on(
            "/movie/550", .ok(try replacing("recommendations", in: valid, with: nil)))
        await #expect(throws: TMDBError.self) {
            _ = try await client(noRecommendations).fullDetail(MediaIdentifier(550, .movie))
        }

        let badVideos = MockHTTPClient().on(
            "/movie/550", .ok(try replacing("videos", in: valid, with: "temporarily unavailable")))
        let bundle = try await client(badVideos).fullDetail(MediaIdentifier(550, .movie))
        #expect(bundle.trailerKey == nil)
        #expect(bundle.detail.title == "Fight Club")
    }

    @Test("episodes decode for a season")
    func test_tmdb_episodesForSeason() async throws {
        let mock = MockHTTPClient().on("/tv/1399/season/1", .ok(try fixture("tmdb/tv_1399_season_1.json")))
        let episodes = try await client(mock).episodes(seriesID: TMDBID(1399), season: 1)
        #expect(episodes.map(\.episodeNumber) == [1, 2])
    }

    @Test("popular movies decode + paginate")
    func test_tmdb_popularMoviesPaginate() async throws {
        let mock = MockHTTPClient().on("/movie/popular", .ok(try fixture("tmdb/movie_popular.json")))
        let page = try await client(mock).movies(.popular)
        #expect(page.items.count == 2)
        #expect(page.hasNextPage)
        #expect(page.nextPage == 2)
    }

    @Test("trailerKey prefers the official YouTube trailer")
    func test_tmdb_trailerKey() async throws {
        let mock = MockHTTPClient().on("/movie/550/videos", .ok(try fixture("tmdb/movie_videos.json")))
        let key = try await client(mock).trailerKey(MediaIdentifier(550, .movie))
        #expect(key == "officialTRAILER")   // official trailer beats teaser/fan/Vimeo
    }

    @Test("YouTube URLs build for key + title search")
    func test_youtubeURLs() {
        #expect(YouTube.watchURL(key: "abc123")?.absoluteString == "https://www.youtube.com/watch?v=abc123")
        let search = YouTube.searchTrailerURL(title: "Fight Club")?.absoluteString
        #expect(search?.contains("search_query=Fight%20Club%20trailer") == true)
    }

    @Test("discover by genre hits /discover with with_genres + decodes")
    func test_tmdb_discoverByGenre() async throws {
        let mock = MockHTTPClient().on("/discover/movie", .ok(try fixture("tmdb/movie_popular.json")))
        let page = try await client(mock).discover(genreID: 878, mediaType: .movie)
        #expect(page.items.count == 2)
        let url = try #require(mock.lastRequest?.url?.absoluteString)
        #expect(url.contains("with_genres=878"))
        #expect(url.contains("sort_by=popularity.desc"))
    }

    @Test("filmography dedupes within a department but keeps a title in each relevant department")
    func test_tmdb_filmographyDedupes() async throws {
        let mock = MockHTTPClient().on("/combined_credits", .ok(try fixture("tmdb/person_287_combined_credits.json")))
        let entries = try await client(mock).filmography(TMDBID(287))
        let fightClub = entries.filter { $0.item.identifier == MediaIdentifier(550, .movie) }
        #expect(fightClub.map(\.department).sorted() == ["Acting", "Crew"])
    }

    @Test("collection films use complete release dates and leave unknown dates last")
    func test_tmdb_collectionChronology() async throws {
        let json = """
        {
          "name": "Sequels",
          "parts": [
            {"id": 2, "title": "Later", "release_date": "2026-11-01"},
            {"id": 3, "title": "Unknown"},
            {"id": 4, "title": "Alpha tie", "release_date": "2026-02-01"},
            {"id": 4, "title": "Alpha tie", "release_date": "2026-02-01"},
            {"id": 1, "title": "Earlier", "release_date": "2026-02-01"}
          ]
        }
        """
        let mock = MockHTTPClient().on("/collection/12", .json(json))
        let result = try await client(mock).collection(12)

        #expect(result.items.map(\.title) == ["Alpha tie", "Earlier", "Later", "Unknown"])
    }

    // AC5 — HTTP 401/404/429/500 map to typed errors.
    @Test("http errors map to typed TMDBError", arguments: [
        (401, TMDBError.unauthorized),
        (404, TMDBError.notFound),
        (429, TMDBError.rateLimited(retryAfter: nil)),
        (500, TMDBError.server(status: 500)),
        (418, TMDBError.unexpectedStatus(418)),
    ])
    func test_tmdb_httpErrorsMapTyped(status: Int, expected: TMDBError) async throws {
        let mock = MockHTTPClient().on("/movie/popular", .status(status))
        await #expect(throws: expected) {
            _ = try await client(mock).movies(.popular)
        }
    }

    @Test("transport error surfaces as .transport")
    func test_tmdb_transportError() async throws {
        let mock = MockHTTPClient().on("/movie/popular", .failure(URLError(.notConnectedToInternet)))
        await #expect(throws: TMDBError.self) {
            _ = try await client(mock).movies(.popular)
        }
    }

    @Test("malformed body surfaces as .decoding")
    func test_tmdb_malformedDecodes() async throws {
        let mock = MockHTTPClient().on("/movie/550", .json("{ this is not json "))
        await #expect(throws: TMDBError.self) {
            _ = try await client(mock).detail(MediaIdentifier(550, .movie))
        }
    }

    @Test("missing api key throws before any request")
    func test_tmdb_missingKey() async throws {
        let mock = MockHTTPClient().on("/movie/popular", .ok(try fixture("tmdb/movie_popular.json")))
        await #expect(throws: TMDBError.missingAPIKey) {
            _ = try await client(mock, key: "").movies(.popular)
        }
        #expect(mock.requestCount == 0)
    }

    // Freshness belongs to the HTTP cache beneath (den-edge's max-age); a cache in the client would answer first
    // and hide it.
    @Test("the client keeps no cache of its own: a repeat call reaches the HTTP layer")
    func test_tmdb_noOwnCache() async throws {
        let mock = MockHTTPClient().on("/movie/popular", .ok(try fixture("tmdb/movie_popular.json")))
        let c = client(mock)
        _ = try await c.movies(.popular)
        _ = try await c.movies(.popular)
        #expect(mock.requestCount == 2)
    }

    @Test("trending movies + series decode")
    func test_tmdb_trending() async throws {
        let movieMock = MockHTTPClient().on("/trending/movie/week", .ok(try fixture("tmdb/movie_popular.json")))
        let movies = try await client(movieMock).trending(.movie)
        #expect(movies.items.allSatisfy { $0.mediaType == .movie })

        let tvMock = MockHTTPClient().on("/trending/tv/day", .ok(try fixture("tmdb/tv_popular.json")))
        let series = try await client(tvMock).trending(.tv, .day)
        #expect(series.items.allSatisfy { $0.mediaType == .tv })
        #expect(series.items.first?.title == "Game of Thrones")
    }

    @Test("series catalogs decode tv list shape")
    func test_tmdb_seriesCatalog() async throws {
        let mock = MockHTTPClient().on("/tv/top_rated", .ok(try fixture("tmdb/tv_popular.json")))
        let page = try await client(mock).series(.topRated)
        #expect(page.items.count == 2)
        #expect(page.items[1].title == "Breaking Bad")
    }

    @Test("recommendations + similar decode for both media types")
    func test_tmdb_relatedRows() async throws {
        let recMock = MockHTTPClient().on("/movie/550/recommendations", .ok(try fixture("tmdb/movie_popular.json")))
        let recs = try await client(recMock).recommendations(MediaIdentifier(550, .movie))
        #expect(recs.items.isEmpty == false)

        let simMock = MockHTTPClient().on("/tv/1399/similar", .ok(try fixture("tmdb/tv_popular.json")))
        let sims = try await client(simMock).similar(MediaIdentifier(1399, .tv))
        #expect(sims.items.allSatisfy { $0.mediaType == .tv })
    }

    @Test("person detail decodes")
    func test_tmdb_person() async throws {
        let mock = MockHTTPClient().on("/person/287", .ok(try fixture("tmdb/person_287.json")))
        let person = try await client(mock).person(TMDBID(287))
        #expect(person.name == "Brad Pitt")
        #expect(person.birthday != nil)
    }

    @Test("requesting detail for a person identifier is rejected")
    func test_tmdb_detailRejectsPerson() async throws {
        let mock = MockHTTPClient().setFallback(.json("{}"))
        await #expect(throws: TMDBError.self) {
            _ = try await client(mock).detail(MediaIdentifier(287, .person))
        }
    }

    @Test("request authenticates with the api_key")
    func test_tmdb_requestCarriesApiKey() async throws {
        let mock = MockHTTPClient().on("/movie/popular", .ok(try fixture("tmdb/movie_popular.json")))
        _ = try await client(mock, key: "secret-key").movies(.popular)
        let url = try #require(mock.lastRequest?.url?.absoluteString)
        #expect(url.contains("api_key=secret-key"))
    }
}

extension TMDBClientTests {
    // A key set at runtime applies without rebuilding the client — the header reads it live per request
    // (regression: a launch-time empty key used to be baked in, so source lookups faulted until relaunch).
    @Test("the API key is read live per request")
    func test_tmdb_apiKeyReadLive() async throws {
        let box = Mutex("")
        let mock = MockHTTPClient().on("/search/multi", .ok(try fixture("tmdb/search_multi.json")))
        let live = TMDBClient(httpClient: mock, apiKey: { box.withLock { $0 } })
        await #expect(throws: TMDBError.missingAPIKey) { _ = try await live.searchMulti(query: "x") }
        box.withLock { $0 = "now-set" }
        _ = try await live.searchMulti(query: "x")
        #expect(mock.lastRequest?.url?.query?.contains("api_key=now-set") == true)
    }

    @Test("the interface language is read live and English preserves the old URL")
    func test_tmdb_interfaceLanguageReadLive() async throws {
        let language = Mutex(InterfaceLanguage.english)
        let mock = MockHTTPClient().on("/movie/popular", .ok(try fixture("tmdb/movie_popular.json")))
        let live = TMDBClient(httpClient: mock, apiKey: { "test-key" },
                              language: { language.withLock { $0 } })

        _ = try await live.movies(.popular)
        #expect(mock.lastRequest?.url?.query?.contains("language=") == false)
        language.withLock { $0 = .spanish }
        _ = try await live.movies(.popular)
        #expect(mock.lastRequest?.url?.query?.contains("language=es-ES") == true)
        language.withLock { $0 = .swedish }
        _ = try await live.movies(.popular)
        #expect(mock.lastRequest?.url?.query?.contains("language=sv-SE") == true)
    }
}
