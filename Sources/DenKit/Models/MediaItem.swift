import Foundation

/// A movie or series as it appears in a catalog row, search result, or related
/// list — the domain summary the poster walls render. Built by mapping the
/// endpoint-specific TMDB wire DTOs (which differ: movies use `title`/`release_date`,
/// series use `name`/`first_air_date`) into one shape.
public struct MediaItem: Identifiable, Hashable, Sendable {
    public let identifier: MediaIdentifier
    public let title: String
    public let overview: String
    public let posterPath: String?
    public let backdropPath: String?
    public let voteAverage: Double
    /// The provider behind `voteAverage`. Catalog addons can carry IMDb while TMDB rows carry TMDB.
    public let ratingSource: RatingSource
    /// TMDB votes behind `voteAverage`, when the row or bounded shared cache supplied them.
    public let voteCount: Int?
    public let releaseDate: Date?
    public let genreIDs: [Int]
    /// ISO 639-1 original language (e.g. "en", "hi", "ja") — for language hiding.
    public let originalLanguage: String?
    /// TMDB popularity (a fame/buzz score) — used to rank "recognizable first" and trim obscure tails.
    public let popularity: Double
    /// TMDB's `adult` flag — pornographic content. Always filtered out of discovery (the app never shows
    /// it); a belt for titles fetched by id that bypass the list-level `include_adult=false`.
    public let adult: Bool
    /// When this title lands on a streaming service, for an arrivals row. Comes from a catalog addon
    /// (den-atlas's `denAt`) and is nil for everything TMDB supplies — TMDB has no arrival date at all, which is
    /// why "Recently released" can never honestly be "recently added".
    public let arrivesAt: Date?
    /// The corpus's narrative primary genre ("Crime", "Coming-of-Age"), when the row that supplied this card
    /// knew it — an atlas `/index/row` page does, TMDB does not. It answers a question TMDB's `genreIDs`
    /// cannot: which of a title's genres it actually IS, rather than which it merely carries. nil is normal
    /// and means "ask the IDF fallback", not "no genre".
    public let primaryGenre: String?

    public var id: MediaIdentifier { identifier }
    public var mediaType: MediaType { identifier.mediaType }
    public var tmdbID: TMDBID { identifier.id }

    /// Release/first-air year, for the badge under a poster.
    public var year: Int? { releaseDate.gregorianYear }

    public init(
        identifier: MediaIdentifier,
        title: String,
        overview: String,
        posterPath: String?,
        backdropPath: String?,
        voteAverage: Double,
        releaseDate: Date?,
        genreIDs: [Int] = [],
        originalLanguage: String? = nil,
        popularity: Double = 0,
        adult: Bool = false,
        arrivesAt: Date? = nil,
        ratingSource: RatingSource = .tmdb,
        voteCount: Int? = nil,
        primaryGenre: String? = nil
    ) {
        self.primaryGenre = primaryGenre
        self.identifier = identifier
        self.title = title
        self.overview = overview
        self.posterPath = posterPath
        self.backdropPath = backdropPath
        self.voteAverage = voteAverage
        self.ratingSource = ratingSource
        self.voteCount = voteCount
        self.releaseDate = releaseDate
        self.genreIDs = genreIDs
        self.originalLanguage = originalLanguage
        self.popularity = popularity
        self.adult = adult
        self.arrivesAt = arrivesAt
    }
}

public extension MediaItem {
    /// The same poster card with missing fields supplied by a shared client observation.
    func withPosterMetadata(rating: Double?, votes: Int?, source: RatingSource?, poster: String?) -> MediaItem {
        MediaItem(identifier: identifier, title: title, overview: overview, posterPath: posterPath ?? poster,
                  backdropPath: backdropPath, voteAverage: voteAverage > 0 ? voteAverage : rating ?? 0,
                  releaseDate: releaseDate, genreIDs: genreIDs,
                  originalLanguage: originalLanguage, popularity: popularity, adult: adult, arrivesAt: arrivesAt,
                  ratingSource: voteAverage > 0 ? ratingSource : source ?? ratingSource,
                  voteCount: voteCount ?? votes, primaryGenre: primaryGenre)
    }

    /// Home's one "what is new" row: what just landed on the household's services, then what just came out.
    ///
    /// These are two different questions wearing one word. A service's arrivals are the day a title turned up
    /// there; TMDB's releases are the day it came out. Asked side by side they overlap confusingly — a recent
    /// film that had just landed appears in both, and neither card says which sense of "new" it means. Merged,
    /// the arrivals lead, because a 1997 film added to a service last week is news in a way its release date can
    /// never say, and the releases follow minus anything the arrivals already named.
    ///
    /// The releases are NOT a fallback for the arrivals. A film that is out but on none of the household's
    /// services still belongs here — this household watches through its own sources, not only its subscriptions
    /// — so both halves are real answers and the row keeps paging on the releases after the charts run out.
    static func newReleases(arrivals: [MediaItem], releases: [MediaItem]) -> [MediaItem] {
        let landed = Set(arrivals.map(\.identifier))
        return arrivals + releases.filter { !landed.contains($0.identifier) }
    }

