import Foundation

/// Builds links into the YouTube app (tvOS routes these to YouTube when installed).
public enum YouTube {
    /// Opens a specific video by its YouTube key.
    public static func watchURL(key: String) -> URL? {
        URL(string: "https://www.youtube.com/watch?v=\(key)")
    }

    /// Searches YouTube for "<title> trailer" — the fallback when no key is known.
    public static func searchTrailerURL(title: String) -> URL? {
        var components = URLComponents(string: "https://www.youtube.com/results")
        components?.queryItems = [URLQueryItem(name: "search_query", value: "\(title) trailer")]
        return components?.url
    }
}
