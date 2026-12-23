import DenKit
import Foundation

/// The one place a restricted profile's discovery is cut down to titles whose eligibility is established.
///
/// A TMDB list - trending, discover, a person's filmography, a title's recommendations, a franchise - carries no
/// maturity evidence, and cutting a page of it down afterwards leaves sparse, unpaged results. So under a
/// restricted policy those surfaces answer empty and the screens fall to their den-atlas sources, which filter
/// before they rank and page (`AtlasIndex`, with the same `AtlasPolicyScope`). Search is routed to
/// `eligibleSearchStream`. A single title's own lookups (detail, hydration, episodes, certifications) pass through:
/// they name a title already chosen, and the policy is enforced again where it is opened and played
/// (`AppModel.contentPolicyDecision`).
///
/// The policy is read on every call, so a profile switch takes effect on the next request.
struct PolicyGatedDiscovery: Discovery {
    let base: any Discovery
    let policy: AtlasPolicyScope

    /// DenKit's `DiscoveryAccess`, the rule the iPhone and Den Web gate on too.
    var restrictsToEligible: Bool { DiscoveryAccess(policy.current) == .eligibleOnly }

    private func withheld(_ what: String) {
        DenLog.shared.debug(.tmdb, "\(what) withheld: the active profile is restricted")
    }

    private var emptyPage: Page<MediaItem> { Page(items: [], page: 1, totalPages: 1) }

    // MARK: Withheld under a restricted policy

    func homeRows() async throws -> [MediaRow] {
        if restrictsToEligible { withheld("home rows"); return [] }
        return try await base.homeRows()
    }

    func homeRows(providerIDs: [Int]) async throws -> [MediaRow] {
        if restrictsToEligible { withheld("home rows"); return [] }
        return try await base.homeRows(providerIDs: providerIDs)
    }

    func homeRecipeRows() async -> [MediaRow] {
        if restrictsToEligible { withheld("recipe rows"); return [] }
        return await base.homeRecipeRows()
    }

    func trending(_ mediaType: MediaType, _ window: TMDBClient.TrendingWindow,
                  page: Int) async throws -> Page<MediaItem> {
        if restrictsToEligible { withheld("trending"); return emptyPage }
        return try await base.trending(mediaType, window, page: page)
    }

    func movies(_ catalog: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> {
        if restrictsToEligible { withheld("movie list"); return emptyPage }
        return try await base.movies(catalog, page: page)
    }

    func series(_ catalog: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> {
        if restrictsToEligible { withheld("series list"); return emptyPage }
        return try await base.series(catalog, page: page)
    }

    func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] {
        if restrictsToEligible { withheld("discover"); return [] }
        return try await base.discover(genreID: genreID, mediaType: mediaType, page: page)
    }

    func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] {
        if restrictsToEligible { withheld("discover"); return [] }
        return try await base.discover(query, page: page)
    }

    func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem] {
        if restrictsToEligible { withheld("recommendations"); return [] }
        return try await base.recommendations(identifier, page: page)
    }

    func collection(id: Int) async throws -> (name: String, items: [MediaItem]) {
        if restrictsToEligible { withheld("collection"); return ("", []) }
        return try await base.collection(id: id)
    }

    /// The person stays (a cast page is a name and a biography); their filmography does not.
    func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
        let found = try await base.person(id)
        guard restrictsToEligible else { return found }
        withheld("filmography")
        return (found.person, [])
    }

    /// The title itself passes; the recommendations riding on its bundle do not.
    func detail(_ id: MediaIdentifier) async throws -> DetailBundle {
        let bundle = try await base.detail(id)
        guard restrictsToEligible else { return bundle }
        return DetailBundle(detail: bundle.detail, credits: bundle.credits, related: [], imdb: bundle.imdb,
                            trailerKey: bundle.trailerKey)
    }

    func search(_ query: String) async throws -> [SearchItem] {
        guard restrictsToEligible else { return try await base.search(query) }
        var last: [SearchItem] = []
        for try await batch in base.eligibleSearchStream(query) { last = batch }
        return last
    }

    func searchStream(_ query: String) -> AsyncThrowingStream<[SearchItem], Error> {
        restrictsToEligible ? base.eligibleSearchStream(query) : base.searchStream(query)
    }

    func searchSnapshots(_ query: String) -> AsyncThrowingStream<SearchSnapshot, Error> {
        guard restrictsToEligible else { return base.searchSnapshots(query) }
        let eligible = base.eligibleSearchStream(query)
        return AsyncThrowingStream { continuation in
            let relay = Task {
                do {
                    for try await batch in eligible { continuation.yield(SearchSnapshot(items: batch, settled: true)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in relay.cancel() }
        }
    }

    func eligibleSearchStream(_ query: String) -> AsyncThrowingStream<[SearchItem], Error> {
        base.eligibleSearchStream(query)
    }

    // MARK: Passed through

    func watchServices() async throws -> ServiceCatalog { try await base.watchServices() }
    func watchServices(country: String) async throws -> ServiceCatalog { try await base.watchServices(country: country) }
    func watchServicesResult(country: String) async throws -> ServiceCatalogFetch {
        try await base.watchServicesResult(country: country)
    }
    func watchProviderRegions() async throws -> [WatchRegion] { try await base.watchProviderRegions() }
    func certifications(_ id: MediaIdentifier) async throws -> [String: String] {
        try await base.certifications(id)
    }
    func mediaItem(for id: MediaIdentifier) async -> MediaItem? { await base.mediaItem(for: id) }
    func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] {
        try await base.episodes(seriesID: seriesID, season: season)
    }
}
