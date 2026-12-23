import Foundation

/// A typed TMDB `/discover` query (DT-A). Serializes into the existing `[String: String]` param map the
/// client already passes to `get(_:_:)`, so every recipe (`RecipeCatalog`) and the personalized genre rows
/// share one builder instead of hand-assembling query strings.
///
/// TMDB join rules (DT-recipe-catalog.md): within ONE param, comma = AND, pipe `|` = OR — they can't be
/// mixed in a single param, so the join is per-field. `without_genres` is always AND (TMDB exclusion).
public struct DiscoverQuery: Sendable, Equatable {
    public enum Join: String, Sendable { case and = ",", or = "|" }

    /// TMDB `with_watch_monetization_types` values. Named so "flatrate" isn't retyped at each call site.
    public enum Monetization {
        public static let flatrate = "flatrate"   // included with a subscription
        public static let free = "free"
        public static let ads = "ads"
        public static let rent = "rent"
        public static let buy = "buy"
    }

    public var mediaType: MediaType
    public var genres: [Int]
    public var genreJoin: Join
    /// Client-side shelf membership. TMDB includes titles carrying this genre only secondarily.
    public var primaryGenre: Int?
    public var keywords: [Int]
    public var keywordJoin: Join
    public var withoutGenres: [Int]
    public var originalLanguage: String?
    public var originCountry: [String]
    public var originCountryJoin: Join
    public var voteCountGte: Int?
    /// Release-date window (`YYYY-MM-DD`). Maps to `primary_release_date.{gte,lte}` for movies and
    /// `first_air_date.{gte,lte}` for TV — lets a caller partition the universe by year (the backfill
    /// worklist uses this to page past TMDB's 10k-result-per-query ceiling).
    public var releaseDateGte: String?
    public var releaseDateLte: String?
    /// TMDB (JustWatch-sourced) streaming-service ids — `with_watch_providers`, **OR**-joined: "on any of
    /// these services". TMDB ignores this unless a `watch_region` accompanies it, so the region is supplied
    /// by `TMDBClient` (which owns it) rather than living here — one source of truth, one guard.
    public var watchProviders: [Int]
    /// The market `watchProviders` is asked about, when it must NOT be the viewer's own (SVC-2 — a service
    /// added from another country). Normally nil: the client supplies its own region, so a query cannot
    /// accidentally disagree with it. Setting this is a deliberate override — "what Netflix has in Sweden" —
    /// and the client honours it in place of its region for this one call.
    public var watchRegion: String?
    /// `with_watch_monetization_types` — `flatrate` (subscription), `free`, `ads`, `rent`, `buy`.
    /// OR-joined. NB TMDB's own filter is currently unreliable here; see `TMDBClient.discover`.
    public var monetization: [String]
    public var sortBy: String
    public var includeAdult: Bool

    public init(
        mediaType: MediaType = .movie,
        genres: [Int] = [],
        genreJoin: Join = .and,
        primaryGenre: Int? = nil,
        keywords: [Int] = [],
        keywordJoin: Join = .or,
        withoutGenres: [Int] = [],
        originalLanguage: String? = nil,
        originCountry: [String] = [],
        originCountryJoin: Join = .or,
        voteCountGte: Int? = nil,
        releaseDateGte: String? = nil,
        releaseDateLte: String? = nil,
        watchProviders: [Int] = [],
        watchRegion: String? = nil,
        monetization: [String] = [],
        sortBy: String = "popularity.desc",
        includeAdult: Bool = false
    ) {
        self.mediaType = mediaType
        self.genres = genres
        self.genreJoin = genreJoin
        self.primaryGenre = primaryGenre
        self.keywords = keywords
        self.keywordJoin = keywordJoin
        self.withoutGenres = withoutGenres
        self.originalLanguage = originalLanguage
        self.originCountry = originCountry
        self.originCountryJoin = originCountryJoin
        self.voteCountGte = voteCountGte
        self.releaseDateGte = releaseDateGte
        self.releaseDateLte = releaseDateLte
        self.watchProviders = watchProviders
        self.watchRegion = watchRegion
        self.monetization = monetization
        self.sortBy = sortBy
        self.includeAdult = includeAdult
    }

