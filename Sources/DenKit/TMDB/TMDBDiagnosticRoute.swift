/// A bounded TMDB route template for diagnostics. Dynamic segments never leave this boundary, and a future route
/// fails closed to one constant label rather than exposing an identifier or query-shaped path.
enum TMDBDiagnosticRoute {
    private static let exact: Set<String> = [
        "/search/multi", "/search/movie", "/search/tv",
        "/movie/popular", "/movie/top_rated", "/movie/upcoming", "/movie/now_playing",
        "/tv/popular", "/tv/top_rated", "/tv/on_the_air", "/tv/airing_today",
        "/trending/movie/day", "/trending/movie/week", "/trending/tv/day", "/trending/tv/week",
        "/discover/movie", "/discover/tv",
        "/watch/providers/movie", "/watch/providers/tv", "/watch/providers/regions",
    ]
    private static let identityRoots = [
        "movie": "/movie/:id", "tv": "/tv/:id", "collection": "/collection/:id",
        "person": "/person/:id",
    ]
    private static let titleSuffixes = Set([
        "keywords", "credits", "external_ids", "videos", "recommendations", "similar",
    ])

    static func label(_ path: String) -> String {
        if exact.contains(path) { return path }
        let segments = path.split(separator: "/", omittingEmptySubsequences: true)
        guard segments.count >= 2, isDecimal(segments[1]), let root = identityRoots[String(segments[0])]
        else { return "/:unknown" }
        if segments.count == 2 { return root }
        if segments.count == 3 {
            let suffix = String(segments[2])
            if segments[0] == "person", suffix == "combined_credits" { return "/person/:id/combined_credits" }
            if segments[0] == "movie" || segments[0] == "tv", titleSuffixes.contains(suffix) {
                return "\(root)/\(suffix)"
            }
        }
        if segments.count == 4, segments[0] == "tv", segments[2] == "season", isDecimal(segments[3]) {
            return "/tv/:id/season/:number"
        }
        if segments.count == 4, segments[0] == "movie" || segments[0] == "tv",
           segments[2] == "watch", segments[3] == "providers" {
            return "\(root)/watch/providers"
        }
        return "/:unknown"
    }

    private static func isDecimal(_ value: Substring) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }
}

extension TMDBError {
    /// A closed diagnostic category. The associated transport/decoding strings remain available to the caller but
    /// never enter DenLog because lower layers may include a URL, query, payload value, or other user-correlatable data.
    var diagnosticCategory: String {
        switch self {
        case .missingAPIKey: "missing_api_key"
        case .notFound: "not_found"
        case .unauthorized: "unauthorized"
        case .rateLimited: "rate_limited"
        case .temporarilyUnavailable: "temporarily_unavailable"
        case .server: "server"
        case .unexpectedStatus: "unexpected_status"
        case .decoding: "decoding"
        case .transport: "transport"
        }
    }
}
