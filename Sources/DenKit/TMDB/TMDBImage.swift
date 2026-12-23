import Foundation

/// Builds right-sized TMDB image URLs (CC-15):
/// never request `original` for a grid; use `w185`/`w342` posters, `w780`/`w1280`
/// backdrops. The base + sizes come from `/configuration`; sensible defaults baked in.
public struct TMDBImage: Sendable, Equatable {
    public static let defaultBaseURL = URL(string: "https://image.tmdb.org/t/p/")!

    public enum PosterSize: String, Sendable { case w154, w185, w342, w500, original }
    public enum BackdropSize: String, Sendable { case w300, w780, w1280, original }
    public enum ProfileSize: String, Sendable { case w45, w185, h632, original }
    public enum StillSize: String, Sendable { case w92, w185, w300, w500, original }
    public enum LogoSize: String, Sendable { case w45, w92, w154, w185, w300, original }

    let baseURL: URL
    public init(baseURL: URL = TMDBImage.defaultBaseURL) { self.baseURL = baseURL }

    public func poster(_ path: String?, _ size: PosterSize = .w342) -> URL? {
        url(path, size.rawValue)
    }
    public func backdrop(_ path: String?, _ size: BackdropSize = .w780) -> URL? {
        url(path, size.rawValue)
    }
    public func profile(_ path: String?, _ size: ProfileSize = .w185) -> URL? {
        url(path, size.rawValue)
    }
    public func still(_ path: String?, _ size: StillSize = .w300) -> URL? {
        url(path, size.rawValue)
    }
    /// A watch-provider / network logo (small — provider logos are tiny).
    public func logo(_ path: String?, _ size: LogoSize = .w92) -> URL? {
        url(path, size.rawValue)
    }

    private func url(_ path: String?, _ size: String) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        // A caller may hand us an already-absolute image URL (e.g. an addon catalog's own poster,
        // hosted off-TMDB) — pass it through untouched instead of nesting it under the TMDB base.
        if path.hasPrefix("http://") || path.hasPrefix("https://") { return URL(string: path) }
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return baseURL.appendingPathComponent(size).appendingPathComponent(trimmed)
    }
}
