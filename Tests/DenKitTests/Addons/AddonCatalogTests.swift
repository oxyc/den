import Foundation
import Testing
@testable import DenKit

/// ADDON-01 catalog consumer — manifest `catalogs[]` parsing, `/catalog` decode, ms-free `moviedb_id`
/// mapping to `MediaItem`, and the absolute-poster passthrough. Deterministic, no network.
@Suite("AddonCatalog")
struct AddonCatalogTests {
    private func client(_ mock: MockHTTPClient) -> AddonClient {
        AddonClient(httpClient: mock, baseURL: URL(string: "https://addon.example/cfg")!)
    }

    private let manifestJSON = Data("""
    {"id":"pw.ers.netflix-catalog","name":"Streaming Catalogs","version":"1.0",
     "resources":["catalog"],"types":["movie","series"],
     "catalogs":[{"type":"movie","id":"nfx","name":"Netflix"},
                 {"type":"series","id":"nfx","name":"Netflix"},
                 {"type":"movie","id":"dnp","name":"Disney+"}]}
    """.utf8)

    private let catalogJSON = Data("""
    {"metas":[
      {"id":"tt12349832","imdb_id":"tt12349832","moviedb_id":869291,"type":"movie",
       "name":"Cuckoo","poster":"https://images.justwatch.com/poster/313/s332/img",
       "releaseInfo":"2024","imdbRating":"5.7","popularities":{"trakt":62,"moviedb":3.5}},
      {"id":"tt999","type":"movie","name":"No TMDB id","poster":"https://x/y.jpg","releaseInfo":"2020"}
    ]}
    """.utf8)

    @Test("manifest parses catalogs + provides(catalog)")
    func test_addon_manifestParsesCatalogs() async throws {
        let mock = MockHTTPClient().on("/manifest.json", .ok(manifestJSON))
        let manifest = try await client(mock).manifest()
        #expect(manifest.provides("catalog"))
        #expect(manifest.catalogs.count == 3)
        #expect(manifest.catalogs.first?.type == .movie)
        #expect(manifest.catalogs.contains { $0.catalogID == "nfx" && $0.type == .tv })
    }

