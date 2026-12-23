import Foundation
import Testing
@testable import DenKit

/// SVC-1 — the streaming-service axis: `DiscoverQuery` provider params, the region pairing enforced by
/// `TMDBClient`, the region service directory, and `ServiceCatalog` merge/resolve. Deterministic, no network.
@Suite("Watch services (SVC-1)")
struct WatchServiceTests {
    private func client(_ mock: MockHTTPClient, region: String? = "FI") -> TMDBClient {
        TMDBClient(httpClient: mock, apiKey: "test-key", region: region)
    }

    private let discoverJSON = Data(#"{"page":1,"total_pages":1,"total_results":0,"results":[]}"#.utf8)

    /// `/watch/providers/movie` — two tier variants of one service plus a second service.
    private let providerListJSON = Data("""
    {"results":[
      {"provider_id":8,"provider_name":"Netflix","logo_path":"/nflx.jpg","display_priority":1},
      {"provider_id":1796,"provider_name":"Netflix Standard with Ads","logo_path":"/nflxads.jpg","display_priority":9},
      {"provider_id":1899,"provider_name":"HBO Max","logo_path":"/hbm.jpg","display_priority":3}
    ]}
    """.utf8)

    // MARK: - AC4 / AC5 — query params + the region pairing

    @Test("provider ids serialize OR-joined with monetization; omitted entirely when unset")
    func test_discoverQuery_serviceParams() {
        let params = DiscoverQuery(mediaType: .movie, watchProviders: [1899, 8],
                                   monetization: ["flatrate", "ads"]).parameters()
        #expect(params["with_watch_providers"] == "1899|8")          // OR: "on either service"
        #expect(params["with_watch_monetization_types"] == "flatrate|ads")
        // The region is the client's, never the query's — so a query can't disagree with the client.
        #expect(params["watch_region"] == nil)

        let bare = DiscoverQuery(mediaType: .movie, genres: [28]).parameters()
        #expect(bare["with_watch_providers"] == nil)
        #expect(bare["with_watch_monetization_types"] == nil)
    }

    @Test("client pairs provider params with watch_region")
    func test_tmdbClient_providersGetRegion() async throws {
        let mock = MockHTTPClient().on("/discover/movie", .ok(discoverJSON))
        _ = try await client(mock, region: "FI").discover(DiscoverQuery(watchProviders: [1899]))
        let url = try #require(mock.requestedURLs.last)
        #expect(url.contains("watch_region=FI"))
        #expect(url.contains("with_watch_providers=1899"))
    }

    /// TMDB silently ignores provider filters with no region — which would return the *unfiltered universe*
    /// dressed as a service catalog. Dropping the filter is the honest failure.
    @Test("no region → the provider filter is dropped, not silently ignored by TMDB")
    func test_tmdbClient_providersRequireRegion() async throws {
        let mock = MockHTTPClient().on("/discover/movie", .ok(discoverJSON))
        _ = try await client(mock, region: nil).discover(DiscoverQuery(watchProviders: [1899],
                                                                      monetization: ["flatrate"]))
        let url = try #require(mock.requestedURLs.last)
        #expect(!url.contains("with_watch_providers"))
        #expect(!url.contains("with_watch_monetization_types"))
        #expect(!url.contains("watch_region"))
    }

    @Test("a non-service query is untouched by the region pairing")
    func test_tmdbClient_nonServiceQueryUnaffected() async throws {
        let mock = MockHTTPClient().on("/discover/movie", .ok(discoverJSON))
        _ = try await client(mock, region: "FI").discover(DiscoverQuery(genres: [28]))
        let url = try #require(mock.requestedURLs.last)
        #expect(!url.contains("watch_region"))
    }

    /// The region provider is read per request, so a region set after the client was built applies at once —
    /// the bug already fixed once for the API key.
    @Test("region is read live per request, not baked in at init")
    func test_tmdbClient_regionReadLive() async throws {
        let box = RegionBox()
        let mock = MockHTTPClient().on("/discover/movie", .ok(discoverJSON))
        let live = TMDBClient(httpClient: mock, apiKey: { "k" }, region: { box.value })

        box.value = nil
        _ = try await live.discover(DiscoverQuery(watchProviders: [8]))
        #expect(try #require(mock.requestedURLs.last).contains("watch_region") == false)

        box.value = "SE"
        _ = try await live.discover(DiscoverQuery(watchProviders: [8]))
        #expect(try #require(mock.requestedURLs.last).contains("watch_region=SE"))
    }

    // MARK: - AC7 — retargeting a provider-only query

    /// Without this, "everything on HBO Max" retargets to nil and `SearchModel` falls back to the
    /// un-retargeted query — sending MOVIE genre ids to `/discover/tv`.
    @Test("a provider-only query survives retargeting movie→series")
    func test_discoverQuery_retargetProviderOnly() throws {
        let movies = DiscoverQuery(mediaType: .movie, watchProviders: [1899])
        let series = try #require(movies.retargeted(to: .tv))
        #expect(series.mediaType == .tv)
        #expect(series.watchProviders == [1899])
        #expect(series.genres.isEmpty)

        // No provider and nothing that survives the mapping (Horror has no TV genre) still yields nil, so the
        // provider clause widened the guard without loosening it.
        #expect(DiscoverQuery(mediaType: .movie, genres: [27], genreJoin: .or).retargeted(to: .tv) == nil)
    }

    @Test("retargeting keeps provider params alongside mapped genres")
    func test_discoverQuery_retargetKeepsProvidersWithGenres() throws {
        let movies = DiscoverQuery(mediaType: .movie, genres: [35], watchProviders: [8],
                                   monetization: ["flatrate"])
        let series = try #require(movies.retargeted(to: .tv))
        #expect(series.watchProviders == [8])
        #expect(series.monetization == ["flatrate"])
    }

    // MARK: - AC8 — the region directory

    @Test("directory decodes and collapses tier variants onto the primary service")
    func test_serviceCatalog_fromRegionEndpoint() async throws {
        let mock = MockHTTPClient().on("/watch/providers/movie", .ok(providerListJSON))
        let services = try await client(mock).watchProviders(mediaType: .movie)
        // "Netflix Standard with Ads" folds into "Netflix" — the picker lists each service once.
        #expect(services.count == 2)
        let netflix = try #require(services.first { $0.name == "Netflix" })
        #expect(netflix.id == 8)                       // the primary tier's id, not the ads tier's
        #expect(netflix.displayPriority == 1)
        #expect(services.contains { $0.id == 1899 })
        #expect(!services.contains { $0.id == 1796 })
        // Display order is TMDB's, so the app invents no ranking of services.
        #expect(services.map(\.id) == [8, 1899])
    }

    /// TMDB carries legacy duplicate provider records — Prime Video exists as both **9** and **119** — and
    /// which one is the live catalog is not knowable from the directory alone. Both collapse (same canonical
    /// name), so the surviving id decides whether the service's rows are full or empty. Pin the rule:
    /// `display_priority` wins, which is TMDB's own signal for the record it considers primary.
    @Test("duplicate records for one service collapse deterministically by display priority")
    func test_serviceCatalog_legacyDuplicateCollapse() async throws {
        let json = Data("""
        {"results":[
          {"provider_id":9,"provider_name":"Amazon Prime Video","logo_path":"/old.jpg","display_priority":42},
          {"provider_id":119,"provider_name":"Amazon Prime Video","logo_path":"/new.jpg","display_priority":2}
        ]}
        """.utf8)
        let mock = MockHTTPClient().on("/watch/providers/movie", .ok(json))
        let services = try await client(mock).watchProviders(mediaType: .movie)
        #expect(services.count == 1)
        #expect(services.first?.id == 119)          // the primary record, not the legacy one
        #expect(services.first?.logoPath == "/new.jpg")
    }

    /// Prime Video (SVOD) and Amazon Video (TVOD) are genuinely different catalogs, so they must NOT collapse
    /// into each other despite the similar names.
    @Test("distinct services with similar names stay separate")
    func test_serviceCatalog_similarNamesNotCollapsed() async throws {
        let json = Data("""
        {"results":[
          {"provider_id":119,"provider_name":"Amazon Prime Video","logo_path":"/p.jpg","display_priority":2},
          {"provider_id":10,"provider_name":"Amazon Video","logo_path":"/v.jpg","display_priority":8}
        ]}
        """.utf8)
        let mock = MockHTTPClient().on("/watch/providers/movie", .ok(json))
        let services = try await client(mock).watchProviders(mediaType: .movie)
        #expect(services.map(\.id) == [119, 10])
    }

    @Test("the directory request carries watch_region")
    func test_watchProviders_sendsRegion() async throws {
        let mock = MockHTTPClient().on("/watch/providers/movie", .ok(providerListJSON))
        _ = try await client(mock, region: "FI").watchProviders(mediaType: .movie)
        #expect(try #require(mock.requestedURLs.last).contains("watch_region=FI"))
    }

    // MARK: - Service categories (rows go through DiscoveryRowFactory like every other surface)

    @Test("service categories are .discover rows carrying the provider + flatrate, gated by media type")
    func test_serviceCategories_shape() throws {
        let cats = DiscoveryCatalog.serviceCategories(serviceID: 1899, mediaTypes: [.movie], currentYear: 2026)
        #expect(cats.allSatisfy { $0.mediaType == .movie }, "a movies-only service yields no series rows")
        let first = try #require(cats.first)
        guard case .discover(let query) = first.source else { return #expect(Bool(false), "expected .discover") }
        #expect(query.watchProviders == [1899])
        #expect(query.monetization == [DiscoverQuery.Monetization.flatrate])
        #expect((query.voteCountGte ?? 0) > 0, "a vote floor is what makes a huge catalog browsable")

        let both = DiscoveryCatalog.serviceCategories(serviceID: 8, mediaTypes: [.movie, .tv], currentYear: 2026)
        #expect(Set(both.map(\.id)).count == both.count, "ids are unique so SwiftUI rows stay stable")
        #expect(both.allSatisfy {
            guard case .discover(let q) = $0.source else { return false }
            return q.watchProviders == [8] && q.monetization == [DiscoverQuery.Monetization.flatrate]
        }, "every row — head and tail — stays scoped to the service's subscription catalog")
    }

