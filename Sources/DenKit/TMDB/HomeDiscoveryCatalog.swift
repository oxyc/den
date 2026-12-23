import Foundation

/// A labelled carousel of titles in the shared Home discovery spine.
public struct DiscoveryShelf: Identifiable, Hashable, Sendable {
    public let id: String
    public let heading: ShelfHeading
    public let items: [MediaItem]
    /// Other Versions only: the note each card carries beside its year.
    public let versionNotes: [MediaIdentifier: VersionNote]

    public var title: String { heading.fallback }

    public init(id: String, heading: ShelfHeading, items: [MediaItem],
                versionNotes: [MediaIdentifier: VersionNote] = [:]) {
        self.id = id
        self.heading = heading
        self.items = items
        self.versionNotes = versionNotes
    }

    public init(id: String, title: String, items: [MediaItem]) {
        self.init(id: id, heading: .verbatim(title), items: items)
    }
}

/// The platform-neutral composition of Home's four core discovery shelves.
///
/// Apple TV, iPhone, and iPad provide the same TMDB operations and map these shelves into their native
/// presentation models. Keeping the fan-out here prevents their row promises, order, and service scoping from
/// drifting while still leaving focus and touch presentation platform-specific.
public struct HomeDiscoveryCatalog: Sendable {
    public typealias TrendingFetch = @Sendable (
        _ mediaType: MediaType,
        _ window: TMDBClient.TrendingWindow
    ) async throws -> Page<MediaItem>
    public typealias DiscoverFetch = @Sendable (_ query: DiscoverQuery) async throws -> Page<MediaItem>
    public typealias SeriesFetch = @Sendable (_ catalog: TMDBClient.SeriesCatalog) async throws -> Page<MediaItem>
    public typealias MoviesFetch = @Sendable (_ catalog: TMDBClient.MovieCatalog) async throws -> Page<MediaItem>

    private let providerIDs: [Int]
    private let now: Date
    private let trending: TrendingFetch
    private let discover: DiscoverFetch
    private let series: SeriesFetch
    private let movies: MoviesFetch

    public init(
        providerIDs: [Int] = [],
        now: Date = Date(),
        trending: @escaping TrendingFetch,
        discover: @escaping DiscoverFetch,
        series: @escaping SeriesFetch,
        movies: @escaping MoviesFetch
    ) {
        self.providerIDs = providerIDs
        self.now = now
        self.trending = trending
        self.discover = discover
        self.series = series
        self.movies = movies
    }

    public init(client: TMDBClient, providerIDs: [Int] = [], now: Date = Date()) {
        self.init(
            providerIDs: providerIDs,
            now: now,
            trending: { try await client.trending($0, $1) },
            discover: { try await client.discover($0) },
            series: { try await client.series($0) },
            movies: { try await client.movies($0) }
        )
    }

    /// Recently released titles, scoped to any selected subscription providers when present.
    public static func newReleasesQuery(
        mediaType: MediaType = .movie,
        now: Date = Date(),
        providerIDs: [Int] = []
    ) -> DiscoverQuery {
        let since = now.addingTimeInterval(-120 * 86_400)
        return DiscoverQuery(
            mediaType: mediaType,
            voteCountGte: 50,
            releaseDateGte: TMDBDate.day(since),
            releaseDateLte: TMDBDate.day(now),
            watchProviders: providerIDs,
            monetization: providerIDs.isEmpty ? [] : [DiscoverQuery.Monetization.flatrate],
            sortBy: mediaType == .tv ? "first_air_date.desc" : "primary_release_date.desc"
        )
    }

    /// The Series tab's "Coming Soon": series whose first air date is still ahead, ordered by popularity. There is no
    /// curated forthcoming-series list (`/tv/on_the_air` means "airing now"); sorted by air date the first page is
    /// regional and daytime filler, sorted by popularity it is the awaited ones. Global, because current
    /// streaming-provider data cannot describe unreleased availability.
    public static func upcomingSeriesQuery(now: Date = Date()) -> DiscoverQuery {
        DiscoverQuery(mediaType: .tv, releaseDateGte: TMDBDate.day(now), sortBy: "popularity.desc")
    }

    /// One TMDB list a shelf pages through. Both apps run it with their own client, so page 2 of a shelf asks
    /// exactly what page 1 asked — with the same service scope, so a scoped row never widens while it scrolls.
    public enum ShelfRequest: Sendable, Equatable {
        case trending(MediaType, TMDBClient.TrendingWindow)
        case discover(DiscoverQuery)
        case movies(TMDBClient.MovieCatalog)
        case series(TMDBClient.SeriesCatalog)
    }

    /// A shelf before it is fetched: its id, its heading and the list behind it.
    public struct ShelfSpec: Sendable, Equatable {
        public let id: String
        public let heading: ShelfHeading
        public let request: ShelfRequest
    }

    /// Home's four core shelves, in order.
    public static func homeSpecs(providerIDs: [Int] = [], now: Date = Date()) -> [ShelfSpec] {
        [
            ShelfSpec(id: "trending", heading: .fixed("shelf.trending_week", "Trending This Week"),
                      request: .trending(.movie, .week)),
            ShelfSpec(id: "new-releases", heading: .fixed("shelf.new_releases", "New Releases"),
                      request: .discover(newReleasesQuery(now: now, providerIDs: providerIDs))),
            ShelfSpec(id: "top-series", heading: .fixed("shelf.top_rated_series", "Top Rated Series"),
                      request: .series(.topRated)),
            ShelfSpec(id: "upcoming", heading: .fixed("shelf.upcoming", "Upcoming"), request: .movies(.upcoming)),
        ]
    }

