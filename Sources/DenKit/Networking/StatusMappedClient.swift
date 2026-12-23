import Foundation

/// Clients whose transport is "GET/POST → 2xx is the body, everything else is one of my errors". The
/// `do/catch → .transport` + non-2xx `switch` was copied across Jellyfin/Plex/Ratings (drifting on which
/// codes they broke out); this implements `perform` once and lets each map its own statuses.
///
/// Not adopted by Addon (its `get` streams a size-capped body) — that transport is genuinely different.
protocol StatusMappedClient: Sendable {
    var http: any HTTPClient { get }
    /// Wrap a transport failure (no HTTP response) as the client's error.
    func transportError(_ description: String) -> any Error
    /// Map a non-2xx status code to the client's error (401/429/etc.).
    func statusError(_ code: Int) -> any Error
}

extension StatusMappedClient {
    /// Perform a request: 2xx returns the body; a transport failure or non-2xx maps to the client's error.
    func perform(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await http.data(for: request)
        } catch {
            throw transportError(String(describing: error))
        }
        guard (200...299).contains(response.statusCode) else { throw statusError(response.statusCode) }
        return data
    }
}
