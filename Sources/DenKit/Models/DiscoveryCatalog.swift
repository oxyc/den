import Foundation

/// DT-K — one category in the endless discovery feed: a titled row backed by a TMDb `/discover` query, a TMDb
/// catalog, or an on-device index label. `DiscoveryCatalog` produces a deep, deterministic, ORDERED list of
/// these per media type — far more rows than fit on screen — so Home/Browse can page DOWN through category rows,
/// not just across each row. Pure data (no I/O, no TMDb text): the app maps `source` to a loader.
public struct DiscoveryCategory: Sendable, Equatable, Identifiable {
    public let id: String          // stable slug: "genre-28-movie", "decade-1980-movie", "country-KR-tv", …
    public let title: String
    public let heading: ShelfHeading
    public let mediaType: MediaType
    public let source: Source
    /// The recipe a `.discover` row was made from, so it can reach atlas in the recipe's own terms
    /// (`AtlasFilter.items(forRecipe:mediaType:)`). nil for every other row, and for a service's recipe rows, whose
    /// provider filter atlas cannot apply.
    public let recipe: Recipe?

    public enum Source: Sendable, Equatable {
        case discover(DiscoverQuery)
        case subgenre(String)       // on-device index subgenre label
        case mood(String)           // on-device index mood label
        case plotFacet(axis: String, value: String)   // atlas plot facet, e.g. ending=unhappy
    }

    public init(id: String, title: String, heading: ShelfHeading? = nil,
                mediaType: MediaType, source: Source, recipe: Recipe? = nil) {
        self.id = id; self.title = title; self.mediaType = mediaType; self.source = source
        self.heading = heading ?? .verbatim(title)
        self.recipe = recipe
    }
}

/// The slices a streaming-service catalog is worth cutting into for someone deciding what to watch — not a
/// mirror of TMDB's sort list. Lives in DenKit so the floors and sorts are unit-testable.
public enum ServiceRowSort: String, CaseIterable, Sendable {
    case popular, newReleases, acclaimed

    /// Named for the JOB each row does, not the sort that implements it. These are the whole-catalog rows —
    /// paginated and filterable over everything the subscription covers, which an addon's fixed-length chart
    /// is not — so they lead the page whenever no addon covers the service.
    public var title: String {
        switch self {
        case .popular: return "Most Popular"
        case .newReleases: return "Recently released"
        case .acclaimed: return "Acclaimed"
        }
    }

    /// Whether an installed addon's row titled `addonRowTitle` already does this row's job. An addon serves a
    /// real chart and genuine arrivals for a service; TMDB can only sort its whole catalog by popularity and
    /// by release date (it carries no added-date at all). Where the addon covers the job, its row is the
    /// better one and ours is dropped — otherwise the page opens with two Popular rows and two New rows.
    /// Matched on the leading word, which is the Stremio catalog naming convention ("Popular on Netflix").
    public func supersedes(addonRowTitle: String) -> Bool {
        let title = addonRowTitle.lowercased()
        func leads(_ words: [String]) -> Bool { words.contains { title.hasPrefix($0) } }
        switch self {
        case .popular: return leads(["popular", "trending", "top "])
        case .newReleases: return leads(["new", "recently added", "recent", "latest"])
        case .acclaimed: return false   // no addon convention for this — ours always stands
        }
    }

    /// Higher for "Acclaimed", where a bare vote average over few votes is noise.
    public var voteCountFloor: Int { self == .acclaimed ? 300 : 50 }

    public var sortBy: String {
        switch self {
        case .popular: return "popularity.desc"
        case .newReleases: return "primary_release_date.desc"
        case .acclaimed: return "vote_average.desc"
        }
    }
}

