import Foundation
// swiftlint:disable file_length

/// Everything the title screen needs from TMDB, decoded from one appended detail response.
/// The smaller `detail` APIs remain available for poster-card hydration.
public struct TMDBDetailBundle: Sendable {
    public let detail: MediaDetail
    public let externalIDs: ExternalIDs
    public let credits: Credits
    public let recommendations: Page<MediaItem>
    public let trailerKey: String?
    /// The appended provider object was present and decoded. `true` with an empty provider list is an
    /// authoritative empty result for the selected region; `false` is partial enrichment failure.
    public let watchProvidersResolved: Bool

    /// Preserve the already-decoded primary bundle while replacing only a recovered provider append.
    /// This lets retained mobile detail views reopen with the durable recovery instead of repeating a failed
    /// appended response for the retention lifetime.
    public func replacingWatchProviders(_ providers: [WatchProvider]) -> TMDBDetailBundle {
        TMDBDetailBundle(
            detail: detail.replacingWatchProviders(providers), externalIDs: externalIDs, credits: credits,
            recommendations: recommendations, trailerKey: trailerKey, watchProvidersResolved: true
        )
    }
}

/// Headless-testable TMDB client over the injected `HTTPClient` seam (M1-01).
/// Discovery is Den's headline, so this is the exemplar: search, catalogs, detail,
/// credits, the IMDb bridge (`external_ids`), recommendations/similar, people.
///
/// In v1 the API key is the user's own (BYO). The client keeps no cache of its own: the app
/// wraps its `HTTPClient` in a `CachingHTTPClient`, so den-edge's `max-age` and revalidation decide freshness, and
/// a stale copy stands in for a failing origin within its stale-if-error window.
/// This exemplar keeps its typed request/decode surface together; transport diagnostics live in a sibling.
public final class TMDBClient: Sendable { // swiftlint:disable:this type_body_length
    private struct FilmographyKey: Hashable {
        let department: String
        let identifier: MediaIdentifier
    }

    private let http: any HTTPClient
    /// Read **live** on every request, not baked in — so a key set at runtime (companion sync / Settings)
    /// applies to this client immediately, with no rebuild/relaunch. See the closure `init`.
    private let apiKey: @Sendable () -> String
    private let baseURL: URL
    /// den-edge's TMDB (`<edge>/tmdb/3`), asked first when set: it lends the household's key and keeps every answer
    /// for every device. `apiKey` then only asks TMDB itself when den-edge can't answer.
    private let edge: URL?
    /// Proof that this device holds a library on den-edge. Read live because the library is created/joined after
    /// launch; attached only to the edge request, never to api.themoviedb.org.
    private let member: @Sendable () -> LibraryWire.Keys?
    /// Read for poster metadata other clients observed; written only with answers fetched from TMDB directly.
    private let metadataCache: TitleMetadataCacheClient?
    /// Every TMDB transport diagnostic fans out through this logger only after its route is identity-free.
    private let diagnostics: DenLog
    private let decoder: JSONDecoder
    /// ISO-3166 country for the region-scoped requests: now-playing/upcoming release windows, the
    /// certification pick, watch-provider availability, and `watch_region` on a service `discover`.
    /// nil → TMDB's default (US dates).
    ///
    /// Read **live** per request (like `apiKey`) so a region chosen in Settings applies immediately — a
    /// baked-in value would keep serving the launch-time region even through `rebuildDiscovery`.
    private let regionProvider: @Sendable () -> String?
    private var region: String? { regionProvider() }
    /// Read once per request; English omits the parameter to retain the existing warm cache namespace.
    private let languageProvider: @Sendable () -> InterfaceLanguage
    /// The active profile's policy, read per request. Under `DiscoveryAccess.eligibleOnly` every title list - search,
    /// catalogs, trending, discover, recommendations, a franchise, a filmography - answers empty without a request,
    /// since none carries maturity evidence; a single title's lookups pass. nil lists everything.
    private let discoveryPolicy: AtlasPolicyScope?

    /// Whether title lists are withheld for the profile asking now.
    public var withholdsTitleLists: Bool {
        discoveryPolicy.map { DiscoveryAccess($0.current) == .eligibleOnly } ?? false
    }