    /// Several services' charts as one row: each chart takes a turn, a title on two of them appears once, and
    /// where arrival dates exist they decide the final order. `pooledTitles` without the service names.
    static func pooled(charts: [[MediaItem]]) -> [MediaItem] {
        pooledTitles(charts: charts.map { PooledChart(service: nil, items: $0) }).map(\.item)
    }

    /// Several services' charts as one row, each title carrying the services it was found on.
    ///
    /// Round-robin rather than one chart after another, so no single service owns the head of the row — a pool
    /// that simply concatenated would be "everything on Netflix, then everything else", which is a ranking
    /// nobody asked for. Dates are applied after the interleave and only to titles that carry one, so a chart
    /// atlas served without them keeps the turn-taking order exactly (see `soonestArrivalsFirst`).
    ///
    /// A title on two services is kept once, at its earliest turn, and names both services. Identity is the
    /// typed id, so a film and a series that share a TMDB number stay two titles. A duplicate that knows the
    /// arrival day lends it to a kept copy that does not; when both know it, the earlier day wins, since that
    /// is when the title can first be watched.
    static func pooledTitles(charts: [PooledChart]) -> [PooledTitle] {
        var order: [MediaIdentifier] = []
        var byID: [MediaIdentifier: PooledTitle] = [:]
        for index in 0..<(charts.map(\.items.count).max() ?? 0) {
            for chart in charts where index < chart.items.count {
                let item = chart.items[index]
                let named = chart.service.map { [$0] } ?? []
                guard let kept = byID[item.identifier] else {
                    order.append(item.identifier)
                    byID[item.identifier] = PooledTitle(item: item, services: named)
                    continue
                }
                let services = kept.services + named.filter { !kept.services.contains($0) }
                let arrives = [kept.item.arrivesAt, item.arrivesAt].compactMap { $0 }.min()
                byID[item.identifier] = PooledTitle(item: kept.item.arriving(at: arrives), services: services)
            }
        }
        let items = order.compactMap { byID[$0]?.item }.soonestArrivalsFirst()
        return items.compactMap { byID[$0.identifier] }
    }

    /// The same card landing on `date`.
    private func arriving(at date: Date?) -> MediaItem {
        guard date != arrivesAt else { return self }
        return MediaItem(identifier: identifier, title: title, overview: overview, posterPath: posterPath,
                         backdropPath: backdropPath, voteAverage: voteAverage, releaseDate: releaseDate,
                         genreIDs: genreIDs, originalLanguage: originalLanguage, popularity: popularity,
                         adult: adult, arrivesAt: date, ratingSource: ratingSource, voteCount: voteCount,
                         primaryGenre: primaryGenre)
    }
}

/// One service's chart going into a pool, and the name to credit its titles to (nil credits none).
public struct PooledChart: Sendable {
    public let service: String?
    public let items: [MediaItem]

    public init(service: String?, items: [MediaItem]) {
        self.service = service
        self.items = items
    }
}

/// A pooled title and every service it was found on, in the order the charts named it.
public struct PooledTitle: Hashable, Sendable {
    public let item: MediaItem
    public let services: [String]

    public init(item: MediaItem, services: [String]) {
        self.item = item
        self.services = services
    }
}

public extension Array where Element == MediaItem {
    /// An arrivals chart ordered by when each title lands; every other row returned untouched.
    ///
    /// Reorders ONLY when something in the row carries an arrival date (den-atlas's `denAt`, which rides on its
    /// `-coming` charts and nothing else). A popularity chart's order IS its meaning — re-sorting one would
    /// throw away the ranking the chart was asked for — and a chart from an atlas older than 0.41.0 carries no
    /// dates at all, so it keeps exactly the behaviour it has today. A cached pre-0.41.0 body is
    /// indistinguishable from a chart that simply has no dates, which is the same safe path.
    ///
    /// Undated titles sort last, keeping their relative order: atlas fills `denAt` only where it knows the day,
    /// so a dateless title on an arrivals chart is still coming — just not yet dated. Ties keep their original
    /// order too, so the sort is stable and a row does not reshuffle between renders.
    func soonestArrivalsFirst() -> [MediaItem] {
        guard contains(where: { $0.arrivesAt != nil }) else { return self }
        return enumerated().sorted { mine, theirs in
            switch (mine.element.arrivesAt, theirs.element.arrivesAt) {
            case let (lhs?, rhs?): return lhs == rhs ? mine.offset < theirs.offset : lhs < rhs
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return mine.offset < theirs.offset
            }
        }
        .map(\.element)
    }
}

/// One page of catalog/search results (TMDB paginates everything).
public struct Page<Element: Sendable>: Sendable {
    public let items: [Element]
    public let page: Int
    public let totalPages: Int
    public var hasNextPage: Bool { page < totalPages }
    public var nextPage: Int? { hasNextPage ? page + 1 : nil }

    public init(items: [Element], page: Int, totalPages: Int) {
        self.items = items
        self.page = page
        self.totalPages = totalPages
    }
}
