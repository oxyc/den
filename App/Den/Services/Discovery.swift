import DenKit
import Foundation

/// A labelled carousel of titles (a Home row, a related row).
struct MediaRow: Identifiable, Equatable, Sendable {
    let id: String
    let heading: ShelfHeading
    let items: [MediaItem]
    var title: String { heading.fallback }
    /// A user-owned list (e.g. "My List") — rendered as-is, never run through the discovery visibility
    /// gate. Discovery rows leave this false.
    var owned: Bool = false

    init(id: String, title: String, items: [MediaItem], owned: Bool = false) {
        self.init(id: id, heading: .verbatim(title), items: items, owned: owned)
    }

    init(id: String, heading: ShelfHeading, items: [MediaItem], owned: Bool = false) {
        self.id = id; self.heading = heading; self.items = items; self.owned = owned
    }
}

/// Everything the detail page needs, fetched in parallel.
struct DetailBundle: Sendable {
    let detail: MediaDetail
    let credits: Credits
    let related: [MediaItem]
    let imdb: IMDbID?
    /// YouTube trailer key (nil if none) → the Trailer button opens the YouTube app.
    var trailerKey: String?
}

/// A country service-directory answer can still be useful when only TMDB's movie or TV request succeeds.
/// `complete == false` tells the store to keep its last-good half and leave an explicit retry available.
struct ServiceCatalogFetch: Sendable {
    let catalog: ServiceCatalog
    let complete: Bool
}

/// IMDb (OMDb) ratings for the detail page (M1-03). Returns the full
/// `Ratings` (score + vote count + RT/Metacritic), or nil when den-edge has none to give → the UI falls
/// back to the TMDB vote.
protocol RatingsProviding: Sendable {
    func ratings(for imdb: IMDbID) async -> Ratings?
}

/// Real OMDb-backed ratings (via `RatingsClient`, through den-edge); nothing kept / no entry / transport errors → nil
/// (TMDB fallback). Logs the reason instead of swallowing it silently, so a title showing no IMDb/RT/
/// Metacritic can be told apart from a broken key or a rate limit.
struct OMDbRatings: RatingsProviding {
    let client: RatingsClient
    func ratings(for imdb: IMDbID) async -> Ratings? {
        do {
            return try await client.ratings(for: imdb)
        } catch RatingsError.notFound {
            DenLog.shared.info(.ratings, "den-edge has no ratings for \(imdb.rawValue)")
            return nil
        } catch {
            DenLog.shared.warning(.ratings, "OMDb ratings failed for \(imdb.rawValue): \(error)")
            return nil
        }
    }
}

/// No IMDb ratings available → always TMDB fallback.
struct NoRatings: RatingsProviding {
    func ratings(for imdb: IMDbID) async -> Ratings? { nil }
}

/// doesthedogdie.com content warnings for the detail page (CW-01). Returns the title's warnings, or nil
/// when den-edge has none to give.
protocol ContentWarningsProviding: Sendable {
    func warnings(title: String, year: Int?, imdb: IMDbID) async -> ContentWarnings?
}

/// Real doesthedogdie-backed warnings (via `DoesTheDogDieClient`, through den-edge); nothing kept / no match /
/// transport errors → nil. Logged, not swallowed silently, so "no warnings shown" can be told apart from a broken
/// key or a rate limit.
struct DDDContentWarnings: ContentWarningsProviding {
    let client: DoesTheDogDieClient
    func warnings(title: String, year: Int?, imdb: IMDbID) async -> ContentWarnings? {
        do {
            return try await client.warnings(imdb: imdb)
        } catch DoesTheDogDieError.notFound {
            DenLog.shared.info(.addon, "den-edge has no content warnings for \(title) (\(imdb.rawValue))")
            return nil
        } catch {
            DenLog.shared.warning(.addon, "DTDD warnings failed for \(imdb.rawValue): \(error)")
            return nil
        }
    }
}

/// No content warnings.
struct NoContentWarnings: ContentWarningsProviding {
    func warnings(title: String, year: Int?, imdb: IMDbID) async -> ContentWarnings? { nil }
}