    private static let withheldPage = Page<MediaItem>(items: [], page: 1, totalPages: 1)

    /// A fixed key (tests / one-shot validation). Wraps it as a constant provider.
    public convenience init(
        httpClient: any HTTPClient,
        apiKey: String,
        region: String? = nil,
        language: InterfaceLanguage = .english,
        baseURL: URL = URL(string: "https://api.themoviedb.org/3")!,
        diagnostics: DenLog = .shared
    ) {
        self.init(httpClient: httpClient, apiKey: { apiKey }, region: { region },
                  language: { language }, baseURL: baseURL, diagnostics: diagnostics)
    }

    /// A live key + region provider — both read fresh per request, so setting either applies at once.
    public init(
        httpClient: any HTTPClient,
        apiKey: @escaping @Sendable () -> String,
        region: @escaping @Sendable () -> String? = { nil },
        language: @escaping @Sendable () -> InterfaceLanguage = { .english },
        baseURL: URL = URL(string: "https://api.themoviedb.org/3")!,
        edge: URL? = nil,
        member: @escaping @Sendable () -> LibraryWire.Keys? = { nil },
        metadataCache: TitleMetadataCacheClient? = nil,
        discoveryPolicy: AtlasPolicyScope? = nil,
        diagnostics: DenLog = .shared
    ) {
        self.http = httpClient
        self.apiKey = apiKey
        self.regionProvider = region
        self.languageProvider = language
        self.baseURL = baseURL
        self.edge = edge
        self.member = member
        self.metadataCache = metadataCache
        self.discoveryPolicy = discoveryPolicy
        self.diagnostics = diagnostics
        self.decoder = .tmdb
    }

    // MARK: - Search

    /// `/search/multi` — movies, series, and people in one ranked list (fuzzy on
    /// TMDB's side). `include_adult=false` by default (parental, CC-12).
    public func searchMulti(query: String, page: Int = 1, includeAdult: Bool = false) async throws -> Page<SearchItem> {
        if withholdsTitleLists { return Page(items: [], page: 1, totalPages: 1) }
        let data = try await get("/search/multi", [
            "query": query, "page": String(page), "include_adult": includeAdult ? "true" : "false",
        ])
        let paged = try decode(TMDBWire.Paged<TMDBWire.MultiItem>.self, data)
        return Page(items: paged.results.compactMap { $0.toSearchItem() },
                    page: paged.page, totalPages: paged.totalPages)
    }

    /// `/search/movie` scoped by release year (`primary_release_year`) — `/search/multi` ignores the
    /// year, so a query that carried a trailing "(YYYY)" routes here for exact-year disambiguation (SEARCH-01).
    public func searchMovies(query: String, year: Int, page: Int = 1, includeAdult: Bool = false) async throws -> Page<MediaItem> {
        if withholdsTitleLists { return Self.withheldPage }
        let data = try await get("/search/movie", [
            "query": query, "primary_release_year": String(year),
            "page": String(page), "include_adult": includeAdult ? "true" : "false",
        ])
        return try await mapMovies(data)
    }

    /// `/search/tv` scoped by first-air year (`first_air_date_year`) — the series counterpart of `searchMovies`.
    public func searchSeries(query: String, year: Int, page: Int = 1, includeAdult: Bool = false) async throws -> Page<MediaItem> {
        if withholdsTitleLists { return Self.withheldPage }
        let data = try await get("/search/tv", [
            "query": query, "first_air_date_year": String(year),
            "page": String(page), "include_adult": includeAdult ? "true" : "false",
        ])
        return try await mapSeries(data)
    }

    // MARK: - Catalogs

    public enum MovieCatalog: String, Sendable { case popular, topRated = "top_rated", upcoming, nowPlaying = "now_playing" }
    public enum SeriesCatalog: String, Sendable { case popular, topRated = "top_rated", onTheAir = "on_the_air", airingToday = "airing_today" }
    public enum TrendingWindow: String, Sendable { case day, week }

