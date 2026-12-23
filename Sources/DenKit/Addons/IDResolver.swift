import Foundation

/// A Stremio stream id (M3-02). Movies key on the IMDb id; series episodes on the
/// **series'** IMDb id + season:episode (`ttXXXXXXX:S:E`).
public enum StreamID: Sendable, Equatable {
    case movie(IMDbID)
    case episode(series: IMDbID, season: Int, episode: Int)

    /// The id string addons expect in `/stream/{type}/{id}.json`.
    public var stremioID: String {
        switch self {
        case .movie(let imdb): return imdb.rawValue
        case .episode(let imdb, let season, let episode): return "\(imdb.rawValue):\(season):\(episode)"
        }
    }

    public var mediaType: MediaType {
        if case .movie = self { return .movie }
        return .tv
    }
}

/// The outcome of resolving a title to an addon-playable id.
public enum IDResolution: Sendable, Equatable {
    case resolved(StreamID)
    /// No `imdb_id` upstream → a clear "discovery-only, no streams" state (SPEC
    /// "Identity is a typed key"; missing imdb_id → tested path).
    case noIMDb
}

/// The minimal TMDB surface the resolver needs (so it unit-tests with a fake).
public protocol ExternalIDSource: Sendable {
    func externalIDs(_ id: MediaIdentifier) async throws -> ExternalIDs
}

extension TMDBClient: ExternalIDSource {}

/// Resolves a TMDB `(id, mediaType)` to a Stremio stream id via the IMDb bridge (M3-02 / PLAN). Not cached
/// here: `external_ids` is one of the TMDB answers the app's disk cache keeps for a month, so a repeat lookup
/// never reaches the network. **Episode/season divergence (CC-14):** TMDB numbering can
/// differ from the IMDb/TVDB ordering upstream stream addons use (split seasons, specials) →
/// "next episode" may resolve the wrong stream; the fallback is a clean "no source"
/// state (M3-04) when the addon returns nothing, with fixtures for known-divergent shows.
public final class IDResolver: Sendable {
    private let source: any ExternalIDSource

    public init(source: any ExternalIDSource) {
        self.source = source
    }

    public func resolveMovie(_ id: MediaIdentifier) async throws -> IDResolution {
        guard let imdb = try await imdbID(for: id) else { return .noIMDb }
        return .resolved(.movie(imdb))
    }

    public func resolveEpisode(seriesID: MediaIdentifier, season: Int, episode: Int) async throws -> IDResolution {
        guard let imdb = try await imdbID(for: seriesID) else { return .noIMDb }
        return .resolved(.episode(series: imdb, season: season, episode: episode))
    }

    private func imdbID(for id: MediaIdentifier) async throws -> IMDbID? {
        try await source.externalIDs(id).imdb
    }
}