    /// Three sorts of one catalog isn't browsable, and next to an addon's Popular/New charts they read as
    /// restatements of each other. The tail is the tabs' own genre/recipe/decade/country feed, re-pointed.
    @Test("a service's rows go deeper than the three whole-catalog sorts")
    func test_serviceCategories_deepTail() {
        let cats = DiscoveryCatalog.serviceCategories(serviceID: 8, mediaTypes: [.movie], currentYear: 2026)
        #expect(cats.count > ServiceRowSort.allCases.count * 10, "got \(cats.count) rows")
        let titles = Set(cats.map(\.title))
        #expect(titles.contains("Action Movies"))
        #expect(titles.contains("1990s Movies"))
        #expect(titles.contains("Korean Movies"))
        // Recipe rows carry the media-type noun, so a service with films AND series doesn't show "Heist" twice.
        #expect(titles.contains("Heist Movies"))
        let both = DiscoveryCatalog.serviceCategories(serviceID: 8, mediaTypes: [.movie, .tv], currentYear: 2026)
        #expect(Set(both.map(\.title)).count == both.count, "no two rows on one page share a title")
    }

    @Test("taste floats the user's genres to the front of the service's catalog")
    func test_serviceCategories_preferredGenres() {
        let cats = DiscoveryCatalog.serviceCategories(serviceID: 8, mediaTypes: [.movie], currentYear: 2026,
                                                      preferredGenreIDs: [.movie: [27]])   // Horror
        let genreRows = cats.filter { $0.id.contains("-genre-") }
        #expect(genreRows.first?.title == "Horror Movies")
    }

