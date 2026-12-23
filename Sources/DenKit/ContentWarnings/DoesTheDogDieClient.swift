import Foundation

public enum DoesTheDogDieError: Error, Equatable, Sendable {
    /// den-edge has nothing kept for the title and nobody asking may look it up, or doesthedogdie has no such title.
    case notFound
    case http(Int)
    case decoding(String)
    case transport(String)
}

/// doesthedogdie.com content warnings for a title, as den-edge keeps them (`GET /warnings/imdb/<id>`).
///
/// Asked of den-edge rather than of doesthedogdie: den-edge looks a title up once, on the v3 API their terms govern,
/// and keeps it for 30 days for every TV and browser that opens it. A key only decides whether a title nobody has
/// opened yet may be looked up — this TV's own doesthedogdie key when it has one (`X-API-KEY`), or the household's
/// for a member of a library there (`x-den-library-member`). With neither, whatever den-edge keeps is still shown.
///
/// The client keeps no cache of its own: the app wraps its `HTTPClient` in a `CachingHTTPClient`, so den-edge's
/// `max-age` decides how long a title's warnings — or a title known to have none — are kept.
public final class DoesTheDogDieClient: StatusMappedClient {
    let http: any HTTPClient
    func transportError(_ description: String) -> any Error { DoesTheDogDieError.transport(description) }
    func statusError(_ code: Int) -> any Error { code == 404 ? DoesTheDogDieError.notFound : DoesTheDogDieError.http(code) }
    private let baseURL: URL
    private let apiKey: @Sendable () -> String
    private let member: @Sendable () -> LibraryWire.Keys?

    /// - Parameters:
    ///   - baseURL: den-edge.
    ///   - apiKey: this TV's own doesthedogdie key, read per request; empty for none.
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

    /// The title's warnings. `.notFound` when den-edge has none to give; other failures surface as their
    /// `DoesTheDogDieError`. The app-level provider swallows to `nil`, like ratings.
    public func warnings(imdb: IMDbID) async throws -> ContentWarnings {
        var request = URLRequest(url: baseURL.appending(path: "warnings/imdb/\(imdb.rawValue)"))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let key = apiKey()
        if !key.isEmpty { request.setValue(key, forHTTPHeaderField: "X-API-KEY") }
        if let member = member() {
            request.setValue("\(member.id):\(member.member)", forHTTPHeaderField: "x-den-library-member")
        }
        return try decode(try await perform(request))
    }

    /// Whether doesthedogdie takes `key`: den-edge asks them their cheapest question with it. A refused key throws
    /// `.http(401)`.
    public func check(key: String) async throws {
        var request = URLRequest(url: baseURL.appending(path: "warnings/check"))
        request.setValue(key, forHTTPHeaderField: "X-API-KEY")
        _ = try await perform(request)
    }

    private func decode(_ data: Data) throws -> ContentWarnings {
        let wire = try decodeJSON(Wire.Title.self, from: data) { DoesTheDogDieError.decoding($0) }
        return ContentWarnings(dddMediaID: wire.id, all: wire.warnings.map {
            ContentWarning(id: $0.id, topic: $0.name, summary: nil, category: $0.category,
                           yes: $0.yes ?? 0, no: $0.no ?? 0, isSpoiler: $0.spoiler ?? false)
        })
    }

    /// den-edge's shape for a kept title: doesthedogdie's id, and each topic's votes, named.
    enum Wire {
        struct Title: Decodable {
            let id: Int
            let warnings: [Warning]
        }
        struct Warning: Decodable {
            let id: Int
            let name: String
            let category: String?
            let spoiler: Bool?
            let yes: Int?
            let no: Int?
        }
    }
}