    /// The Movies or Series tab's leading shelves, every request scoped to that type: TMDB's Popular chart (which the
    /// TV and Den Web lead the tab with), then Home's four shelves for this type.
    public static func browseSpecs(for mediaType: MediaType, providerIDs: [Int] = [],
                                   now: Date = Date()) -> [ShelfSpec] {
        precondition(mediaType == .movie || mediaType == .tv, "browse requires movie or tv")
        let movie = mediaType == .movie
        let noun = movie ? "Movies" : "Series"
        return [
            ShelfSpec(id: "popular", heading: ShelfHeading(id: "atlas.catalog.popular_on",
                                                           arguments: ["service": "TMDb"],
                                                           fallback: "Popular on TMDb"),
                      request: movie ? .movies(.popular) : .series(.popular)),
            ShelfSpec(id: "trending", heading: .fixed(
                movie ? "shelf.trending_movies_week" : "shelf.trending_series_week", "Trending \(noun) This Week"
            ), request: .trending(mediaType, .week)),
            ShelfSpec(id: "new-releases", heading: .fixed("shelf.new_releases", "New Releases"),
                      request: .discover(newReleasesQuery(mediaType: mediaType, now: now, providerIDs: providerIDs))),
            ShelfSpec(id: "top-rated", heading: .fixed(
                movie ? "shelf.top_rated_movies" : "shelf.top_rated_series", "Top Rated \(noun)"
            ), request: movie ? .movies(.topRated) : .series(.topRated)),
            ShelfSpec(id: "upcoming", heading: .fixed(
                movie ? "shelf.upcoming" : "shelf.coming_soon", movie ? "Upcoming" : "Coming Soon"
            ), request: movie ? .movies(.upcoming) : .discover(upcomingSeriesQuery(now: now))),
        ]
    }

    /// The list a Home shelf continues on, or nil for a shelf that does not page.
    public static func homePageRequest(rowID: String, providerIDs: [Int] = [],
                                       now: Date = Date()) -> ShelfRequest? {
        homeSpecs(providerIDs: providerIDs, now: now).first { $0.id == rowID }?.request
    }

    /// Fetches the four core shelves concurrently. A failed or empty endpoint drops only its shelf. An error is
    /// surfaced only when every endpoint failed; successful empty answers remain a valid empty catalog.
    public func shelves() async throws -> [DiscoveryShelf] {
        try await shelves(Self.homeSpecs(providerIDs: providerIDs, now: now))
    }

    /// The media-specific catalog used by native Movies and Series destinations (`browseSpecs`). Unlike Home's
    /// deliberately mixed spine, every request is scoped to the selected type so filtering the response cannot
    /// collapse a Series screen into the single Top Rated row.
    public func shelves(for mediaType: MediaType) async throws -> [DiscoveryShelf] {
        try await shelves(Self.browseSpecs(for: mediaType, providerIDs: providerIDs, now: now))
    }

    private func shelves(_ specs: [ShelfSpec]) async throws -> [DiscoveryShelf] {
        let results = await withTaskGroup(of: (Int, Outcome).self) { group in
            for (index, spec) in specs.enumerated() {
                group.addTask { (index, await capture { try await fetch(spec.request) }) }
            }
            var byIndex: [Int: Outcome] = [:]
            for await (index, outcome) in group { byIndex[index] = outcome }
            return specs.indices.compactMap { byIndex[$0] }
        }
        try Task.checkCancellation()
        let shelves = zip(specs, results).compactMap { shelf(id: $0.id, heading: $0.heading, outcome: $1) }
        if shelves.isEmpty, results.allSatisfy(\.failed), let first = results.first {
            _ = try first.get()
        }
        return shelves
    }

    private func fetch(_ request: ShelfRequest) async throws -> Page<MediaItem> {
        switch request {
        case .trending(let type, let window): try await trending(type, window)
        case .discover(let query): try await discover(query)
        case .movies(let catalog): try await movies(catalog)
        case .series(let catalog): try await series(catalog)
        }
    }
}

public extension TMDBClient {
    /// One page of a shared shelf's list.
    func page(_ request: HomeDiscoveryCatalog.ShelfRequest, page: Int) async throws -> Page<MediaItem> {
        switch request {
        case .trending(let type, let window): try await trending(type, window, page: page)
        case .discover(let query): try await discover(query, page: page)
        case .movies(let catalog): try await movies(catalog, page: page)
        case .series(let catalog): try await series(catalog, page: page)
        }
    }
}

private extension HomeDiscoveryCatalog {
    enum Outcome: Sendable {
        case success(Page<MediaItem>)
        case failure(any Error)

        var failed: Bool {
            if case .failure = self { return true }
            return false
        }

        func get() throws -> Page<MediaItem> {
            switch self {
            case .success(let page): page
            case .failure(let error): throw error
            }
        }
    }

    func capture(_ operation: @escaping @Sendable () async throws -> Page<MediaItem>) async -> Outcome {
        do {
            return .success(try await operation())
        } catch {
            return .failure(error)
        }
    }

    func shelf(id: String, heading: ShelfHeading, outcome: Outcome) -> DiscoveryShelf? {
        guard case .success(let page) = outcome, !page.items.isEmpty else { return nil }
        return DiscoveryShelf(id: id, heading: heading, items: page.items)
    }
}
