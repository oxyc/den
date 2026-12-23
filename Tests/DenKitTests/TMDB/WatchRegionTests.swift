import Foundation
import Testing
@testable import DenKit

/// SVC-2 — the country list behind "Add a service from another country", and the per-country ordering that
/// makes each country's picker read like that market rather than like the global top 20.
@Suite("Watch regions (SVC-2)")
struct WatchRegionTests {
    private func client(_ mock: MockHTTPClient, region: String? = "FI") -> TMDBClient {
        TMDBClient(httpClient: mock, apiKey: "test-key", region: region)
    }

    private let regionsJSON = Data("""
    {"results":[
      {"iso_3166_1":"US","english_name":"United States of America","native_name":"United States"},
      {"iso_3166_1":"FI","english_name":"Finland","native_name":"Suomi"},
      {"iso_3166_1":"SE","english_name":"Sweden","native_name":"Sverige"}
    ]}
    """.utf8)

    @Test("regions decode and come back sorted by name")
    func decodesRegions() async throws {
        let mock = MockHTTPClient().on("/watch/providers/regions", .ok(regionsJSON))
        let regions = try await client(mock).watchProviderRegions()
        #expect(regions.map(\.code) == ["FI", "SE", "US"])
        #expect(regions.first?.name == "Finland")
        #expect(mock.requestedURLs.last?.contains("/watch/providers/regions") == true)
    }

    /// One malformed row must cost that row, not the other 138.
    @Test("An unusable entry is dropped, the rest survive")
    func dropsUnusableEntries() async throws {
        let json = Data("""
        {"results":[
          {"iso_3166_1":"FIN","english_name":"Finland"},
          {"iso_3166_1":"SE","english_name":""},
          {"iso_3166_1":"US","english_name":"United States of America"}
        ]}
        """.utf8)
        let mock = MockHTTPClient().on("/watch/providers/regions", .ok(json))
        #expect(try await client(mock).watchProviderRegions().map(\.code) == ["US"])
    }

    @Test("Refuses input that cannot name a country")
    func rejectsGarbage() {
        #expect(WatchRegion(code: "F", name: "Finland") == nil)
        #expect(WatchRegion(code: "F1", name: "Finland") == nil)
        #expect(WatchRegion(code: "FI", name: "  ") == nil)
        #expect(WatchRegion(code: " fi ", name: "Finland")?.code == "FI")
        #expect(WatchRegion(code: "FI", name: "Finland")?.initial == "F")
    }

    // MARK: - Per-country ordering

    /// TMDB's flat `display_priority` is a GLOBAL hint. A country picker sorted by it buries the services
    /// people there actually subscribe to under worldwide giants — this is what `display_priorities` fixes,
    /// and it rides along on the same response.
    private let priorityJSON = Data("""
    {"results":[
      {"provider_id":8,"provider_name":"Netflix","logo_path":"/n.jpg","display_priority":1,
       "display_priorities":{"FI":22,"US":1}},
      {"provider_id":76,"provider_name":"Viaplay","logo_path":"/v.jpg","display_priority":90,
       "display_priorities":{"FI":2,"SE":1}}
    ]}
    """.utf8)

    @Test("A country's picker is sorted by THAT country's prominence, not the global one")
    func sortsByCountryPriority() async throws {
        let mock = MockHTTPClient().on("/watch/providers/movie", .ok(priorityJSON))
        let fi = try await client(mock, region: "FI").watchProviders(mediaType: .movie, region: "FI")
        #expect(fi.map(\.name) == ["Viaplay", "Netflix"])   // globally Netflix leads; in FI Viaplay does
        #expect(fi.first?.displayPriority == 2)

        let us = try await client(mock, region: "FI").watchProviders(mediaType: .movie, region: "US")
        #expect(us.map(\.name) == ["Netflix", "Viaplay"])
    }