public enum DiscoveryCatalog {
    /// Curated film/TV origins → demonym, most catalog-rich first. Codes are ISO 3166-1 alpha-2.
    static let countries: [(code: String, demonym: String)] = [
        ("KR", "Korean"), ("JP", "Japanese"), ("ES", "Spanish"), ("FR", "French"), ("GB", "British"),
        ("IT", "Italian"), ("IN", "Indian"), ("DE", "German"), ("SE", "Swedish"), ("DK", "Danish"),
        ("BR", "Brazilian"), ("MX", "Mexican"), ("CN", "Chinese"), ("TR", "Turkish"),
    ]

    /// The plot-facet rows the feed carries, for films and series alike (atlas `/index/row?<axis>=<value>`).
    struct PlotFacet { let axis: String, value: String, title: String }
    static let plotFacets = [
        PlotFacet(axis: "ending", value: "unhappy", title: "Not a happy ending"),
    ]

    /// The mixed, endless Home tail shared by Apple TV, iPhone and iPad. Both media types use the complete
    /// taxonomy and alternate one row at a time. `curatedRowIDs` removes only shelves whose job is already
    /// performed by the caller's spine; keeping this decision here prevents the clients drifting again.
    public static func homeCategories(
        currentYear: Int,
        preferredGenreIDs: [MediaType: [Int]] = [:],
        subgenreLabels: [String] = [],
        moodLabels: [String] = [],
        minYear: Int? = nil,
        curatedRowIDs: Set<String> = []
    ) -> [DiscoveryCategory] {
        let movies = categories(
            for: .movie, currentYear: currentYear,
            preferredGenreIDs: preferredGenreIDs[.movie] ?? [],
            subgenreLabels: subgenreLabels, moodLabels: moodLabels, minYear: minYear
        )
        let series = categories(
            for: .tv, currentYear: currentYear,
            preferredGenreIDs: preferredGenreIDs[.tv] ?? [],
            subgenreLabels: subgenreLabels, moodLabels: moodLabels, minYear: minYear
        )
        let curatedRecipeSlugs = Set(curatedRowIDs.compactMap { id -> String? in
            id.hasPrefix("recipe-") ? String(id.dropFirst("recipe-".count)) : nil
        })
        return interleave([movies, series]).filter { category in
            if curatedRowIDs.contains("top-series"), category.id == "acclaimed-tv" { return false }
            guard category.id.hasPrefix("recipe-") else { return true }
            var slug = String(category.id.dropFirst("recipe-".count))
            for suffix in ["-movie", "-tv"] where slug.hasSuffix(suffix) {
                slug = String(slug.dropLast(suffix.count))
            }
            return !curatedRecipeSlugs.contains(slug)
        }
    }