    /// The TMDB `/discover/{movie,tv}` params — excludes `api_key` + `page` (the client adds those).
    public func parameters() -> [String: String] {
        var params: [String: String] = [
            "sort_by": sortBy,
            "include_adult": includeAdult ? "true" : "false",
        ]
        if !genres.isEmpty {
            params["with_genres"] = genres.map(String.init).joined(separator: genreJoin.rawValue)
        }
        if !keywords.isEmpty {
            params["with_keywords"] = keywords.map(String.init).joined(separator: keywordJoin.rawValue)
        }
        if !withoutGenres.isEmpty {
            params["without_genres"] = withoutGenres.map(String.init).joined(separator: ",")
        }
        if let originalLanguage, !originalLanguage.isEmpty {
            params["with_original_language"] = originalLanguage
        }
        if !originCountry.isEmpty {
            params["with_origin_country"] = originCountry.joined(separator: originCountryJoin.rawValue)
        }
        if let voteCountGte {
            params["vote_count.gte"] = String(voteCountGte)
        }
        let dateKey = mediaType == .tv ? "first_air_date" : "primary_release_date"
        if let releaseDateGte { params["\(dateKey).gte"] = releaseDateGte }
        if let releaseDateLte { params["\(dateKey).lte"] = releaseDateLte }
        // OR within each: "on Netflix or HBO Max", "streamable or free-with-ads". `watch_region` is added by
        // TMDBClient — without it TMDB silently ignores both, so the two must not be settable apart.
        if !watchProviders.isEmpty {
            params["with_watch_providers"] = watchProviders.map(String.init).joined(separator: Join.or.rawValue)
        }
        if !monetization.isEmpty {
            params["with_watch_monetization_types"] = monetization.joined(separator: Join.or.rawValue)
        }
        return params
    }
}

public extension DiscoverQuery {
    /// Genre ids that exist with the SAME id on both `/discover/movie` and `/discover/tv`.
    private static let sharedGenres: Set<Int> = [16, 18, 35, 37, 80, 99, 9648, 10751]
    /// Movie-only genre id → the TV genre it folds into. (Movie genres absent here — Horror 27, Thriller 53,
    /// Romance 10749, History 36, Music 10402 — have NO standalone TV genre.)
    private static let movieToTV: [Int: Int] = [28: 10759, 12: 10759, 878: 10765, 14: 10765, 10752: 10768]

    /// Re-express this query for another media type (so a movie recipe like "Heist"/"Superhero" can be
    /// browsed as series under the Series facet), or `nil` if it can't be faithfully expressed — e.g.
    /// "Sci-Fi Horror" / "Romantic Comedy" on TV, since TV has no Horror/Romance genre. AND-joined genres
    /// are strict (any unmappable genre → nil); OR-joined genres drop only the unmappable branches.
    func retargeted(to target: MediaType) -> DiscoverQuery? {
        if target == mediaType { return self }
        if target == .person { return nil }
        func map(_ g: Int) -> Int? {
            if Self.sharedGenres.contains(g) { return g }
            return target == .tv ? Self.movieToTV[g] : nil   // tv→movie: only shared ids reverse cleanly
        }
        var mapped: [Int] = []
        for g in genres {
            if let m = map(g) {
                if !mapped.contains(m) { mapped.append(m) }
            } else if genreJoin == .and {
                return nil                                    // AND: dropping a branch changes the meaning
            }
        }
        // Nothing left to constrain on. A service query constrains on its own (`with_watch_providers` is a
        // real filter), so "everything on HBO Max" must survive retargeting — otherwise the Movies↔Series
        // toggle falls back to the un-retargeted query and sends movie genre ids to `/discover/tv`.
        if mapped.isEmpty && keywords.isEmpty && watchProviders.isEmpty { return nil }
        var copy = self
        copy.mediaType = target
        copy.genres = mapped
        copy.primaryGenre = primaryGenre.flatMap(map)
        copy.withoutGenres = withoutGenres.compactMap(map)    // loosening an exclusion is safe
        return copy
    }
}
