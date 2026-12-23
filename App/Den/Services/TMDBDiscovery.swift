import DenKit
import Foundation

/// The TMDB-backed `Discovery` implementation. Split from the protocol + the small
/// ratings/content-warning adapters it sits beside, which are their own concern.

struct TMDBDiscovery: Discovery {
    let client: TMDBClient
    /// Per-session hydration cache (semantic/similar neighbours and the titles' details share it).
    var hydrationCache = TitleHydrationCache()
    /// Per-session cache of the fully-fused search result, keyed by query (PERF #4). A repeat/backspace query —
    /// the common "search → open a title → back" loop — paints instantly instead of re-running the fan-out.
    /// Stores the UNFILTERED fused list; the caller re-applies watched/hidden filtering on each paint.
    var searchCache = SearchResultsCache()
    /// How long details landing after the first paint are gathered before the results repaint once for all of
    /// them, so a burst of posters is one redraw rather than one per poster.
    var landingCoalesce: Duration = .milliseconds(120)
    /// Semantic search source (FP-3): query text → int8 query vector (via the dataset addon's `/embed` →
    /// den-embed, the alignment rule) → on-device ANN → tmdb ids. nil when no bge-m3 dataset addon / query
    /// embed is available → search stays TMDB only, exactly as before (no regression).
    var semanticSearch: (@Sendable (String) async -> [MediaIdentifier])?
    /// Content-ANN neighbors of a matched title (FP-3): a title typed by name expands to films like it,
    /// spliced right after the exact match. nil → search doesn't add the "similar" block.
    var similarTitles: (@Sendable (MediaIdentifier) async -> [MediaIdentifier])?
    /// External search source (ADDON-03): fans a text query over installed addons that declared a searchable
    /// catalog (`extra:[{name:"search"}]`), returning their ranked metas as MediaItems. nil → no addon search;
    /// search stays TMDB only, exactly as before.
    var addonSearch: (@Sendable (String) async -> [MediaItem])?
    /// DT-I facet filter: the RAW query → the matching tmdb ids in rank order, from atlas
    /// (`/index/facets`). nil, or empty → attribute queries fall through to the normal title + semantic path.
    var facetFilter: (@Sendable (String) async throws -> [MediaIdentifier])?
    /// atlas's reading of the RAW query and its answer (`/index/query.json`): which lane the query takes
    /// (`SearchLane`), and the semantic lane's hits when that is general search over the same words. nil, or
    /// nil answers → every query takes the general lanes, and `semanticSearch` answers the semantic one.
    var atlasQuery: (@Sendable (String) async throws -> AtlasQueryAnswer?)?
    /// atlas's own title-name search (`den-titles`), already filtered by the active profile's policy. The one
    /// title-name lane a restricted profile has: TMDB multi-search and other addons' catalogs carry no maturity
    /// evidence.
    var atlasTitleSearch: (@Sendable (String) async throws -> [MediaIdentifier])?
    /// den-atlas's release dates for a series (`AiringClient`). Every episode list this discovery hands out goes
    /// through it, so the episode list, `AirWindow`, binge's next episode and season downloads read one date. nil,
    /// or no answer for the series, keeps TMDB's dates.
    var airing: AiringClient?

    func posterMetadata(for ids: [MediaIdentifier]) async -> [MediaIdentifier: TitleMetadataCacheClient.Metadata] {
        await client.cachedMetadata(for: ids)
    }

    /// Recipe rows (DT-A) — deterministic categories TMDB genres can't express. OFF the first-paint path: the
    /// model appends these after the core rows render (they were the long pole on Home's load). Fetched in
    /// parallel; a failed/empty recipe drops out (try? in recipeRow) so it never fails Home.
    func homeRecipeRows() async -> [MediaRow] {
        async let romcom = recipeRow("romantic-comedy")
        async let nordic = recipeRow("nordic-noir")
        async let police = recipeRow("police-procedural")
        return [await romcom, await nordic, await police].compactMap { $0 }
    }

    /// A recipe id → its row, or nil when the recipe is unknown / fetch fails / empty (never throws).
    private func recipeRow(_ id: String) async -> MediaRow? {
        guard let recipe = RecipeCatalog.recipe(id: id),
              let items = try? await client.discover(recipe.query).items, !items.isEmpty else { return nil }
        return MediaRow(id: "recipe-\(recipe.id)",
                        heading: .category("recipe", label: recipe.title,
                                           mediaType: recipe.query.mediaType, fallback: recipe.title),
                        items: items)
    }