    public func movies(_ catalog: MovieCatalog, page: Int = 1) async throws -> Page<MediaItem> {
        if withholdsTitleLists { return Self.withheldPage }
        var query = ["page": String(page)]
        // Region only affects the theatrically-scheduled catalogs (per-country release windows) — without
        // it everyone sees US dates. Popular/top-rated are ~global, so leaving them region-free keeps
        // their cache shared across regions.
        if let region, catalog == .nowPlaying || catalog == .upcoming { query["region"] = region }
        let data = try await get("/movie/\(catalog.rawValue)", query)
        return try await mapMovies(data)
    }

    public func series(_ catalog: SeriesCatalog, page: Int = 1) async throws -> Page<MediaItem> {
        if withholdsTitleLists { return Self.withheldPage }
        let data = try await get("/tv/\(catalog.rawValue)", ["page": String(page)])
        return try await mapSeries(data)
    }

    /// `/trending/{movie|tv}/{day|week}`.
    public func trending(_ mediaType: MediaType, _ window: TrendingWindow = .week, page: Int = 1) async throws -> Page<MediaItem> {
        precondition(mediaType != .person, "trending people is out of scope")
        if withholdsTitleLists { return Self.withheldPage }
        let data = try await get("/trending/\(mediaType.pathSegment)/\(window.rawValue)", ["page": String(page)])
        return mediaType == .movie ? try await mapMovies(data) : try await mapSeries(data)
    }

    /// `/discover/{movie|tv}` from a typed `DiscoverQuery` (DT-A) — drives the recipe rows/chips and the
    /// personalized "Because you watch …" rows. Carries genres (AND/OR), keywords, `without_genres`,
    /// language/country, vote floor + sort.
    ///
    /// Service filters (`with_watch_providers` / `with_watch_monetization_types`) additionally need a
    /// `watch_region`, which lives on the client — TMDB silently ignores both without it, so the pairing is
    /// enforced here rather than trusted to every call site. With no region known, the service filter is
    /// dropped instead of issuing a query that would quietly return the unfiltered universe.
    public func discover(_ query: DiscoverQuery, page: Int = 1) async throws -> Page<MediaItem> {
        precondition(query.mediaType != .person, "discover requires movie or tv")
        if withholdsTitleLists { return Self.withheldPage }
        var params = query.parameters()
        params["page"] = String(page)
        if params["with_watch_providers"] != nil || params["with_watch_monetization_types"] != nil {
            // The query's explicit market wins over the client's own — that override is the only way to ask
            // "what does this service carry in Sweden" from a viewer who is not in Sweden (SVC-2).
            if let region = query.watchRegion?.uppercased() ?? region {
                params["watch_region"] = region
            } else {
                params["with_watch_providers"] = nil
                params["with_watch_monetization_types"] = nil
            }
        }
        let data = try await get("/discover/\(query.mediaType.pathSegment)", params)
        return query.mediaType == .movie ? try await mapMovies(data) : try await mapSeries(data)
    }

    /// `/watch/providers/{movie|tv}` — the streaming services that exist in a region, JustWatch-sourced via
    /// TMDB. This is the directory that lets a service picker exist without any service name, id, or logo
    /// compiled into the app: ids are JustWatch's and differ per region, so they are never hardcoded.
    ///
    /// Runtime + per-region by nature (unlike the bundled `GenreCatalog`), so callers must have an offline
    /// story — see `ServiceCatalog`.
    ///
    /// `region` is explicit rather than read from the client's provider: a caller assembling one catalog from
    /// two calls must pin the region across both, or a change mid-flight yields a catalog labelled with one
    /// region and populated from another. Pass nil to use the client's current region.
    public func watchProviders(mediaType: MediaType, region explicitRegion: String? = nil) async throws -> [WatchService] {
        precondition(mediaType != .person, "watch providers require movie or tv")
        var params: [String: String] = [:]
        if let resolved = explicitRegion ?? region, !resolved.isEmpty { params["watch_region"] = resolved }
        let data = try await get("/watch/providers/\(mediaType.pathSegment)", params)
        let wire = try decode(TMDBWire.WatchProviderList.self, data)
        return TMDBWire.services(wire, mediaType: mediaType, region: explicitRegion ?? region)
    }

