import Foundation

/// Every `den://` link, parsed once into the destination it names; each app maps a destination onto its own
/// router and refuses the ones it has no screen for.
///
/// Media identity comes from exactly one location: `/movie/550` or legacy `?type=movie&id=550`.
/// Never select a first/last value from ambiguous input, including a repeated display title or search query.
public enum DenContentLink: Equatable, Sendable {
    /// `den://media/<movie|tv>/<tmdbId>` — a title's page.
    case media(MediaIdentifier, title: String)
    /// `den://search/<query>` or `den://search?q=<query>`.
    case search(String)
    /// `den://tab/<name>`.
    case tab(Tab)
    /// `den://settings[/<sub-screen>]`. The sub-screen name is the app's own vocabulary, so it travels raw.
    case settings(String?)
    /// `den://service/<providerID>` — a streaming service's catalog.
    case service(Int)
    /// `den://person/<tmdbId>` — a person's filmography.
    case person(TMDBID)
    /// `den://sources/<movie|tv>/<tmdbId>` — a title's release list.
    case sources(MediaIdentifier)
    /// `den://season/tv/<tmdbId>/<season>` — a series' season picker.
    case season(MediaIdentifier, season: Int)
    /// `den://play/<mp4|mkv>` — the bundled sample clip (QA and tests).
    case samplePlayback(mkv: Bool)
    /// `den://remote` — the remote-control surface.
    case remote

    /// The top-level destinations `den://tab/<name>` names.
    public enum Tab: String, Sendable, CaseIterable {
        case search, home, movies, series, watchlist, settings
    }

    public static func parse(_ url: URL) -> Self? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "den", components.user == nil,
              components.password == nil, components.port == nil, components.fragment == nil,
              let query = uniqueQuery(components.queryItems ?? []) else { return nil }
        switch components.host?.lowercased() {
        case "media": return media(components, query: query)
        case "search":
            if components.path.isEmpty || components.path == "/" { return .search(query["q"] ?? "") }
            guard query["q"] == nil,
                  let text = components.percentEncodedPath.dropFirst().removingPercentEncoding else { return nil }
            return .search(text)
        case "remote": return .remote
        case let host?: return destination(host, pathParts(components))
        case nil: return nil
        }
    }

    /// The hosts whose arguments are plain path segments.
    private static func destination(_ host: String, _ parts: [String]) -> Self? {
        switch host {
        case "tab":
            guard parts.count == 1, let tab = Tab(rawValue: parts[0]) else { return nil }
            return .tab(tab)
        case "settings":
            return parts.count <= 1 ? .settings(parts.first) : nil
        case "service":
            guard parts.count == 1, let id = Int(parts[0]) else { return nil }
            return .service(id)
        case "play":
            // Any legacy engine-suffixed alias (`mkv-*`) still means the mkv sample.
            return parts.count <= 1 ? .samplePlayback(mkv: parts.first?.hasPrefix("mkv") ?? false) : nil
        default: return titleDestination(host, parts)
        }
    }

    /// The path-segment hosts that address a title, or a person.
    private static func titleDestination(_ host: String, _ parts: [String]) -> Self? {
        switch host {
        case "person":
            guard parts.count == 1, let id = Int(parts[0]), id > 0 else { return nil }
            return .person(TMDBID(id))
        case "sources":
            return title(parts).map(Self.sources)
        case "season":
            guard parts.count == 3, let identifier = title(Array(parts.prefix(2))), let season = Int(parts[2])
            else { return nil }
            return .season(identifier, season: season)
        default: return nil
        }
    }

    private static func title(_ parts: [String]) -> MediaIdentifier? {
        guard parts.count == 2, let type = MediaType(rawValue: parts[0]), type != .person,
              let id = Int(parts[1]), id > 0 else { return nil }
        return MediaIdentifier(id, type)
    }

    private static func pathParts(_ components: URLComponents) -> [String] {
        components.percentEncodedPath.split(separator: "/").compactMap { String($0).removingPercentEncoding }
    }

    /// The path form also works with older tvOS clients. URLComponents owns all query escaping.
    public static func mediaURL(_ identifier: MediaIdentifier, title: String? = nil) -> URL? {
        guard identifier.id.rawValue > 0, identifier.mediaType != .person else { return nil }
        var components = URLComponents()
        components.scheme = "den"
        components.host = "media"
        components.path = "/\(identifier.mediaType.rawValue)/\(identifier.id.rawValue)"
        if let title { components.queryItems = [URLQueryItem(name: "title", value: title)] }
        return components.url
    }

    /// Search producers use the query form so slashes, ampersands and non-ASCII text remain one query value.
    public static func searchURL(_ query: String) -> URL? {
        var components = URLComponents()
        components.scheme = "den"
        components.host = "search"
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        return components.url
    }

    private static func uniqueQuery(_ items: [URLQueryItem]) -> [String: String]? {
        var values: [String: String] = [:]
        for item in items {
            guard values.updateValue(item.value ?? "", forKey: item.name) == nil else { return nil }
        }
        return values
    }

    private static func media(_ components: URLComponents, query: [String: String]) -> Self? {
        let rawType: String?
        let rawID: String?
        if components.path.isEmpty || components.path == "/" {
            rawType = query["type"]
            rawID = query["id"]
        } else {
            let parts = components.path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, query["type"] == nil, query["id"] == nil else { return nil }
            rawType = String(parts[0])
            rawID = String(parts[1])
        }
        guard let rawType, let type = MediaType(rawValue: rawType), type != .person,
              let rawID, !rawID.isEmpty, rawID.utf8.allSatisfy({ (48...57).contains($0) }),
              let id = Int(rawID), id > 0 else { return nil }
        return .media(MediaIdentifier(id, type), title: query["title"] ?? "")
    }
}
