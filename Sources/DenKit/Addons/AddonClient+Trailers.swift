import Foundation

extension AddonClient {
    /// `meta/{type}/{imdbId}.json` (T3) — parsed for trailers. `id` is the bare imdb
    /// id (`tt…`), series-level for shows. Direct-URL trailers play inline; ytIds feed
    /// the Open-in-YouTube floor.
    public func meta(type: MediaType, id: String) async throws -> AddonMeta {
        let path = "meta/\(stremioType(type))/\(id).json"
        let url = baseURL.appendingPathComponent(path)
        let data = try await get(url)
        return try decode(Wire.MetaResponse.self, data).toMeta(asked: url)
    }

    /// Reel/Hearth's current title lookup. It prefers the TMDB id and uses IMDb as a companion hint, matching
    /// Den Web exactly: `/meta/movie/tmdb:157336.json?imdb=tt0816692`. The colon must remain literal because
    /// Reel dispatches on the raw `tmdb:` prefix.
    public func meta(type: MediaType, tmdbID: TMDBID, imdbID: IMDbID) async throws -> AddonMeta {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw AddonError.transport("invalid addon base URL")
        }
        let basePath = components.percentEncodedPath.hasSuffix("/")
            ? String(components.percentEncodedPath.dropLast()) : components.percentEncodedPath
        components.percentEncodedPath = "\(basePath)/meta/\(stremioType(type))/tmdb:\(tmdbID.rawValue).json"
        components.queryItems = [URLQueryItem(name: "imdb", value: imdbID.rawValue)]
        guard let url = components.url else { throw AddonError.transport("invalid addon meta URL") }
        let data = try await get(url)
        return try decode(Wire.MetaResponse.self, data).toMeta(asked: url)
    }

    /// Reel's v2 native-player contract, shared with Den Web. `/prepare` embeds the primary source plan so a
    /// native HLS capability can be mounted immediately without following the legacy `/play` link (which may be
    /// an old cached signature after a Reel deployment). `m/n` is specifically the directly redeemable native
    /// HLS capability; `m/s` needs Edge's transport negotiation and is therefore not exposed as a media URL here.
    ///
    /// The alternates follow the primary, each as the `nativeMaster` Reel mints on its link, so the player falls
    /// back to the next trailer when the primary refuses at play time (age-gated, removed, region-blocked) instead
    /// of the title showing nothing. The primary's link is represented by its plan alone: a missing plan is Reel
    /// saying the primary is unavailable, so it is not offered again through its master.
    public func preparedTrailerURLs(type: MediaType, tmdbID: TMDBID, imdbID: IMDbID) async throws -> [URL] {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw AddonError.transport("invalid addon base URL")
        }
        let basePath = components.percentEncodedPath.hasSuffix("/")
            ? String(components.percentEncodedPath.dropLast()) : components.percentEncodedPath
        components.percentEncodedPath = "\(basePath)/prepare/\(stremioType(type))/tmdb:\(tmdbID.rawValue).json"
        components.queryItems = [
            URLQueryItem(name: "v", value: "2"),
            URLQueryItem(name: "surface", value: "audible"),
            URLQueryItem(name: "player", value: "native"),
            URLQueryItem(name: "intent", value: "play"),
            URLQueryItem(name: "imdb", value: imdbID.rawValue)
        ]
        guard let asked = components.url else { throw AddonError.transport("invalid trailer prepare URL") }
        let answer = try decode(ReelPrepareAnswer.self, try await get(asked))
        var seen = Set<URL>()
        let media = { (raw: String) -> URL? in
            guard let url = URL(string: raw, relativeTo: self.baseURL.appendingPathComponent("/"))?.absoluteURL,
                  Self.acceptsAddonURL(url), seen.insert(url).inserted else { return nil }
            return url
        }
        let primary: [URL] = (answer.primaryPlan?.sources ?? []).compactMap { source in
            switch source.delivery.type {
            case "external":
                return source.delivery.url.flatMap(media)
            case "reel":
                guard let capability = source.delivery.capability, capability.hasPrefix("m/n/") else { return nil }
                return media(capability)
            default:
                return nil
            }
        }
        let alternates: [URL] = (answer.meta?.links ?? []).compactMap { link in
            guard link.planUrl == nil || link.planUrl != answer.primary?.planUrl,
                  let playlist = link.nativePlaylist, playlist.hasPrefix("m/n/") else { return nil }
            return media(playlist)
        }
        return primary + alternates
    }
}

private struct ReelPrepareAnswer: Decodable {
    let primaryPlan: Plan?
    let primary: Primary?
    let meta: Meta?

    struct Primary: Decodable { let planUrl: String? }
    struct Meta: Decodable { let links: [Link]? }
    struct Link: Decodable {
        let planUrl: String?
        /// The candidate's native HLS playlist capability (Reel's `nativeMaster`).
        let nativePlaylist: String?

        enum CodingKeys: String, CodingKey {
            case planUrl
            case nativePlaylist = "nativeMaster"
        }
    }
    struct Plan: Decodable { let sources: [Source] }
    struct Source: Decodable { let delivery: Delivery }
    struct Delivery: Decodable {
        let type: String
        let url: String?
        let capability: String?
    }
}