    /// `/watch/providers/regions` — every country a directory can be fetched for (139 of them), so
    /// "add a service from another country" (SVC-2) can offer real markets rather than a hardcoded shortlist.
    /// Changes on the order of years, so callers cache it.
    public func watchProviderRegions() async throws -> [WatchRegion] {
        let data = try await get("/watch/providers/regions", [:])
        return TMDBWire.regions(try decode(TMDBWire.WatchRegionList.self, data))
    }

    /// Back-compat single-genre call (`Discovery` still uses it for the genre rows) → a `DiscoverQuery`.
    public func discover(genreID: Int, mediaType: MediaType, page: Int = 1) async throws -> Page<MediaItem> {
        try await discover(DiscoverQuery(mediaType: mediaType, genres: [genreID]), page: page)
    }

    /// The title's TMDB keywords (DT-A; the classification pipeline's grounding signal). `/{type}/{id}/keywords`
    /// — movies key the list `keywords`, TV keys it `results`; both decode via `KeywordsResponse`.
    public func keywords(_ identifier: MediaIdentifier) async throws -> [Keyword] {
        let data = try await get("/\(identifier.mediaType.pathSegment)/\(identifier.id.rawValue)/keywords", [:])
        return try decode(TMDBWire.KeywordsResponse.self, data).keywords.map { Keyword(id: $0.id, name: $0.name) }
    }

    // MARK: - Detail / credits / bridge

    /// Lightweight title hydration for poster walls. This deliberately makes the plain detail request and
    /// decodes only card fields; using `detail(_:)` here appends every region's watch-provider payload and
    /// certifications, then decodes seasons/companies/etc. before a poster can appear.
    public func item(_ identifier: MediaIdentifier) async throws -> MediaItem {
        try await card(identifier).item
    }

    /// `item(_:)` with the movie's TMDB collection id from the same response, for search's franchise clustering.
    public func card(_ identifier: MediaIdentifier) async throws -> (item: MediaItem, collectionID: Int?) {
        guard identifier.mediaType != .person else {
            throw TMDBError.decoding("item(_:) requires a movie or tv identifier")
        }
        let data = try await get("/\(identifier.mediaType.pathSegment)/\(identifier.id.rawValue)", [:])
        let wire = try decode(TMDBWire.CardDetail.self, data)
        return (wire.toItem(identifier.mediaType), wire.belongsToCollection?.id)
    }

    public func detail(_ identifier: MediaIdentifier) async throws -> MediaDetail {
        try await detailWithExternalIDs(identifier).detail
    }

    /// Detail plus the TMDB↔IMDb bridge from one response. Movies carry `imdb_id` at the top level; series
    /// expose it only through `append_to_response=external_ids`. `externalIDs(_:)` remains for callers that
    /// start from an id alone (stream/trailer resolution) and therefore have no detail request to share.
    public func detailWithExternalIDs(_ identifier: MediaIdentifier) async throws
        -> (detail: MediaDetail, externalIDs: ExternalIDs) {
        // Fold the age certification, streaming-provider list, and (for TV) IMDb bridge into ONE detail
        // request. Appending external_ids to movies would be redundant because their detail body already has it.
        let cert = identifier.mediaType == .movie ? "release_dates" : "content_ratings"
        let appended = identifier.mediaType == .tv
            ? "\(cert),watch/providers,external_ids"
            : "\(cert),watch/providers"
        let data = try await get("/\(identifier.mediaType.pathSegment)/\(identifier.id.rawValue)",
                                 ["append_to_response": appended])
        let providers = TMDBWire.pickWatchProviders(
            (try? decode(TMDBWire.WatchProvidersWrapper.self, data))?.watchProviders, region: region)
        switch identifier.mediaType {
        case .movie:
            let wire = try decode(TMDBWire.MovieDetail.self, data)
            return (wire.toDetail(region: region, watchProviders: providers),
                    ExternalIDs(imdb: IMDbID(wire.imdbId)))
        case .tv:
            let wire = try decode(TMDBWire.TVDetail.self, data)
            return (wire.toDetail(region: region, watchProviders: providers),
                    wire.externalIds?.toExternalIDs() ?? ExternalIDs(imdb: nil))
        case .person: throw TMDBError.decoding("detail(_:) requires a movie or tv identifier")
        }
    }

