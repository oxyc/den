import Foundation

public enum RatingsError: Error, Equatable, Sendable {
    /// No ratings for the title: OMDb has none, or den-edge keeps none and nobody asking may look it up.
    case notFound
    case http(Int)
    case decoding(String)
    case transport(String)
}

/// Fetches IMDb/RT/Metacritic ratings through den-edge's `/ratings`, which asks OMDb once per title
/// and keeps the answer, in OMDb's own shape, for every TV and browser. This TV's own OMDb key (`X-API-KEY`) or its
/// library there (`x-den-library-member`) lets den-edge look up a title nobody has opened yet; without either, a kept
/// title still shows. The client keeps no cache of its own: the app wraps its `HTTPClient` in a `CachingHTTPClient`,
/// so den-edge's `max-age` decides how long an answer — or a title known to have none — is kept.
public final class RatingsClient: StatusMappedClient {
    let http: any HTTPClient
    func transportError(_ description: String) -> any Error { RatingsError.transport(description) }
    func statusError(_ code: Int) -> any Error { code == 404 ? RatingsError.notFound : RatingsError.http(code) }
    private let baseURL: URL
    private let apiKey: @Sendable () -> String
    private let member: @Sendable () -> LibraryWire.Keys?

    /// - Parameters:
    ///   - baseURL: den-edge.
    ///   - apiKey: this TV's own OMDb key, read per request; empty for none.
    ///   - member: the library this TV holds on that den-edge, read per request.
    public init(
        httpClient: any HTTPClient,
        baseURL: URL,
        apiKey: @escaping @Sendable () -> String = { "" },
        member: @escaping @Sendable () -> LibraryWire.Keys? = { nil }
    ) {
        self.http = httpClient
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.member = member
    }

    public func ratings(for imdb: IMDbID) async throws -> Ratings {
        var request = URLRequest(url: baseURL.appending(path: "ratings/imdb/\(imdb.rawValue)"))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let key = apiKey()
        if !key.isEmpty { request.setValue(key, forHTTPHeaderField: "X-API-KEY") }
        if let member = member() {
            request.setValue("\(member.id):\(member.member)", forHTTPHeaderField: "x-den-library-member")
        }
        return try decode(try await perform(request))
    }

    /// Whether OMDb takes `key`: den-edge asks OMDb with it for a title every working key finds. A refused key throws
    /// `.http(401)`.
    public func check(key: String) async throws {
        var request = URLRequest(url: baseURL.appending(path: "ratings/check"))
        request.setValue(key, forHTTPHeaderField: "X-API-KEY")
        _ = try await perform(request)
    }

    private func decode(_ data: Data) throws -> Ratings {
        let wire = try decodeJSON(OMDbWire.Response.self, from: data) { RatingsError.decoding($0) }
        guard wire.isSuccess else { throw RatingsError.notFound }
        return wire.toRatings()
    }
}
