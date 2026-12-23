import Foundation

public enum URLBuildError: Error, Equatable, Sendable { case malformed }

public extension URL {
    /// This URL with an optional `path` appended and `query` items applied — **throwing** instead of the
    /// `URLComponents(url:)!` / `components.url!` force-unwraps the API clients hand-rolled, which could
    /// crash on a malformed (user-typed) server URL. Callers create the `URLRequest` + add auth headers.
    func appending(path: String? = nil, query: [URLQueryItem] = []) throws -> URL {
        let base = path.map { appendingPathComponent($0) } ?? self
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw URLBuildError.malformed
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw URLBuildError.malformed }
        return url
    }
}