/// The app's discovery surface. Backed by the real `TMDBClient` in production and a
/// static mock under `--uitesting` (deterministic, offline XCUITests; TESTING §1).
protocol Discovery: Sendable {
    func homeRows() async throws -> [MediaRow]
    /// Home's spine, with the arrival-shaped rows scoped to the household's streaming services.
    ///
    /// A requirement rather than a plain extension method so the real `TMDBDiscovery` is actually dispatched to
    /// through `any Discovery`; the default implementation below ignores the ids, so every mock and test double
    /// keeps working untouched and "no services picked" keeps today's curated rows by construction.
    func homeRows(providerIDs: [Int]) async throws -> [MediaRow]
    /// Recipe rows for Home, fetched separately so they don't gate the core rows' first paint.
    func homeRecipeRows() async -> [MediaRow]
    /// Trending, paged. Home's trending shelf is the only "what's hot now" row left, so it has to keep
    /// loading — a heavy Hide-Watched user can lose most of a page to filtering, and a row that can't
    /// backfill just sits there stunted.
    func trending(_ mediaType: MediaType, _ window: TMDBClient.TrendingWindow, page: Int) async throws -> Page<MediaItem>
    func movies(_ catalog: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem>
    func series(_ catalog: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem>
    func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem]
    /// A typed `/discover` recipe (DT-A) — Explore recipe chips + Home recipe rows.
    func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem]
    /// The streaming services available in the user's region (SVC-1), merged across movie + series. Runtime and
    /// per-region by nature, so callers treat an empty catalog as "not available" and hide, never as an error.
    func watchServices() async throws -> ServiceCatalog
    /// The services available in ONE named country (SVC-2) — "add a service from another country". Separate
    /// from `watchServices()` because that one answers for the *current* region and reads it itself; this one
    /// is asked about a market the viewer is only browsing.
    func watchServices(country: String) async throws -> ServiceCatalog
    /// The same country fetch with completeness for backends that fan out over multiple upstream requests.
    func watchServicesResult(country: String) async throws -> ServiceCatalogFetch
    /// Every country a directory can be fetched for (SVC-2). Changes on the order of years, so callers cache.
    func watchProviderRegions() async throws -> [WatchRegion]
    /// "More Like This" recommendations for a title (paged) — drives the related row's infinite scroll.
    func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem]
    func search(_ query: String) async throws -> [SearchItem]
    /// Progressive search (PERF): yields the fast PRIMARY block (TMDB /search/multi)
    /// first so the grid paints in ~one network hop, then a second element with the full fused result (the
    /// semantic + addon tail and the "similar" splice, which need extra round-trips). Callers render each yield,
    /// last wins. The default impl yields `search()` once — a backend with no slow tail needn't split.
    func searchStream(_ query: String) -> AsyncThrowingStream<[SearchItem], Error>
    /// The same search as `searchStream`, but each element says whether the per-title details the results wait
    /// on (posters, localized titles, collections) have all landed. The search screen shows an unsettled
    /// snapshot at once, with cards that have no poster yet, and repaints as details land. The default marks every
    /// element of `searchStream` settled, so a backend with nothing to fetch per result need not override it.
    func searchSnapshots(_ query: String) -> AsyncThrowingStream<SearchSnapshot, Error>
    func detail(_ id: MediaIdentifier) async throws -> DetailBundle
    /// A title's age ratings by country, for the parental limit at the moment playback starts. A requirement so
    /// TMDBDiscovery reads just the detail request; the extension default (mocks) goes through `detail()`.
    func certifications(_ id: MediaIdentifier) async throws -> [String: String]
    /// Hydrate ONE tmdb id to its base `MediaItem` (poster-card fields only). A protocol requirement so it
    /// dispatches dynamically — TMDBDiscovery fetches JUST the title (one request), while the extension
    /// default (mocks) routes via the full `detail()`. This is the fan-out unit for "more like this".
    func mediaItem(for id: MediaIdentifier) async -> MediaItem?
    /// Artwork/rating fields observed by another linked device, fetched for a whole row in one request.
    func posterMetadata(for ids: [MediaIdentifier]) async -> [MediaIdentifier: TitleMetadataCacheClient.Metadata]
    func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry])
    /// Episodes of one season (M3-05) — drives the series episode picker.
    func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode]
    /// A movie's franchise (`belongs_to_collection`): the collection name + its member films.
    func collection(id: Int) async throws -> (name: String, items: [MediaItem])
    /// Whether the active profile's policy limits discovery to titles eligibility has been established for. Its lists
    /// then come from den-atlas alone; every TMDB-only list answers empty (`PolicyGatedDiscovery`), and a screen
    /// that would otherwise read an empty answer as a missing key says nothing is here instead.
    var restrictsToEligible: Bool { get }
    /// Search over sources that establish eligibility (den-atlas) alone. Requirement so the real backend, not the
    /// default, answers through `any Discovery`.
    func eligibleSearchStream(_ query: String) -> AsyncThrowingStream<[SearchItem], Error>
}