    func movies(_ catalog: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> {
        try await client.movies(catalog, page: page)
    }
    func series(_ catalog: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> {
        try await client.series(catalog, page: page)
    }
    func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] {
        try await client.discover(genreID: genreID, mediaType: mediaType, page: page).items
    }
    func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] {
        try await client.discover(query, page: page).items
    }
    func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem] {
        try await client.recommendations(identifier, page: page).items
    }
    /// Both media types in parallel, then merged — a service that carries only movies (or only series) must
    /// still appear, tagged with what it actually has, so a picker never offers an empty shelf.
    ///
    /// The region is read ONCE here and passed down, so the label on the returned catalog can't disagree with
    /// the `watch_region` the requests actually used (the store keys its per-region cache on that label).
    func watchServices() async throws -> ServiceCatalog {
        try await watchServices(country: UserPreferences.effectiveWatchRegion() ?? "")
    }

    /// The same fetch for a country the viewer is only browsing (SVC-2). Takes the country explicitly rather
    /// than reading preferences, because "what does Sweden have" must not depend on where the viewer is.
    func watchServices(country: String) async throws -> ServiceCatalog {
        let result = try await watchServicesResult(country: country)
        guard result.complete else { throw URLError(.cannotLoadFromNetwork) }
        return result.catalog
    }

    /// Keep the useful media-type half if the other TMDB request fails. The country picker can paint it while
    /// retaining a retry, instead of throwing away both answers because one endpoint was briefly unavailable.
    func watchServicesResult(country: String) async throws -> ServiceCatalogFetch {
        let region = country.uppercased()
        async let movies = try? await client.watchProviders(mediaType: .movie, region: region)
        async let series = try? await client.watchProviders(mediaType: .tv, region: region)
        let (movieServices, seriesServices) = await (movies, series)
        guard movieServices != nil || seriesServices != nil else { throw URLError(.cannotLoadFromNetwork) }
        let movieCatalog = ServiceCatalog(region: region, services: movieServices ?? [])
        let seriesCatalog = ServiceCatalog(region: region, services: seriesServices ?? [])
        // Same region by construction, so the merge can't reject; either half remains a valid partial answer.
        return ServiceCatalogFetch(
            catalog: movieCatalog.merging(seriesCatalog) ?? movieCatalog,
            complete: movieServices != nil && seriesServices != nil)
    }

    /// The countries a directory can be fetched for (SVC-2). The protocol's default answers `[]` — fine for a
    /// mock, silently empty for the real backend — so this override is what makes the country list exist.
    func watchProviderRegions() async throws -> [WatchRegion] {
        try await client.watchProviderRegions()
    }

    func collection(id: Int) async throws -> (name: String, items: [MediaItem]) {
        try await client.collection(id)
    }
    /// Non-progressive search: the fully-fused final result (collects the stream's last element). Kept for
    /// callers/tests that want the whole list in one await; the UI uses `searchStream` for progressive paint.
    func search(_ query: String) async throws -> [SearchItem] {
        var last: [SearchItem] = []
        for try await batch in searchStream(query) { last = batch }
        return last
    }

    /// Search as every Apple client runs it (`TitleSearchEngine`), over this discovery's lanes. Built per use: the
    /// caches it keeps are the actors held here, so every search shares them.
    var searchEngine: TitleSearchEngine {
        TitleSearchEngine(client: client, hydrationCache: hydrationCache,
                          searchCache: searchCache, landingCoalesce: landingCoalesce,
                          semanticSearch: semanticSearch, similarTitles: similarTitles, addonSearch: addonSearch,
                          facetFilter: facetFilter, atlasQuery: atlasQuery, atlasTitleSearch: atlasTitleSearch)
    }

    /// Progressive search, as `TitleSearchEngine.snapshots` streams it.
    func searchSnapshots(_ query: String) -> AsyncThrowingStream<SearchSnapshot, Error> {
        searchEngine.snapshots(query)
    }

    /// Search for a restricted profile (`TitleSearchEngine.eligibleStream`).
    func eligibleSearchStream(_ query: String) -> AsyncThrowingStream<[SearchItem], Error> {
        searchEngine.eligibleStream(query)
    }

    /// Progressive search (PERF), as the plain item lists of `searchSnapshots`; the last one is the final result.
    func searchStream(_ query: String) -> AsyncThrowingStream<[SearchItem], Error> {
        let snapshots = searchSnapshots(query)
        return AsyncThrowingStream { continuation in
            let relay = Task {
                do {
                    for try await snapshot in snapshots { continuation.yield(snapshot.items) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in relay.cancel() }
        }
    }

    /// A cleaned query text + a trailing "(YYYY)" pulled out into `year` (SEARCH-01 Phase 0 / AC7).
    typealias NormalizedQuery = TMDBTitleSearch.NormalizedQuery

    /// Clean a raw search query for TMDB's strict matcher: NFC-normalize (TMDB indexes composed Unicode),
    /// collapse whitespace, and strip a trailing "(YYYY)" — TMDB `/search/multi` returns NOTHING for
    /// "Title (Year)" and ignores a year param, so the parenthesised year is extracted and routed to the
    /// per-type year-scoped search instead. A bare year that's part of the title ("Blade Runner 2049") is
    /// left alone — only a *parenthesised* trailing year is treated as a filter.
    static func normalizeQuery(_ query: String) -> NormalizedQuery {
        TMDBTitleSearch.normalize(query)
    }
    /// Hydrate a list of ids into drawable cards.
    ///
    /// There is no synced poster sidecar to bake a card from, and atlas's published store carries no posters
    /// (#118): bare ids (`/index/facets`, `/index/similar`, semantic search) and atlas's row and filter cards
    /// (`withArtwork`) all hydrate through TMDB like any other id, warmed by the per-title disk cache.
    func items(for ids: [MediaIdentifier], limit: Int = 8) async -> [MediaItem] {
        await searchEngine.items(for: ids, limit: limit)
    }
    func mediaItem(for id: MediaIdentifier) async -> MediaItem? {
        await searchEngine.mediaItem(for: id)
    }
    func detail(_ id: MediaIdentifier) async throws -> DetailBundle {
        let resolved = try await client.fullDetail(id)
        return DetailBundle(
            detail: resolved.detail,
            credits: resolved.credits,
            related: resolved.recommendations.items,
            imdb: resolved.externalIDs.imdb,
            trailerKey: resolved.trailerKey
        )
    }
    func certifications(_ id: MediaIdentifier) async throws -> [String: String] {
        try await client.detail(id).certifications
    }
    func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
        async let person = client.person(id)
        async let filmography = client.filmography(id)
        return (try await person, try await filmography)
    }
    func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] {
        let episodes = try await client.episodes(seriesID: seriesID, season: season)
        guard let airing else { return episodes }
        return await airing.applying(to: episodes, series: seriesID)
    }
}