    /// The rows for one streaming service's catalog (SVC-1) — plain `.discover` categories carrying
    /// `with_watch_providers`, so they flow through `DiscoveryRowFactory` like every other row rather than
    /// growing a second category→loader path.
    ///
    /// A **vote floor** is what makes a huge catalog browsable: a bare provider filter is dominated by the long
    /// tail of unrated filler. `mediaTypes` gates the rows, so a films-only service yields no series rows.
    ///
    /// NB there is no "recently added" row: TMDB carries no added-date and no such sort. `newReleases` is
    /// `primary_release_date.desc` — *newly released titles that are on the service* — which is a weaker claim,
    /// so it is titled "New releases" and must never be presented as arrivals. Departures are absent by design
    /// (a leaving date only matters to a subscriber).
    ///
    /// `country` is the market the service was picked in (SVC-2). nil means the viewer's own region, which is
    /// what the client supplies anyway; a value pins every row to that market instead, so "Netflix Sweden"
    /// and "Netflix Finland" are two genuinely different pages rather than the same rows under two labels.
    public static func serviceCategories(serviceID: Int, mediaTypes: Set<MediaType>,
                                         currentYear: Int,
                                         preferredGenreIDs: [MediaType: [Int]] = [:],
                                         minYear: Int? = nil,
                                         country: String? = nil,
                                         providerIDs: Set<Int> = []) -> [DiscoveryCategory] {
        guard !Task.isCancelled else { return [] }
        let providers = providerIDs.union([serviceID]).sorted()
        var head: [DiscoveryCategory] = []
        var tails: [[DiscoveryCategory]] = []
        for mediaType in [MediaType.movie, .tv] where mediaTypes.contains(mediaType) {
            guard !Task.isCancelled else { return [] }
            let noun = mediaType == .movie ? "Movies" : "Series"
            for sort in ServiceRowSort.allCases {
                guard !Task.isCancelled else { return [] }
                let query = DiscoverQuery(
                    mediaType: mediaType,
                    voteCountGte: sort.voteCountFloor,
                    releaseDateGte: minYear.map { "\($0)-01-01" },
                    watchProviders: providers,
                    watchRegion: country,
                    // Subscription streaming only — "what the subscription covers", not rent/buy.
                    monetization: [DiscoverQuery.Monetization.flatrate],
                    sortBy: sort.sortBy)
                head.append(DiscoveryCategory(
                    id: serviceRowID(serviceID: serviceID, mediaType: mediaType, sort: sort),
                    title: "\(sort.title) \(noun)",
                    heading: .category("service_sort", label: sort.title, mediaType: mediaType,
                                       namesMediaType: true, fallback: "\(sort.title) \(noun)"),
                    mediaType: mediaType,
                    source: .discover(query)))
            }
            guard !Task.isCancelled else { return [] }
            tails.append(serviceCatalogTail(service: (serviceID, providers, country), mediaType: mediaType,
                                            currentYear: currentYear,
                                            preferredGenreIDs: preferredGenreIDs[mediaType] ?? [],
                                            minYear: minYear))
        }
        // Films and series alternate below the head rather than running one type's whole catalog first.
        guard !Task.isCancelled else { return [] }
        return head + interleave(tails)
    }

    /// The id of one of a service's whole-catalog head rows. Minted here so a caller can say "the addon
    /// already covers this job" by id, instead of parsing the slug apart.
    public static func serviceRowID(serviceID: Int, mediaType: MediaType, sort: ServiceRowSort) -> String {
        "service-\(serviceID)-\(mediaType.rawValue)-\(sort.rawValue)"
    }

    /// The deep tail under a service's three whole-catalog rows: the SAME feed the Movies/Series tabs scroll
    /// (genres × recipes × decades × countries, taste-ordered) re-pointed at this provider — "Korean Movies on
    /// Netflix", "Heist Movies on Max". Three sorts of one catalog is not something you can browse, and beside
    /// an addon's own Popular/New charts they read as restatements of each other.
    ///
    /// A row the service has nothing for comes back empty and hides itself (`PosterRow`), so the page ends up
    /// exactly as deep as the service actually is — no curation per service, and no empty shelves.
    ///
    /// The on-device index rows (subgenre/mood) are left out on purpose: they resolve from the local index,
    /// which carries no provider data, so they cannot be scoped to a service at all.
    /// `service` is the id paired with the market it was picked in — they only ever travel together, since a
    /// provider filter without its `watch_region` is silently ignored by TMDB.
    private static func serviceCatalogTail(service: (id: Int, providers: [Int], country: String?),
                                           mediaType: MediaType,
                                           currentYear: Int, preferredGenreIDs: [Int],
                                           minYear: Int?) -> [DiscoveryCategory] {
        let type = mediaType.pathSegment
        let noun = mediaType == .tv ? "Series" : "Movies"
        // Recipe rows are the only ones whose titles don't name the media type ("Heist", "Nordic Noir"), and a
        // service carrying both would then show that title twice on one page. They take the noun here.
        let recipeIDs = Set(RecipeCatalog.all.filter { $0.query.mediaType == mediaType }
                            .map { "recipe-\($0.id)-\(type)" })
        return categories(for: mediaType, currentYear: currentYear, preferredGenreIDs: preferredGenreIDs,
                          minYear: minYear).compactMap { cat in
            // The feed's tail row is the head's Acclaimed row under a second name.
            guard cat.id != "acclaimed-\(type)", case .discover(var query) = cat.source else { return nil }
            query.watchProviders = service.providers
            query.watchRegion = service.country
            query.monetization = [DiscoverQuery.Monetization.flatrate]
            let namesType = recipeIDs.contains(cat.id)
            let title = namesType ? "\(cat.title) \(noun)" : cat.title
            let heading = namesType
                ? ShelfHeading.category("recipe", label: cat.title, mediaType: mediaType,
                                        namesMediaType: true, fallback: title)
                : cat.heading
            return DiscoveryCategory(id: "service-\(service.id)-\(cat.id)", title: title, heading: heading,
                                     mediaType: mediaType, source: .discover(query))
        }
    }