extension Discovery {
    func posterMetadata(for ids: [MediaIdentifier]) async -> [MediaIdentifier: TitleMetadataCacheClient.Metadata] {
        [:]
    }
    /// Fetch a title's details ahead of its page, for a poster focus rests on. The answer lands in the shared
    /// HTTP cache, so the page reads it from disk; a page opened while it is still in flight joins the same request
    /// (`CachingHTTPClient.sharedFetch`), which cancelling this caller does not stop. A failure is the page's to
    /// report when it is opened.
    func prefetchDetail(_ id: MediaIdentifier) async {
        _ = try? await detail(id)
    }

    var restrictsToEligible: Bool { false }
    /// Default: nothing establishes eligibility (mocks), so a restricted search finds nothing.
    func eligibleSearchStream(_ query: String) -> AsyncThrowingStream<[SearchItem], Error> {
        AsyncThrowingStream { $0.finish() }
    }

    /// Default: ignore the service scope and answer the unscoped spine. Every mock and test double keeps
    /// working untouched, and "this household picked no services" ends up on the same code path as "this
    /// backend cannot scope rows at all" — which is the behaviour Home had before scoping existed.
    func homeRows(providerIDs: [Int]) async throws -> [MediaRow] {
        try await homeRows()
    }

    /// One page of a shared shelf's list (`HomeDiscoveryCatalog.ShelfRequest`).
    func page(_ request: HomeDiscoveryCatalog.ShelfRequest, page: Int) async throws -> [MediaItem] {
        switch request {
        case .trending(let type, let window): try await trending(type, window, page: page).items
        case .discover(let query): try await discover(query, page: page)
        case .movies(let catalog): try await movies(catalog, page: page).items
        case .series(let catalog): try await series(catalog, page: page).items
        }
    }