    /// The title-screen bundle from one TMDB request. TMDB executes each named subresource server-side and
    /// returns it under its endpoint name, avoiding three additional client round trips on a cold detail open.
    /// Credits and recommendations retain their existing hard-failure semantics; videos remain best-effort so
    /// a malformed or unavailable trailer payload cannot prevent the rest of the page from opening.
    /// `region` is explicit for retained detail callers: the authority key and provider/certification selection
    /// then name one immutable region even if another live-region consumer changes while this request is in flight.
    public func fullDetail(_ identifier: MediaIdentifier, region explicitRegion: String? = nil) async throws
        -> TMDBDetailBundle {
        let certification: String
        switch identifier.mediaType {
        case .movie: certification = "release_dates"
        case .tv: certification = "content_ratings"
        case .person: throw TMDBError.decoding("fullDetail(_:) requires a movie or tv identifier")
        }

        var appended = [certification, "watch/providers"]
        if identifier.mediaType == .tv { appended.append("external_ids") }
        appended += ["credits", "recommendations", "videos"]

        let data = try await get("/\(identifier.mediaType.pathSegment)/\(identifier.id.rawValue)",
                                 ["append_to_response": appended.joined(separator: ",")])
        let providerAppend = try? decode(TMDBWire.WatchProvidersWrapper.self, data).watchProviders
        let providers = TMDBWire.pickWatchProviders(providerAppend, region: explicitRegion ?? region)

        switch identifier.mediaType {
        case .movie:
            let detail = try decode(TMDBWire.MovieDetail.self, data)
            let append = try decode(TMDBWire.FullDetailAppend<TMDBWire.MovieListItem>.self, data)
            return TMDBDetailBundle(
                detail: detail.toDetail(region: explicitRegion ?? region, watchProviders: providers),
                externalIDs: ExternalIDs(imdb: IMDbID(detail.imdbId)),
                credits: append.credits.toCredits(),
                recommendations: bundled(Page(items: append.recommendations.results.map { $0.toItem() },
                                              page: append.recommendations.page,
                                              totalPages: append.recommendations.totalPages)),
                trailerKey: append.videos?.bestYouTubeTrailerKey,
                watchProvidersResolved: providerAppend != nil)
        case .tv:
            let detail = try decode(TMDBWire.TVDetail.self, data)
            let append = try decode(TMDBWire.FullDetailAppend<TMDBWire.TVListItem>.self, data)
            return TMDBDetailBundle(
                detail: detail.toDetail(region: explicitRegion ?? region, watchProviders: providers),
                externalIDs: detail.externalIds?.toExternalIDs() ?? ExternalIDs(imdb: nil),
                credits: append.credits.toCredits(),
                recommendations: bundled(Page(items: append.recommendations.results.map { $0.toItem() },
                                              page: append.recommendations.page,
                                              totalPages: append.recommendations.totalPages)),
                trailerKey: append.videos?.bestYouTubeTrailerKey,
                watchProvidersResolved: providerAppend != nil)
        case .person:
            // Rejected above, before performing a request.
            throw TMDBError.decoding("fullDetail(_:) requires a movie or tv identifier")
        }
    }

    /// The title passes; the recommendations riding on its bundle are a title list like any other. The request is
    /// left unchanged so every profile shares its cached answer.
    private func bundled(_ recommendations: Page<MediaItem>) -> Page<MediaItem> {
        withholdsTitleLists ? Self.withheldPage : recommendations
    }

    /// A movie's franchise (`belongs_to_collection`): the collection's name + its member films.
    public func collection(_ id: Int) async throws -> (name: String, items: [MediaItem]) {
        if withholdsTitleLists { return ("", []) }
        let data = try await get("/collection/\(id)", [:])
        let dto = try decode(TMDBWire.CollectionResponse.self, data)
        let items = dto.parts.map { $0.toItem() }.sorted {
            let lhs = $0.releaseDate ?? .distantFuture
            let rhs = $1.releaseDate ?? .distantFuture
            if lhs != rhs { return lhs < rhs }
            if $0.title != $1.title { return $0.title < $1.title }
            return $0.tmdbID.rawValue < $1.tmdbID.rawValue
        }.uniqued(by: { $0.identifier })
        return (dto.name, items)
    }

