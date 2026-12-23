import Foundation

public struct PlexItem: Sendable, Equatable, Identifiable {
    public let id: String          // ratingKey
    public let title: String
    public let year: Int?
    public let type: String        // "movie" | "show"
    public let container: MediaContainer
    public let videoCodec: VideoCodec?
    public let partKey: String     // e.g. /library/parts/9/file.mkv
}

public enum PlexError: Error, Equatable, Sendable {
    case unauthorized
    case http(Int)
    case decoding(String)
    case transport(String)
}

/// Plex client (M2-06) — token-based search + direct-play URLs for own-library
/// playback. (Quick-Connect-style code login is V2-10.) Over the `HTTPClient` seam;
/// contract-tested against a recorded fixture.
public final class PlexClient: StatusMappedClient {
    let http: any HTTPClient
    func transportError(_ description: String) -> any Error { PlexError.transport(description) }
    func statusError(_ code: Int) -> any Error { code == 401 ? PlexError.unauthorized : PlexError.http(code) }
    private let serverURL: URL
    private let token: String

    public init(httpClient: any HTTPClient, serverURL: URL, token: String) {
        self.http = httpClient
        self.serverURL = serverURL
        self.token = token
    }

    public func search(term: String, year: Int? = nil) async throws -> [PlexItem] {
        let url = try serverURL.appending(path: "search", query: [
            URLQueryItem(name: "query", value: term),
            URLQueryItem(name: "X-Plex-Token", value: token),
        ])
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data = try await perform(request)
        let items = try decode(Wire.Response.self, data).mediaContainer.metadata?.compactMap { $0.toItem() } ?? []
        guard let year else { return items }
        return items.filter { $0.year == year }
    }

    public func streamURL(partKey: String) -> URL {
        (try? serverURL.appending(path: partKey,
                                  query: [URLQueryItem(name: "X-Plex-Token", value: token)])) ?? serverURL
    }

    public func candidate(for item: PlexItem) -> StreamCandidate {
        StreamCandidate(
            id: "plex-\(item.id)", origin: .plex,
            url: streamURL(partKey: item.partKey),
            title: item.title, container: item.container, videoCodec: item.videoCodec)
    }

    // MARK: - Transport

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try decodeJSON(type, from: data) { PlexError.decoding($0) }
    }

    enum Wire {
        struct Response: Decodable {
            let mediaContainer: Container
            enum CodingKeys: String, CodingKey { case mediaContainer = "MediaContainer" }
        }
        struct Container: Decodable {
            let metadata: [Metadata]?
            enum CodingKeys: String, CodingKey { case metadata = "Metadata" }
        }
        struct Metadata: Decodable {
            let ratingKey: String
            let title: String
            let year: Int?
            let type: String
            let media: [MediaDTO]?
            enum CodingKeys: String, CodingKey {
                case ratingKey, title, year, type, media = "Media"
            }
            func toItem() -> PlexItem? {
                guard let source = media?.first, let part = source.part?.first else { return nil }
                return PlexItem(
                    id: ratingKey, title: title, year: year, type: type,
                    container: MediaContainer.from(pathExtension: source.container ?? ""),
                    videoCodec: source.videoCodec.flatMap { VideoCodec(rawValue: $0.lowercased()) },
                    partKey: part.key)
            }
        }
        struct MediaDTO: Decodable {
            let container: String?
            let videoCodec: String?
            let part: [PartDTO]?
            enum CodingKeys: String, CodingKey { case container, videoCodec, part = "Part" }
        }
        struct PartDTO: Decodable { let key: String }
    }
}

/// Plex PIN/link login (V2-10): request a PIN, show the code (+ plex.tv/link), then poll until
/// the user links it and an auth token is issued. Hits plex.tv (not the user's server), so it's
/// a standalone helper over the HTTPClient seam.
public struct PlexPIN: Sendable, Equatable {
    public let id: Int
    public let code: String
    public init(id: Int, code: String) {
        self.id = id
        self.code = code
    }
}

public struct PlexAuth: Sendable {
    public enum PlexAuthError: Error, Equatable { case denied, http(Int), badResponse }

    private let http: any HTTPClient
    private let base: URL

    public init(http: any HTTPClient, base: URL = URL(string: "https://plex.tv/api/v2")!) {
        self.http = http
        self.base = base
    }

    private struct PINWire: Decodable { let id: Int; let code: String; let authToken: String? }

    public func requestPIN(clientID: String) async throws -> PlexPIN {
        var request = URLRequest(url: base.appendingPathComponent("pins"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(clientID, forHTTPHeaderField: "X-Plex-Client-Identifier")
        request.httpBody = Data("strong=true".utf8)
        let (data, response) = try await http.data(for: request)
        try validate(response)
        guard let wire = try? JSONDecoder().decode(PINWire.self, from: data) else { throw PlexAuthError.badResponse }
        return PlexPIN(id: wire.id, code: wire.code)
    }

    /// Returns the auth token once the user has linked the PIN, or nil while still pending.
    public func pollPIN(id: Int, clientID: String) async throws -> String? {
        var request = URLRequest(url: base.appendingPathComponent("pins/\(id)"))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(clientID, forHTTPHeaderField: "X-Plex-Client-Identifier")
        let (data, response) = try await http.data(for: request)
        try validate(response)
        let wire = try? JSONDecoder().decode(PINWire.self, from: data)
        guard let wire else { throw PlexAuthError.badResponse }
        let token = wire.authToken
        return (token?.isEmpty == false) ? token : nil
    }

    private func validate(_ response: HTTPURLResponse) throws {
        guard !(200..<300).contains(response.statusCode) else { return }
        throw response.statusCode == 401 || response.statusCode == 403
            ? PlexAuthError.denied : PlexAuthError.http(response.statusCode)
    }
}