    /// An addon serves a real chart and genuine arrivals for a service; TMDB can only sort its whole catalog
    /// by popularity and by release date. Where the addon covers the job, ours is dropped rather than sitting
    /// beside it as a near-duplicate.
    @Test("an addon's chart / arrivals row supersedes our approximation of the same job")
    func test_serviceRowSort_supersedes() {
        #expect(ServiceRowSort.popular.supersedes(addonRowTitle: "Popular on Netflix"))
        #expect(ServiceRowSort.popular.supersedes(addonRowTitle: "Trending on Netflix"))
        #expect(ServiceRowSort.newReleases.supersedes(addonRowTitle: "New on Netflix"))
        #expect(ServiceRowSort.newReleases.supersedes(addonRowTitle: "Recently added"))
        // Cross-job and unrelated titles leave our row standing.
        #expect(!ServiceRowSort.popular.supersedes(addonRowTitle: "New on Netflix"))
        #expect(!ServiceRowSort.newReleases.supersedes(addonRowTitle: "Popular on Netflix"))
        #expect(!ServiceRowSort.acclaimed.supersedes(addonRowTitle: "Popular on Netflix"))
        #expect(!ServiceRowSort.popular.supersedes(addonRowTitle: "Netflix Originals"))
    }

    @Test("the year floor reaches the query so service rows honour the recency setting")
    func test_serviceCategories_minYear() throws {
        let cats = DiscoveryCatalog.serviceCategories(serviceID: 8, mediaTypes: [.movie], currentYear: 2026,
                                                      minYear: 2010)
        guard case .discover(let query) = try #require(cats.first).source else {
            return #expect(Bool(false), "expected .discover")
        }
        #expect(query.releaseDateGte == "2010-01-01")
        #expect(!cats.contains { $0.title == "1990s Movies" }, "a decade wholly below the floor is dropped")
    }

    @Test("no row claims to be 'recently added' — TMDB has no added-date")
    func test_serviceCategories_noFalseArrivalsClaim() {
        let titles = DiscoveryCatalog.serviceCategories(serviceID: 8, mediaTypes: [.movie, .tv],
                                                        currentYear: 2026).map(\.title)
        #expect(!titles.contains { $0.lowercased().contains("added") })
        #expect(!titles.contains { $0.lowercased().contains("leaving") })
    }

    /// A catalog addon supplies its own "Popular"/"New" rows for the same service, so these must not reuse
    /// those words — two identically-titled sections on one screen is what the user actually hit.
    @Test("catalog row titles don't collide with an addon's chart rows")
    func test_serviceCategories_titlesDistinctFromAddonRows() {
        let cats = DiscoveryCatalog.serviceCategories(serviceID: 8, mediaTypes: [.movie], currentYear: 2026)
        let titles = Set(cats.map(\.title))
        #expect(!titles.contains("Popular"))
        #expect(!titles.contains("New"))
        #expect(titles.count == cats.count, "each row is distinctly titled")
        // "Critically Acclaimed" is the head's "Acclaimed Movies" row under a second name.
        #expect(!titles.contains("Critically Acclaimed"))
    }

    // MARK: - ServiceCatalog

    @Test("merging unions media types and keeps the most prominent identity")
    func test_serviceCatalog_merge() throws {
        let movies = ServiceCatalog(region: "FI", services: [
            WatchService(id: 8, name: "Netflix", logoPath: "/n.jpg", displayPriority: 5, mediaTypes: [.movie]),
            WatchService(id: 99, name: "Films Only", logoPath: nil, displayPriority: 7, mediaTypes: [.movie]),
        ])
        let series = ServiceCatalog(region: "FI", services: [
            WatchService(id: 8, name: "Netflix", logoPath: "/n.jpg", displayPriority: 1, mediaTypes: [.tv]),
        ])
        let merged = try #require(movies.merging(series))
        let netflix = merged.service(id: 8)
        #expect(netflix?.mediaTypes == [.movie, .tv])
        #expect(netflix?.displayPriority == 1)                 // the more prominent of the two
        #expect(merged.service(id: 99)?.mediaTypes == [.movie])
        #expect(merged.services(for: .tv).map(\.id) == [8])     // a films-only service isn't offered for series
    }

    /// The silent-orphan case: a pick is stored as a bare id, but which tier variant survives the fold depends
    /// on TMDB's `display_priority`, which can change between refreshes. Without variant matching, a pick made
    /// when the ads tier won would stop resolving once the primary tier won, and the service would just vanish
    /// from Home with no explanation.
    @Test("a pick referring to a folded variant still resolves")
    func test_serviceCatalog_resolvesFoldedVariant() async throws {
        let json = Data("""
        {"results":[
          {"provider_id":8,"provider_name":"Netflix","logo_path":"/n.jpg","display_priority":1},
          {"provider_id":1796,"provider_name":"Netflix Standard with Ads","logo_path":"/a.jpg","display_priority":9}
        ]}
        """.utf8)
        let mock = MockHTTPClient().on("/watch/providers/movie", .ok(json))
        let catalog = ServiceCatalog(region: "FI",
                                     services: try await client(mock).watchProviders(mediaType: .movie))
        #expect(catalog.services.count == 1)
        let netflix = try #require(catalog.services.first)
        #expect(netflix.id == 8)
        #expect(netflix.variantIDs == [1796])
        // Either id resolves to the same single service, and neither counts as unresolved.
        #expect(catalog.resolve([1796]).map(\.id) == [8])
        #expect(catalog.resolve([8]).map(\.id) == [8])
        #expect(catalog.resolve([8, 1796]).count == 1, "one service, not one per variant")
        #expect(catalog.unresolved([1796]).isEmpty)
    }

    @Test("a pick this region genuinely doesn't carry is reported as unresolved")
    func test_serviceCatalog_unresolvedPicks() {
        let catalog = ServiceCatalog(region: "FI", services: [
            WatchService(id: 8, name: "Netflix", logoPath: nil, displayPriority: 1, mediaTypes: [.movie]),
        ])
        #expect(catalog.unresolved([8, 350, 1899]) == [350, 1899])
        #expect(catalog.unresolved([8]).isEmpty)
    }

    /// A service picked in one region must not produce an empty shelf in another.
    @Test("resolve drops ids absent from this region and keeps display order")
    func test_serviceCatalog_resolveDropsForeignIDs() {
        let catalog = ServiceCatalog(region: "FI", services: [
            WatchService(id: 1899, name: "HBO Max", logoPath: nil, displayPriority: 3, mediaTypes: [.movie]),
            WatchService(id: 8, name: "Netflix", logoPath: nil, displayPriority: 1, mediaTypes: [.movie]),
        ])
        // 350 (Apple TV) isn't in this region's directory.
        #expect(catalog.resolve([350, 1899, 8]).map(\.id) == [8, 1899])   // display order, not picked order
        #expect(catalog.resolve([350]).isEmpty)
    }

    @Test("an empty catalog is a valid state, not an error")
    func test_serviceCatalog_emptyIsValid() {
        #expect(ServiceCatalog.empty.isEmpty)
        #expect(ServiceCatalog.empty.resolve([8]).isEmpty)
        #expect(ServiceCatalog.empty.service(id: 8) == nil)
    }

    @Test("a directory with no providers decodes to an empty list, not a throw")
    func test_watchProviders_emptyRegion() async throws {
        let mock = MockHTTPClient().on("/watch/providers/movie", .ok(Data(#"{"results":[]}"#.utf8)))
        #expect(try await client(mock).watchProviders(mediaType: .movie).isEmpty)
    }

    @Test("a malformed directory throws rather than yielding a half-built picker")
    func test_watchProviders_malformedThrows() async {
        let mock = MockHTTPClient().on("/watch/providers/movie", .ok(Data(#"{"nope":true}"#.utf8)))
        await #expect(throws: (any Error).self) {
            _ = try await client(mock).watchProviders(mediaType: .movie)
        }
    }

    @Test("catalog round-trips through Codable (the per-region defaults cache)")
    func test_serviceCatalog_codableRoundTrip() throws {
        let original = ServiceCatalog(region: "FI", services: [
            WatchService(id: 8, name: "Netflix", logoPath: "/n.jpg", displayPriority: 1, mediaTypes: [.movie, .tv]),
        ])
        let decoded = try JSONDecoder().decode(ServiceCatalog.self,
                                               from: try JSONEncoder().encode(original))
        #expect(decoded == original)
        #expect(decoded.service(id: 8)?.mediaTypes == [.movie, .tv])
    }
}

/// A mutable box so one client can be asked for different regions across requests.
private final class RegionBox: @unchecked Sendable {
    var value: String?
}