    public func credits(_ identifier: MediaIdentifier) async throws -> Credits {
        let data = try await get("/\(identifier.mediaType.pathSegment)/\(identifier.id.rawValue)/credits", [:])
        return try decode(TMDBWire.CreditsResponse.self, data).toCredits()
    }

    /// The TMDB↔IMDb bridge. Missing `imdb_id` → `ExternalIDs(imdb: nil)` (no throw).
    public func externalIDs(_ identifier: MediaIdentifier) async throws -> ExternalIDs {
        let data = try await get("/\(identifier.mediaType.pathSegment)/\(identifier.id.rawValue)/external_ids", [:])
        return try decode(TMDBWire.ExternalIDsResponse.self, data).toExternalIDs()
    }

    /// `/{movie,tv}/{id}/videos` → the best YouTube trailer key (nil if none).
    public func trailerKey(_ identifier: MediaIdentifier) async throws -> String? {
        let data = try await get("/\(identifier.mediaType.pathSegment)/\(identifier.id.rawValue)/videos", [:])
        return try decode(TMDBWire.VideosResponse.self, data).bestYouTubeTrailerKey
    }

    public func recommendations(_ identifier: MediaIdentifier, page: Int = 1) async throws -> Page<MediaItem> {
        try await related(identifier, "recommendations", page)
    }

    public func similar(_ identifier: MediaIdentifier, page: Int = 1) async throws -> Page<MediaItem> {
        try await related(identifier, "similar", page)
    }

    private func related(_ identifier: MediaIdentifier, _ kind: String, _ page: Int) async throws -> Page<MediaItem> {
        if withholdsTitleLists { return Self.withheldPage }
        let data = try await get("/\(identifier.mediaType.pathSegment)/\(identifier.id.rawValue)/\(kind)", ["page": String(page)])
        return identifier.mediaType == .movie ? try await mapMovies(data) : try await mapSeries(data)
    }

