import Foundation
import Testing
@testable import DenKit

/// DT-A — `DiscoverQuery` serialization, keyword fetch, `RecipeCatalog` rows, and the IDF Drama fix.
@Suite("DiscoverQuery + RecipeCatalog (DT-A)")
struct DiscoverRecipeTests {
    private func client(_ mock: MockHTTPClient) -> TMDBClient {
        TMDBClient(httpClient: mock, apiKey: "test-key")
    }
    private func fixture(_ path: String) throws -> Data { try Fixtures.data(path) }

    // AC2 — DiscoverQuery serializes AND/OR joins + every param into the TMDB query.
    @Test("DiscoverQuery serializes genres(AND/OR), keywords, without_genres, lang/country, vote floor, sort")
    func test_discoverQuery_serialization() {
        let query = DiscoverQuery(
            mediaType: .movie,
            genres: [80, 53], genreJoin: .or,
            keywords: [10051, 5265], keywordJoin: .or,
            withoutGenres: [18, 27],
            originalLanguage: "ko",
            originCountry: ["SE", "NO"], originCountryJoin: .or,
            voteCountGte: 100,
            sortBy: "vote_average.desc"
        )
        let params = query.parameters()
        #expect(params["with_genres"] == "80|53")          // OR = pipe
        #expect(params["with_keywords"] == "10051|5265")
        #expect(params["without_genres"] == "18,27")        // exclusion is always AND
        #expect(params["with_original_language"] == "ko")
        #expect(params["with_origin_country"] == "SE|NO")
        #expect(params["vote_count.gte"] == "100")
        #expect(params["sort_by"] == "vote_average.desc")
        #expect(params["include_adult"] == "false")

        // AND join + omitted optionals.
        let andQuery = DiscoverQuery(genres: [35, 10749], voteCountGte: 100)
        let andParams = andQuery.parameters()
        #expect(andParams["with_genres"] == "35,10749")     // AND = comma (default)
        #expect(andParams["with_keywords"] == nil)          // empty → omitted
        #expect(andParams["without_genres"] == nil)
        #expect(andParams["with_origin_country"] == nil)
    }

    // The generalized discover() puts the recipe params on the wire; the old single-genre call still works.
    @Test("discover(query:) sends recipe params; single-genre back-compat preserved")
    func test_discover_sendsRecipeParams() async throws {
        let mock = MockHTTPClient().on("/discover/movie", .ok(try fixture("tmdb/movie_popular.json")))
        let nordic = try #require(RecipeCatalog.recipe(id: "nordic-noir"))
        _ = try await client(mock).discover(nordic.query, page: 2)
        let url = try #require(mock.lastRequest?.url?.absoluteString)
        #expect(url.contains("with_genres=80"))
        // Nordic Noir gates on original_language (origin_country leaks English co-pros — von Trier/Refn).
        #expect(url.contains("with_original_language=sv%7Cno%7Cda%7Cfi%7Cis") || url.contains("with_original_language=sv|no|da|fi|is"))
        #expect(url.contains("vote_count.gte=30"))
        #expect(url.contains("page=2"))

        let mock2 = MockHTTPClient().on("/discover/movie", .ok(try fixture("tmdb/movie_popular.json")))
        _ = try await client(mock2).discover(genreID: 28, mediaType: .movie)
        #expect(try #require(mock2.lastRequest?.url?.absoluteString).contains("with_genres=28"))
    }

    // AC1 — the recipe rows (RomCom / Nordic / Police / K-Drama) populate from RecipeCatalog via discover.
    @Test("recipe catalog populates rows for RomCom / Nordic / Police / K-Drama")
    func test_recipeCatalog_populatesRows() async throws {
        for id in ["romantic-comedy", "nordic-noir", "police-procedural", "k-drama"] {
            let recipe = try #require(RecipeCatalog.recipe(id: id), "recipe \(id) exists")
            let listFixture = recipe.query.mediaType == .tv ? "tmdb/tv_popular.json" : "tmdb/movie_popular.json"
            let mock = MockHTTPClient().on("/discover/", .ok(try fixture(listFixture)))
            let page = try await client(mock).discover(recipe.query)
            #expect(!page.items.isEmpty, "\(id) returned titles")
        }
        // The catalog covers all four families with verified queries.
        #expect(RecipeCatalog.recipe(id: "police-procedural")?.query.keywords.contains(268067) == true)
        #expect(RecipeCatalog.recipe(id: "heist")?.query.genreJoin == .or)
        #expect(RecipeCatalog.all.count >= 30)
    }