    /// Resolve tmdb ids to `MediaItem`s for index-ANN "more like this" rows (DT-E) — bounded + order-
    /// preserving parallel detail fetches. A default impl so the mocks needn't override.
    func items(for ids: [MediaIdentifier], limit: Int = 8) async -> [MediaItem] {
        await orderedConcurrentMap(Array(ids.prefix(limit))) { await self.mediaItem(for: $0) }
    }
    /// atlas cards with their artwork, in atlas's order — the hydrator `AtlasIndex` runs over every row and filter
    /// page (`AppModel.artworkHydrator`). The published store carries no posters (#118), and every discovery
    /// surface hides a title without one, so a card that arrives bare is hydrated like any other id, through the
    /// per-session hydration cache. It keeps the corpus's primary genre, which genre shelves are gated on. A card
    /// already carrying a poster is kept as it came, and one TMDB cannot hydrate stays bare, and so hidden.
    func withArtwork(_ cards: [MediaItem]) async -> [MediaItem] {
        let bare = cards.filter { $0.posterPath == nil }.map(\.identifier)
        guard !bare.isEmpty else { return cards }
        let metadata = await posterMetadata(for: bare)
        let shared = cards.map { card in
            guard let value = metadata[card.identifier] else { return card }
            let source: RatingSource? = value.ratingSource.map { $0 == .tmdb ? .tmdb : .imdb }
            return card.withPosterMetadata(rating: value.rating, votes: value.voteCount,
                                           source: source, poster: value.posterPath)
        }
        let remaining = shared.filter { $0.posterPath == nil }.map(\.identifier)
        guard !remaining.isEmpty else { return shared }
        let hydrated = await items(for: remaining, limit: remaining.count)
        let byID = Dictionary(hydrated.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        return shared.map { card in
            guard let full = byID[card.identifier] else { return card }
            return MediaItem(identifier: full.identifier, title: full.title, overview: full.overview,
                             posterPath: full.posterPath, backdropPath: full.backdropPath,
                             voteAverage: full.voteAverage, releaseDate: full.releaseDate ?? card.releaseDate,
                             genreIDs: full.genreIDs.isEmpty ? card.genreIDs : full.genreIDs,
                             originalLanguage: full.originalLanguage ?? card.originalLanguage,
                             popularity: full.popularity, adult: full.adult, arrivesAt: full.arrivesAt,
                             ratingSource: full.ratingSource, voteCount: full.voteCount,
                             primaryGenre: card.primaryGenre ?? full.primaryGenre)
        }
    }
    /// Default ratings lookup (mocks): via the full detail bundle.
    func certifications(_ id: MediaIdentifier) async throws -> [String: String] {
        try await detail(id).detail.certifications
    }
    /// Default hydration (mocks / conformers that don't optimize): via the full detail bundle.
    func mediaItem(for id: MediaIdentifier) async -> MediaItem? {
        try? await detail(id).detail.asMediaItem
    }
    /// Default progressive search: one yield of the fully-fused `search()`. Backends without a slow semantic/
    /// addon tail (mocks) need not split — the caller's stream loop still works, it just paints once.
    func searchStream(_ query: String) -> AsyncThrowingStream<[SearchItem], Error> {
        AsyncThrowingStream { continuation in
            Task {
                do { continuation.yield(try await search(query)); continuation.finish() } catch { continuation.finish(throwing: error) }
            }
        }
    }
    func searchSnapshots(_ query: String) -> AsyncThrowingStream<SearchSnapshot, Error> {
        AsyncThrowingStream { continuation in
            let relay = Task {
                do {
                    for try await batch in searchStream(query) { continuation.yield(SearchSnapshot(items: batch, settled: true)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in relay.cancel() }
        }
    }
    /// Default: no trending (test stubs / a backend without the endpoint). An empty page means Home simply
    /// drops the shelf — `refilter` removes empty rows — rather than every conformer having to restate it.
    func trending(_ mediaType: MediaType, _ window: TMDBClient.TrendingWindow,
                  page: Int) async throws -> Page<MediaItem> {
        Page(items: [], page: 1, totalPages: 1)
    }

    /// Default: no franchise (mocks / backends without a collection endpoint).
    func collection(id: Int) async throws -> (name: String, items: [MediaItem]) { ("", []) }
    /// Default: no service directory (mocks / backends without the provider endpoint). Empty is a first-class
    /// state — the service surfaces hide rather than showing an empty shelf.
    func watchServices() async throws -> ServiceCatalog { .empty }
    /// Default: no directory for other countries either, so a mock needn't restate both.
    func watchServices(country: String) async throws -> ServiceCatalog { .empty }
    /// Existing backends return an all-or-nothing directory and are complete by construction.
    func watchServicesResult(country: String) async throws -> ServiceCatalogFetch {
        ServiceCatalogFetch(catalog: try await watchServices(country: country), complete: true)
    }
    /// Default: no country list. The picker then offers nothing to drill into rather than failing.
    func watchProviderRegions() async throws -> [WatchRegion] { [] }
}

/// Real TMDB-backed discovery. Fans out independent requests with `async let`
/// rather than awaiting them one after another.