    /// The full ordered category feed for a media type — deep enough to scroll "endlessly" (genres × decades ×
    /// countries × recipes × index labels + a curated list). `preferredGenreIDs` (the user's top genres, DT-J)
    /// float their genre rows to the front; `subgenreLabels`/`moodLabels` are the on-device index taxonomy (pass
    /// [] when it isn't loaded). `currentYear` drives the decade rows — passed in so this stays pure + testable.
    /// The big streams are INTERLEAVED for variety (a genre, then a recipe, then a decade, a country…) rather
    /// than clustering 19 genre rows together.
    public static func categories(for mediaType: MediaType, currentYear: Int,
                                  preferredGenreIDs: [Int] = [],
                                  subgenreLabels: [String] = [], moodLabels: [String] = [],
                                  minYear: Int? = nil) -> [DiscoveryCategory] {
        let type = mediaType.pathSegment    // "movie" / "tv" — the id-slug segment (single source of truth)
        let typeWord = mediaType == .tv ? "Series" : "Movies"
        // The recency floor (Settings → Content): TMDb returns only titles at/after it, and decade rows entirely
        // below it are dropped. nil ⇒ no floor.
        let dateGte = minYear.map { "\($0)-01-01" }

        // 1) Genres — preferred first, then the curated explore order, then any remaining, deduped.
        let genreMap = mediaType == .tv ? GenreCatalog.tv : GenreCatalog.movie
        let genreOrder = (preferredGenreIDs + GenreCatalog.exploreChips(mediaType).map(\.id)
                          + genreMap.keys.sorted()).reduce(into: [Int]()) {
            if genreMap[$1] != nil, !$0.contains($1) { $0.append($1) }
        }
        let genres = genreOrder.compactMap { gid -> DiscoveryCategory? in
            guard let name = genreMap[gid] else { return nil }
            let title = "\(name) \(typeWord)"
            return DiscoveryCategory(id: "genre-\(gid)-\(type)", title: title,
                heading: .category("genre", label: name, mediaType: mediaType,
                                   namesMediaType: true, fallback: title), mediaType: mediaType,
                source: .discover(DiscoverQuery(mediaType: mediaType, genres: [gid], primaryGenre: gid, voteCountGte: 50,
                                                releaseDateGte: dateGte)))
        }

        // 2) Recipes expressible for this media type (each carries its own /discover query).
        let recipes = RecipeCatalog.all.filter { $0.query.mediaType == mediaType }.map {
            DiscoveryCategory(id: "recipe-\($0.id)-\(type)", title: $0.title,
                              heading: .category("recipe", label: $0.title, mediaType: mediaType,
                                                 fallback: $0.title), mediaType: mediaType,
                              source: .discover($0.query), recipe: $0)
        }

        // 3) Decades — the current decade down to the 1950s.
        let currentDecade = (currentYear / 10) * 10
        let decades = stride(from: currentDecade, through: 1950, by: -10).compactMap { decade -> DiscoveryCategory? in
            if let minYear, decade + 9 < minYear { return nil }   // whole decade below the floor → drop the row
            let gte = max(decade, minYear ?? decade)              // clip the window's start to the floor
            let title = "\(decade)s \(typeWord)"
            return DiscoveryCategory(id: "decade-\(decade)-\(type)", title: title,
                heading: .category("decade", label: String(decade), mediaType: mediaType,
                                   value: String(decade), namesMediaType: true, fallback: title), mediaType: mediaType,
                source: .discover(DiscoverQuery(mediaType: mediaType, voteCountGte: 50,
                    releaseDateGte: "\(gte)-01-01", releaseDateLte: "\(decade + 9)-12-31")))
        }

        // 4) Countries — origin-country discover ("Korean Series", "Spanish Movies").
        let countryRows = countries.map { c in
            DiscoveryCategory(id: "country-\(c.code)-\(type)", title: "\(c.demonym) \(typeWord)",
                heading: .category("country", label: c.demonym, mediaType: mediaType,
                                   value: c.code, namesMediaType: true,
                                   fallback: "\(c.demonym) \(typeWord)"), mediaType: mediaType,
                source: .discover(DiscoverQuery(mediaType: mediaType, originCountry: [c.code], voteCountGte: 30,
                                                releaseDateGte: dateGte)))
        }

        // 5) On-device index labels (full taxonomy, most-populated first).
        let indexRows = subgenreLabels.map {
            DiscoveryCategory(id: "subgenre-\($0)-\(type)", title: $0,
                              heading: .category("taxonomy", label: $0, mediaType: mediaType, fallback: $0),
                              mediaType: mediaType, source: .subgenre($0))
        } + moodLabels.map {
            DiscoveryCategory(id: "mood-\($0)-\(type)", title: $0,
                              heading: .category("taxonomy", label: $0, mediaType: mediaType, fallback: $0),
                              mediaType: mediaType, source: .mood($0))
        }

        // 6) Plot-facet rows — atlas rows over the plot facets rather than a label. Only facets whose
        // ranking reads well are listed; a facet row with no atlas answers empty and hides itself.
        let plotFacetRows = plotFacets.map { f in
            DiscoveryCategory(id: "plot-\(f.axis)-\(f.value)-\(type)", title: f.title,
                              heading: .category("plot", label: f.title, mediaType: mediaType,
                                                 value: "\(f.axis)=\(f.value)", fallback: f.title),
                              mediaType: mediaType,
                              source: .plotFacet(axis: f.axis, value: f.value))
        }

        // 7) A curated always-good list at the tail.
        let acclaimed = DiscoveryCategory(id: "acclaimed-\(type)", title: "Critically Acclaimed",
            heading: .category("acclaimed", label: "Critically Acclaimed", mediaType: mediaType,
                               fallback: "Critically Acclaimed"),
            mediaType: mediaType,
            source: .discover(DiscoverQuery(mediaType: mediaType, voteCountGte: 300, releaseDateGte: dateGte,
                                            sortBy: "vote_average.desc")))

        // The index rows lead the round-robin. Appending them AFTER the interleaved block buried every
        // specific row ("Slasher", "Nordic Noir", "Mind-bending") beneath ~19 genres × 39 recipes × 10 decades
        // × the country list — a hundred-odd rows of "Horror Movies" before anything that says something. The
        // granular rows are the reason the taxonomy exists; they go first in each round, not last overall.
        return interleave([indexRows, genres, recipes, decades, countryRows, plotFacetRows]) + [acclaimed]
    }

    /// Round-robin merge: one from each list in turn until all drain — the feed alternates genre / recipe /
    /// decade / country instead of clustering one kind.
    static func interleave(_ lists: [[DiscoveryCategory]]) -> [DiscoveryCategory] {
        var out: [DiscoveryCategory] = []
        let maxLen = lists.map(\.count).max() ?? 0
        for i in 0..<maxLen {
            for list in lists where i < list.count { out.append(list[i]) }
        }
        return out
    }
}