    // Movie/Series facet: a movie recipe retargets to TV (Heist → heist series); categories with no TV form
    // (Sci-Fi Horror, Rom-Com) are untranslatable → nil, so they're hidden under the Series facet.
    @Test("DiscoverQuery.retargeted maps movie recipes to TV and rejects untranslatable ones")
    func test_retargeted_movieToTV() {
        // Heist: OR [Crime, Thriller] + keyword → TV drops Thriller (no TV form), keeps Crime + the keyword.
        let heistTV = DiscoverQuery(genres: [80, 53], genreJoin: .or, keywords: [10051]).retargeted(to: .tv)
        #expect(heistTV?.mediaType == .tv)
        #expect(heistTV?.genres == [80])
        #expect(heistTV?.keywords == [10051])

        // Superhero: OR [Action, Adventure, SciFi] → folds to [Action&Adventure 10759, SciFi&Fantasy 10765].
        let supes = DiscoverQuery(genres: [28, 12, 878], genreJoin: .or, keywords: [9715]).retargeted(to: .tv)
        #expect(supes?.genres == [10759, 10765])

        // A plain genre shelf carries its client-side primary constraint through the same type mapping.
        let action = DiscoverQuery(genres: [28], primaryGenre: 28).retargeted(to: .tv)
        #expect(action?.genres == [10759] && action?.primaryGenre == 10759)
        #expect(heistTV?.primaryGenre == nil, "recipe rows keep their inclusive multi-attribute semantics")

        // Untranslatable on TV: AND genres with a TV-less member (Horror / Romance) → nil → chip hidden.
        #expect(DiscoverQuery(genres: [878, 27]).retargeted(to: .tv) == nil)    // Sci-Fi Horror
        #expect(DiscoverQuery(genres: [35, 10749]).retargeted(to: .tv) == nil)  // Romantic Comedy

        // Same media type is a no-op.
        let romcom = DiscoverQuery(genres: [35, 10749])
        #expect(romcom.retargeted(to: .movie) == romcom)
    }

    // /config override hook: replace a built-in by id, append unknown ids.
    @Test("RecipeCatalog.resolved applies config overrides by id")
    func test_recipeCatalog_configOverride() {
        let override = Recipe(id: "romantic-comedy", title: "Rom-Coms", family: .blended,
                              query: DiscoverQuery(genres: [35, 10749], voteCountGte: 250))
        let added = Recipe(id: "custom-row", title: "Custom", family: .thematic,
                           query: DiscoverQuery(genres: [27], voteCountGte: 10))
        let resolved = RecipeCatalog.resolved(overrides: [override, added])
        #expect(resolved.first { $0.id == "romantic-comedy" }?.query.voteCountGte == 250)  // replaced
        #expect(resolved.contains { $0.id == "custom-row" })                                // appended
        #expect(resolved.count == RecipeCatalog.all.count + 1)
    }

    // Keyword fetch — movie keys `keywords`, TV keys `results`; both decode to the unified list.
    @Test("keywords() decodes movie + tv shapes")
    func test_keywords_decodesMovieAndTV() async throws {
        let movieMock = MockHTTPClient().on("/keywords", .ok(try fixture("tmdb/movie_550_keywords.json")))
        let movieKW = try await client(movieMock).keywords(MediaIdentifier(550, .movie))
        #expect(movieKW.contains { $0.id == 10051 && $0.name == "heist" })
        #expect(movieKW.count == 4)

        let tvMock = MockHTTPClient().on("/keywords", .ok(try fixture("tmdb/tv_1399_keywords.json")))
        let tvKW = try await client(tvMock).keywords(MediaIdentifier(1399, .tv))
        #expect(tvKW.contains { $0.id == 12377 && $0.name == "zombie" })
        #expect(tvKW.count == 3)
    }

    // AC3 — a Crime+Drama title leans Crime, not Drama (IDF rarity).
    @Test("IDF primary-genre leans to the specific genre (Crime over Drama)")
    func test_idf_primaryGenreLeansSpecific() {
        #expect(LibraryInsights.primaryGenre([18, 80]) == 80)   // Crime > Drama
        #expect(LibraryInsights.primaryGenre([18, 35]) == 35)   // Comedy > Drama
        #expect(LibraryInsights.primaryGenre([18, 53, 37]) == 37) // Western rarest
        #expect(LibraryInsights.primaryGenre([10751, 14]) == 10751) // equal rarity → input order is stable
        #expect(LibraryInsights.primaryGenre([14, 10751]) == 14)
        #expect(GenreRarity.weight(80) > GenreRarity.weight(18))
        #expect(GenreRarity.weight(37) > GenreRarity.weight(80))
        #expect(GenreRarity.weight(99999) == 1.0)               // unknown → neutral
    }
}