    /// Episodes of one season (`/tv/{id}/season/{n}`).
    public func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] {
        let data = try await get("/tv/\(seriesID.rawValue)/season/\(season)", [:])
        return try decode(TMDBWire.SeasonDetail.self, data).episodes.map { $0.toEpisode() }
    }

    // MARK: - People

    public func person(_ id: TMDBID) async throws -> Person {
        let data = try await get("/person/\(id.rawValue)", [:])
        return try decode(TMDBWire.PersonDetail.self, data).toPerson()
    }

    /// `/person/{id}/combined_credits` → their filmography, newest first and deduped within a department.
    /// A title remains in both tabs when the person acted in and directed/produced the same work.
    public func filmography(_ id: TMDBID) async throws -> [FilmographyEntry] {
        if withholdsTitleLists { return [] }
        let data = try await get("/person/\(id.rawValue)/combined_credits", [:])
        let response = try decode(TMDBWire.CombinedCreditsResponse.self, data)
        let entries = (response.cast + response.crew).compactMap { $0.toEntry() }
        return entries.sorted(by: filmographyComesBefore).uniqued(by: {
            FilmographyKey(department: $0.department, identifier: $0.item.identifier)
        })
    }

    private func filmographyComesBefore(_ lhs: FilmographyEntry, _ rhs: FilmographyEntry) -> Bool {
        let lhsDate = lhs.item.releaseDate ?? .distantPast
        let rhsDate = rhs.item.releaseDate ?? .distantPast
        if lhsDate != rhsDate { return lhsDate > rhsDate }
        if lhs.item.title != rhs.item.title { return lhs.item.title < rhs.item.title }
        if lhs.item.mediaType != rhs.item.mediaType {
            return lhs.item.mediaType.rawValue < rhs.item.mediaType.rawValue
        }
        if lhs.item.tmdbID != rhs.item.tmdbID {
            return lhs.item.tmdbID.rawValue < rhs.item.tmdbID.rawValue
        }
        if lhs.department != rhs.department { return lhs.department < rhs.department }
        return lhs.role < rhs.role
    }

    /// The person's notable films (SEARCH-01 actor expansion). Unlike `filmography` (newest-first, for the
    /// Person page) this ranks by TMDB popularity, so a name search leads with the actor's famous roles.
    /// combined_credits already carries posters, so the results render without per-id hydration. `limit` nil
    /// (the default) returns their WHOLE body of work — a name search shows the full filmography like the Person
    /// page, not a capped teaser ("results should feel endless — don't cap").
    public func notableFilms(_ id: TMDBID, limit: Int? = nil) async throws -> [MediaItem] {
        if withholdsTitleLists { return [] }
        let data = try await get("/person/\(id.rawValue)/combined_credits", [:])
        let response = try decode(TMDBWire.CombinedCreditsResponse.self, data)
        // Acting roles minus "Self"/guest cameos, plus authored works (director/writer) so the expansion also
        // works for filmmakers — not the producer credits that would surface films the person isn't in.
        let cast = response.cast.filter { !$0.isSelfOrGuestSpot }
        let authored = response.crew.filter { $0.job == "Director" || $0.job == "Writer" }
        let ranked = (cast + authored)
            .sorted { $0.notability > $1.notability }
            .compactMap { $0.toEntry()?.item }
            .uniqued(by: { $0.identifier })
        return limit.map { Array(ranked.prefix($0)) } ?? ranked
    }

    // MARK: - Mapping helpers

    // Decode + map off the caller's actor (AUD-09 / V2-28) — JSON decode + element mapping is
    // CPU-bound and shouldn't run on whoever awaited (a @MainActor view model), so make it explicit
    // rather than relying on language-mode accident.
    @concurrent
    private func mapMovies(_ data: Data) async throws -> Page<MediaItem> {
        let paged = try decode(TMDBWire.Paged<TMDBWire.MovieListItem>.self, data)
        return Page(items: paged.results.map { $0.toItem() }, page: paged.page, totalPages: paged.totalPages)
    }
    @concurrent
    private func mapSeries(_ data: Data) async throws -> Page<MediaItem> {
        let paged = try decode(TMDBWire.Paged<TMDBWire.TVListItem>.self, data)
        return Page(items: paged.results.map { $0.toItem() }, page: paged.page, totalPages: paged.totalPages)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try decodeJSON(type, from: data, decoder: decoder) { TMDBError.decoding($0) }
    }

    // MARK: - Transport

    /// `get` without counting it: `get` (below, outside the class body) counts each request for the screen showing.
    fileprivate func getUncounted(_ path: String, _ query: [String: String]) async throws -> Data {
        let key = apiKey()   // read live per request
        guard edge != nil || !key.isEmpty else { throw TMDBError.missingAPIKey }
        let route = TMDBDiagnosticRoute.label(path)

        let requestedLanguage = languageProvider()
        var localizedQuery = query
        if let language = requestedLanguage.tmdbLanguage { localizedQuery["language"] = language }
        let params = localizedQuery.sorted { $0.key < $1.key }
            .map { URLQueryItem(name: $0.key, value: $0.value) }

        // den-edge first, with no key of this device's: it substitutes the household's. This device's own key asks
        // TMDB itself only when den-edge can't answer — down, away, or out of its day's budget.
        //
        // den-edge records the title metadata of every answer it fetches or revalidates, so only an answer from
        // TMDB itself is published back to it (`metadataCache.observeTMDB`).
        var failure: TMDBError?
        if let edge {
            do {
                return try await fetch(edge, path, params, route: route, sendMember: true)
            } catch {
                let typed = Self.typed(error)
                failure = typed
                if !key.isEmpty, !Task.isCancelled {
                    diagnostics.warning(.tmdb,
                                        "den-edge GET \(route) failed (\(typed.diagnosticCategory)); asking TMDB")
                }
            }
        }
        if !key.isEmpty, !Task.isCancelled {   // a caller that went away (a tab switch) wants no answer from TMDB
            do {
                let data = try await fetch(baseURL, path, [URLQueryItem(name: "api_key", value: key)] + params,
                                           route: route, sendMember: false)
                if let metadataCache { Task { await metadataCache.observeTMDB(path: path, data: data) } }
                return data
            } catch { failure = Self.typed(error) }
        }
        if Task.isCancelled { throw CancellationError() }
        // A copy loaded earlier has already been offered by the caching layer beneath, within its stale-if-error
        // window; reaching here means there was none to give.
        let typed = failure ?? .missingAPIKey
        diagnostics.error(.tmdb, "GET \(route) failed: \(typed.diagnosticCategory)")
        throw typed
    }

    /// Poster metadata another paired client already observed, without hydrating this title's detail.
    public func cachedMetadata(for identifier: MediaIdentifier) async -> TitleMetadataCacheClient.Metadata? {
        await metadataCache?.metadata(for: identifier)
    }

    public func cachedMetadata(for identifiers: [MediaIdentifier]) async -> [MediaIdentifier: TitleMetadataCacheClient.Metadata] {
        await metadataCache?.metadata(for: identifiers) ?? [:]
    }

    /// ONE fetch against `base` — retries + the circuit breaker live in the resilient HTTP layer beneath us. An extra
    /// retry loop HERE re-enters that layer per attempt, so one logical request charged the breaker 3 failures instead
    /// of 1 and tripped the circuit far too eagerly (every follow-up then failed `circuitOpen` for the cooldown, even
    /// on a healthy network).
    private func fetch(_ base: URL, _ path: String, _ items: [URLQueryItem], route: String,
                       sendMember: Bool) async throws -> Data {
        guard var components = URLComponents(url: base.appendingPathComponent(path),
                                             resolvingAgainstBaseURL: false) else {
            throw TMDBError.transport("invalid base URL for \(route)")
        }
        components.queryItems = items.isEmpty ? nil : items
        guard let url = components.url else {
            // A query that can't form a valid URL now errors gracefully instead of crashing the app.
            throw TMDBError.transport("could not build request URL for \(route)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if sendMember, let member = member() {
            request.setValue("\(member.id):\(member.member)", forHTTPHeaderField: "x-den-library-member")
        }
        let started = ContinuousClock.now   // a disk-cache hit answers in ~0 ms; diagnostics use `route`, not `path`
        let (data, response) = try await http.data(for: request)
        diagnostics.debug(.tmdb, "GET \(route) \(response.statusCode) \(Perf.since(started))ms via "
            + (sendMember ? "den-edge" : "TMDB"))
        if let error = TMDBError.from(
            status: response.statusCode,
            retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
        ) { throw error }
        return data
    }

    private static func typed(_ error: any Error) -> TMDBError {
        if let tmdb = error as? TMDBError { return tmdb }
        if case HTTPClientError.circuitOpen = error {
            // The resilient layer tripped its breaker — repeated 429s / 5xx / timeouts. Surface a neutral
            // transient state ("busy, try again in a moment"), NOT "check your connection" (which blames
            // the user's network) and NOT "rate-limited" (which the breaker can't actually distinguish
            // from a brief outage — a genuine 429 still surfaces as .rateLimited directly, above).
            return .temporarilyUnavailable
        }
        return .transport(String(describing: error))
    }
}

extension TMDBClient {
    /// One logical TMDB request, counted once for the screen showing however many hosts it tries.
    fileprivate func get(_ path: String, _ query: [String: String]) async throws -> Data {
        try await VisitMeter.shared.track(.init(tmdbPath: path)) { try await getUncounted(path, query) }
    }

    /// Retry only the title's JustWatch/TMDB provider lane after an appended subresponse was unavailable.
    /// The ordinary detail path does not call this, preserving its single-request first paint.
    public func watchProviders(_ identifier: MediaIdentifier, region: String) async throws -> [WatchProvider] {
        guard identifier.mediaType != .person else {
            throw TMDBError.decoding("watchProviders(_:) requires a movie or tv identifier")
        }
        let data = try await get(
            "/\(identifier.mediaType.pathSegment)/\(identifier.id.rawValue)/watch/providers", [:]
        )
        return TMDBWire.pickWatchProviders(
            try decode(TMDBWire.WatchProvidersAppend.self, data), region: region
        )
    }
}