    @Test("manifest preserves semantic headings and degrades malformed headings without dropping catalogs")
    func semanticCatalogHeadings() async throws {
        let manifest = Data(#"""
        {
          "id":"com.den.atlas","resources":["catalog"],"types":["movie"],"catalogs":[
            {"type":"movie","id":"new","name":"New on Netflix","heading":{
              "id":"atlas.catalog.new_on","args":{"service":"Netflix","rank":3},
              "fallback":"New on Netflix"}},
            {"type":"movie","id":"legacy","name":"Old heading","heading":"Old heading"},
            {"type":"movie","id":"malformed","name":"Still usable","heading":{
              "id":"Atlas.Bad","args":{},"fallback":"Bad"}},
            {"type":"movie","id":"unknown-field","name":"Unknown field fallback","heading":{
              "id":"shelf.watchlist","args":{},"fallback":"Watchlist","locale":"sv"}},
            {"type":"movie","id":"mixed-shape","name":"Mixed shape fallback","heading":{
              "id":"shelf.watchlist","args":{},"arguments":{},"fallback":"Watchlist"}}
          ]
        }
        """#.utf8)
        let catalogs = try await client(MockHTTPClient().on("/manifest.json", .ok(manifest))).manifest().catalogs

        let semantic = try #require(catalogs.first { $0.catalogID == "new" }?.heading)
        #expect(semantic.id == "atlas.catalog.new_on")
        #expect(semantic.args == ["service": "Netflix", "rank": 3])
        #expect(catalogs.first { $0.catalogID == "legacy" }?.heading?.id == "den.legacy")
        #expect(catalogs.first { $0.catalogID == "malformed" }?.heading == nil)
        let unknownField = try #require(catalogs.first { $0.catalogID == "unknown-field" })
        #expect(unknownField.name == "Unknown field fallback")
        #expect(unknownField.heading == nil)
        let mixedShape = try #require(catalogs.first { $0.catalogID == "mixed-shape" })
        #expect(mixedShape.name == "Mixed shape fallback")
        #expect(mixedShape.heading == nil)
        #expect(catalogs.count == 5)
    }

    @Test("catalog decodes metas → items (imdb + moviedb, poster, year, rating)")
    func test_addon_catalogDecodes() async throws {
        let mock = MockHTTPClient().on("/catalog/movie/nfx.json", .ok(catalogJSON))
        let items = try await client(mock).catalog(type: .movie, id: "nfx")
        #expect(items.count == 2)
        #expect(items[0].moviedbID == 869291)
        #expect(items[0].imdbID == "tt12349832")
        #expect(items[0].year == 2024)
        #expect(items[0].imdbRating == 5.7)
        #expect(items[0].posterURL?.host == "images.justwatch.com")
    }

    @Test("toMediaItem maps via moviedb_id, drops items without one, poster passes through TMDBImage")
    func test_addon_catalogItemMapping() async throws {
        let mock = MockHTTPClient().on("/catalog/movie/nfx.json", .ok(catalogJSON))
        let mapped = try await client(mock).catalog(type: .movie, id: "nfx").compactMap { $0.toMediaItem() }
        #expect(mapped.count == 1)   // the no-moviedb_id item is dropped
        let item = try #require(mapped.first)
        #expect(item.identifier == MediaIdentifier(869291, .movie))
        #expect(item.year == 2024)
        #expect(item.voteAverage == 5.7)
        // absolute poster URL flows through TMDBImage untouched (no nesting under the TMDB base)
        #expect(TMDBImage().poster(item.posterPath)?.host == "images.justwatch.com")
    }

    /// den-atlas's arrivals charts carry `denAt` — Unix SECONDS — per meta, and nothing else does. Absence is
    /// the normal case rather than an error: most charts never carry one, and every chart from an atlas older
    /// than 0.41.0 carries none. It is decoded leniently for a blunt reason: `metas` decodes with `try?` over
    /// the whole array, so a single meta with an unexpected `denAt` shape would otherwise cost the chart every
    /// title it holds, not one date.
    @Test("denAt becomes an arrival date; absence is normal and one unreadable value costs only itself")
    func test_addon_catalogArrivalDates() async throws {
        let coming = Data("""
        {"metas":[
          {"id":"tt18573358","imdb_id":"tt18573358","moviedb_id":131458,"type":"series",
           "name":"I Survived a Serial Killer","poster":"https://images.metahub.space/poster/medium/tt18573358/img",
           "releaseInfo":"2021","denAt":1789455600},
          {"id":"tt555","moviedb_id":777,"type":"series","name":"Coming, day unknown","releaseInfo":"2022"},
          {"id":"tt666","moviedb_id":888,"type":"series","name":"Unreadable date","releaseInfo":"2023",
           "denAt":{"at":1789455600}}
        ]}
        """.utf8)
        let mock = MockHTTPClient().on("/catalog/series/jw-nfx-coming.json", .ok(coming))
        let items = try await client(mock).catalog(type: .tv, id: "jw-nfx-coming")
        #expect(items.count == 3, "one unreadable denAt must not cost the chart its other titles")
        #expect(items[0].arrivesAt == Date(timeIntervalSince1970: 1_789_455_600))
        #expect(items[1].arrivesAt == nil)
        #expect(items[2].arrivesAt == nil)
        // And it survives the hop into what the rows actually render.
        #expect(items[0].toMediaItem()?.arrivesAt == Date(timeIntervalSince1970: 1_789_455_600))
        #expect(items[1].toMediaItem()?.arrivesAt == nil)
    }

    @Test("extras are percent-encoded exactly once, and separators inside a value can't split the path")
    func test_addon_extrasEncodedOnce() async throws {
        let mock = MockHTTPClient().setFallback(.ok(Data(#"{"metas":[]}"#.utf8)))
        _ = try await client(mock).searchCatalog(type: .movie, id: "nfx", query: "fight club & a/b")
        let url = try #require(mock.requestedURLs.last)
        // Single-escaped: a doubled escape (%2520) means the addon receives the literal text "%20".
        #expect(url.hasSuffix("/catalog/movie/nfx/search=fight%20club%20%26%20a%2Fb.json"))
        #expect(!url.contains("%25"))

        _ = try await client(mock).catalog(type: .movie, id: "nfx", country: "SE")
        #expect(mock.requestedURLs.last?.hasSuffix("/catalog/movie/nfx/country=SE.json") == true)
    }

    @Test("skip is an item offset; page 1 sends no skip at all")
    func test_addonCatalog_skipIsItemOffset() async throws {
        let mock = MockHTTPClient().setFallback(.ok(catalogJSON))
        let c = client(mock)
        // Page 1 must be byte-identical to the un-paged request, so it stays cacheable and older addons that
        // ignore extras behave exactly as before.
        _ = try await c.catalog(type: .movie, id: "nfx", skip: 0)
        #expect(try #require(mock.requestedURLs.last).hasSuffix("/catalog/movie/nfx.json"))

        _ = try await c.catalog(type: .movie, id: "nfx", skip: 99)
        #expect(try #require(mock.requestedURLs.last).hasSuffix("/catalog/movie/nfx/skip=99.json"))
    }

    @Test("multiple extras go in one segment, & -joined")
    func test_addonCatalog_multipleExtras() async throws {
        let mock = MockHTTPClient().setFallback(.ok(catalogJSON))
        _ = try await client(mock).catalog(type: .tv, id: "hbm", country: "FI", skip: 100, genre: "Sci-Fi & Fantasy")
        let url = try #require(mock.requestedURLs.last)
        // Order is stable (country, genre, skip) and the & inside a genre VALUE is escaped so it can't read as
        // an extras separator.
        #expect(url.hasSuffix("/catalog/series/hbm/country=FI&genre=Sci%2DFi%20%26%20Fantasy&skip=100.json"),
                "unexpected: \(url)")
    }

    @Test("extra declarations carry options/required through, not just booleans")
    func test_addonCatalog_extraMetadata() async throws {
        let manifest = Data("""
        {"id":"x","resources":["catalog"],"types":["movie"],
         "catalogs":[
           {"type":"movie","id":"paged","name":"Paged",
            "extra":[{"name":"skip"},{"name":"genre","options":["Action","Comedy"]}]},
           {"type":"movie","id":"needsgenre","name":"Needs Genre",
            "extra":[{"name":"genre","isRequired":true}]},
           {"type":"movie","id":"den-mood","name":"Mood",
            "extra":[{"name":"genre","isRequired":true,"options":["Cosy","Tense"]}]},
           {"type":"movie","id":"legacy","name":"Legacy","extraSupported":["skip","genre"]},
           {"type":"movie","id":"searchonly","name":"Search Only",
            "extra":[{"name":"search","isRequired":true}]}
         ]}
        """.utf8)
        let mock = MockHTTPClient().on("/manifest.json", .ok(manifest))
        let catalogs = try await client(mock).manifest().catalogs

        let paged = try #require(catalogs.first { $0.catalogID == "paged" })
        #expect(paged.supportsSkip)
        #expect(paged.genreOptions == ["Action", "Comedy"])
        #expect(paged.isBrowsable)

        // Requires a genre but declares no options to pick from → we can't render it as a plain row.
        let needsGenre = try #require(catalogs.first { $0.catalogID == "needsgenre" })
        #expect(needsGenre.requiredExtras == ["genre"])
        #expect(!needsGenre.isBrowsable)

        // Requires a genre and declares options (den-atlas's mood row): still not a plain row, since no browse path
        // sends a genre and the bare request answers nothing.
        let mood = try #require(catalogs.first { $0.catalogID == "den-mood" })
        #expect(mood.requiredExtras == ["genre"])
        #expect(mood.genreOptions == ["Cosy", "Tense"])
        #expect(!mood.isBrowsable)

        // Legacy `extraSupported` says the slot exists but never what goes in it.
        let legacy = try #require(catalogs.first { $0.catalogID == "legacy" })
        #expect(legacy.supportsSkip)
        #expect(legacy.genreOptions.isEmpty)
        #expect(legacy.isBrowsable, "nothing is REQUIRED, so it renders as a plain row")

        // A search-only catalog is for the search fusion, never a browse row.
        let searchOnly = try #require(catalogs.first { $0.catalogID == "searchonly" })
        #expect(searchOnly.supportsSearch)
        #expect(!searchOnly.isBrowsable)
    }

    @Test("a catalog with no skip extra is not pageable")
    func test_addonCatalog_noSkipNotPageable() async throws {
        let mock = MockHTTPClient().on("/manifest.json", .ok(manifestJSON))
        let catalogs = try await client(mock).manifest().catalogs
        // The shipped den-atlas-style manifest declares no extras — those rows must stay single-response
        // rather than re-requesting page 1 forever.
        #expect(catalogs.allSatisfy { !$0.supportsSkip })
        #expect(catalogs.allSatisfy { $0.isBrowsable })
    }

    @Test("denProviderId is parsed so a row can be matched to a service by id, not by name")
    func test_addonCatalog_serviceIDParsed() async throws {
        let manifest = Data("""
        {"id":"com.den.atlas","resources":["catalog"],"types":["movie","series"],
         "catalogs":[
           {"type":"movie","id":"jw-nfx","name":"Popular on Netflix","denProviderIds":[8]},
           {"type":"movie","id":"jw-nfx-new","name":"New on Netflix","denProviderIds":[8]},
           {"type":"movie","id":"jw-prv","name":"Popular on Prime Video","denProviderIds":[119,9]},
           {"type":"movie","id":"jw-legacy","name":"Legacy scalar","denProviderId":337},
           {"type":"movie","id":"jw-trending","name":"Trending Everywhere"}
         ]}
        """.utf8)
        let mock = MockHTTPClient().on("/manifest.json", .ok(manifest))
        let catalogs = try await client(mock).manifest().catalogs

        // 8 is Netflix in both JustWatch and TMDB — the shared id is what makes the match possible.
        #expect(catalogs.filter { $0.covers(8) }.map(\.catalogID) == ["jw-nfx", "jw-nfx-new"])
        // Prime is 119 in most markets and 9 in the US; the manifest is country-agnostic, so BOTH must match.
        let prime = try #require(catalogs.first { $0.catalogID == "jw-prv" })
        #expect(prime.covers(119))
        #expect(prime.covers(9))
        #expect(!prime.covers(8))
        // The older scalar form still resolves, so an addon predating the list keeps working.
        #expect(catalogs.first { $0.catalogID == "jw-legacy" }?.covers(337) == true)
        // A cross-provider row belongs to no single service and must not be adopted by one.
        #expect(catalogs.first { $0.catalogID == "jw-trending" }?.serviceIDs.isEmpty == true)
    }

    @Test("a catalog without the superset field still works, it just isn't service-matched")
    func test_addonCatalog_serviceIDAbsent() async throws {
        let mock = MockHTTPClient().on("/manifest.json", .ok(manifestJSON))
        let catalogs = try await client(mock).manifest().catalogs
        #expect(catalogs.allSatisfy { $0.serviceIDs.isEmpty })
        #expect(catalogs.allSatisfy { $0.isBrowsable })
    }

    @Test("a service-scoped catalog is distinguishable from a generic one")
    func test_addonCatalog_serviceScopedIsIdentifiable() async throws {
        let manifest = Data("""
        {"id":"com.den.atlas","resources":["catalog"],"types":["movie"],
         "catalogs":[
           {"type":"movie","id":"jw-trending","name":"Trending Everywhere"},
           {"type":"movie","id":"jw-nfx","name":"Popular on Netflix","denProviderIds":[8]},
           {"type":"movie","id":"jw-nfx-new","name":"New on Netflix","denProviderIds":[8]}
         ]}
        """.utf8)
        let mock = MockHTTPClient().on("/manifest.json", .ok(manifest))
        let catalogs = try await client(mock).manifest().catalogs
        // The browse tabs render only the generic rows; the service-scoped ones belong to a service screen.
        // Without this split, one tab showed two answers to "what's popular on Netflix" and paid a request
        // per service per sort on every visit.
        #expect(catalogs.filter { $0.serviceIDs.isEmpty }.map(\.catalogID) == ["jw-trending"])
        #expect(catalogs.filter { !$0.serviceIDs.isEmpty }.count == 2)
    }

    @Test("catalog on a non-200 throws (the app provider tolerates it via try?)")
    func test_addon_catalogMissThrows() async throws {
        let mock = MockHTTPClient().on("/catalog/movie/nfx.json",
                                       MockHTTPClient.Stub(status: 404, body: Data(), error: nil))
        await #expect(throws: AddonError.self) {
            _ = try await client(mock).catalog(type: .movie, id: "nfx")
        }
    }
}
