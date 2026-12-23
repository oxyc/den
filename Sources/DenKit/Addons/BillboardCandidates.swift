import Foundation

/// TMDB's trending and current-release lists, offered to atlas's `POST /recommend` as candidates for a member's
/// billboard, so a title only TMDB has pushed yet (a series whose new season aired this week) can still lead. Den Web's
/// relay adds the same five lists (den-edge `billboard.rs`); the TV and the phone ask atlas directly, so they offer
/// them here, each only for the surface's own types.
public enum BillboardCandidates {
    public typealias Fetch = @Sendable () async throws -> [MediaItem]

    /// Where the five lists come from.
    public struct Lists: Sendable {
        public let trendingMovies: Fetch
        public let trendingSeries: Fetch
        public let nowPlaying: Fetch
        public let upcoming: Fetch
        public let onTheAir: Fetch

        public init(trendingMovies: @escaping Fetch, trendingSeries: @escaping Fetch, nowPlaying: @escaping Fetch,
                    upcoming: @escaping Fetch, onTheAir: @escaping Fetch) {
            self.trendingMovies = trendingMovies; self.trendingSeries = trendingSeries
            self.nowPlaying = nowPlaying; self.upcoming = upcoming; self.onTheAir = onTheAir
        }

        /// The lists' first pages from TMDB.
        public init(client: TMDBClient) {
            self.init(trendingMovies: { try await client.trending(.movie, .week).items },
                      trendingSeries: { try await client.trending(.tv, .week).items },
                      nowPlaying: { try await client.movies(.nowPlaying).items },
                      upcoming: { try await client.movies(.upcoming).items },
                      onTheAir: { try await client.series(.onTheAir).items })
        }
    }

    /// The candidates for `surface`: trending films and series (rankings, so a place in them counts), then now
    /// playing, upcoming and on the air. A surface leaves out the other type's lists; a list that fails is offered
    /// empty and logged, and the request goes on without it.
    public static func offered(surface: BillboardSurface, from lists: Lists) async -> [RecommendRequest.OfferedList] {
        let movies = surface != .series, series = surface != .movies
        async let hotMovies = fetch("trending movies", movies, lists.trendingMovies)
        async let hotSeries = fetch("trending series", series, lists.trendingSeries)
        async let playing = fetch("now playing", movies, lists.nowPlaying)
        async let soon = fetch("upcoming", movies, lists.upcoming)
        async let airing = fetch("on the air", series, lists.onTheAir)
        return [.init(items: await hotMovies, ranked: true), .init(items: await hotSeries, ranked: true),
                .init(items: await playing, ranked: false), .init(items: await soon, ranked: false),
                .init(items: await airing, ranked: false)]
    }

    private static func fetch(_ what: String, _ wanted: Bool, _ list: Fetch) async -> [MediaItem] {
        guard wanted else { return [] }
        do {
            return try await list()
        } catch {
            DenLog.shared.warning(.app, "billboard: \(what) not offered to atlas: \(DenLog.errorClass(error))")
            return []
        }
    }
}