    /// A country with no entry in the map (or no country at all) must still produce an order rather than
    /// collapsing every service onto `.max` and sorting alphabetically.
    @Test("Falls back to the global prominence when the country isn't in the map")
    func fallsBackToGlobalPriority() async throws {
        let mock = MockHTTPClient().on("/watch/providers/movie", .ok(priorityJSON))
        let uy = try await client(mock, region: "FI").watchProviders(mediaType: .movie, region: "UY")
        #expect(uy.map(\.name) == ["Netflix", "Viaplay"])
        #expect(uy.first?.displayPriority == 1)
    }

    @Test("Country matching is case-insensitive, so a lowercased pick still sorts locally")
    func countryCaseInsensitive() async throws {
        let mock = MockHTTPClient().on("/watch/providers/movie", .ok(priorityJSON))
        let fi = try await client(mock, region: "FI").watchProviders(mediaType: .movie, region: "fi")
        #expect(fi.map(\.name) == ["Viaplay", "Netflix"])
    }

    // MARK: - Asking about a market you are not in

    /// Without this, a Netflix-Sweden channel would issue the SAME discover call as a Netflix-Finland one:
    /// two shelves, identical titles, and the feature reduced to a label.
    @Test("A discover query's explicit market overrides the client's region")
    func discoverHonoursQueryRegion() async throws {
        let empty = Data(#"{"page":1,"total_pages":1,"total_results":0,"results":[]}"#.utf8)
        let mock = MockHTTPClient().on("/discover/movie", .ok(empty))
        let tmdb = client(mock, region: "FI")
        _ = try await tmdb.discover(DiscoverQuery(watchProviders: [8], watchRegion: "SE"))
        #expect(try #require(mock.requestedURLs.last).contains("watch_region=SE"))

        _ = try await tmdb.discover(DiscoverQuery(watchProviders: [8]))
        #expect(try #require(mock.requestedURLs.last).contains("watch_region=FI"))
    }

    /// A viewer with no region at all can still browse a country they picked — the override IS the region.
    @Test("The override supplies the region a regionless client lacks, instead of dropping the filter")
    func overrideSuppliesMissingRegion() async throws {
        let empty = Data(#"{"page":1,"total_pages":1,"total_results":0,"results":[]}"#.utf8)
        let mock = MockHTTPClient().on("/discover/movie", .ok(empty))
        _ = try await client(mock, region: nil)
            .discover(DiscoverQuery(watchProviders: [8], watchRegion: "se"))
        let url = try #require(mock.requestedURLs.last)
        #expect(url.contains("watch_region=SE"))
        #expect(url.contains("with_watch_providers=8"))
    }

    /// Every row of a channel screen must be pinned to that channel's market, head rows and deep tail alike —
    /// a tail row that quietly fell back to the viewer's region would mix two countries on one page.
    @Test("Every service row carries the channel's country")
    func serviceRowsCarryCountry() {
        let cats = DiscoveryCatalog.serviceCategories(serviceID: 8, mediaTypes: [.movie, .tv],
                                                      currentYear: 2026, country: "SE")
        #expect(cats.count > 6, "head rows plus the deep tail")
        for cat in cats {
            guard case .discover(let query) = cat.source else { continue }
            #expect(query.watchRegion == "SE")
            #expect(query.watchProviders == [8])
        }
        // Omitting it means "my own region", which the client supplies.
        let home = DiscoveryCatalog.serviceCategories(serviceID: 8, mediaTypes: [.movie], currentYear: 2026)
        for cat in home {
            guard case .discover(let query) = cat.source else { continue }
            #expect(query.watchRegion == nil)
        }
    }

    @Test("The requested country is what reaches TMDB, not the client's own region")
    func requestedCountryIsSent() async throws {
        let mock = MockHTTPClient().on("/watch/providers/tv", .ok(priorityJSON))
        _ = try await client(mock, region: "FI").watchProviders(mediaType: .tv, region: "SE")
        #expect(try #require(mock.requestedURLs.last).contains("watch_region=SE"))
    }
}
