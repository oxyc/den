import Foundation

public struct JellyfinSession: Sendable, Equatable {
    public let serverURL: URL
    public let userID: String
    public let accessToken: String
}

/// Jellyfin Quick Connect handshake (V2-10): show `code` on the TV; the user approves it in
/// their Jellyfin app, then `secret` exchanges for a session.
public struct JellyfinQuickConnect: Sendable, Equatable {
    public let secret: String
    public let code: String
    public init(secret: String, code: String) {
        self.secret = secret
        self.code = code
    }
}

public struct JellyfinItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let year: Int?
    public let type: String          // "Movie" | "Series" | "Episode"
    public let container: MediaContainer
    public let videoCodec: VideoCodec?
}

public enum JellyfinError: Error, Equatable, Sendable {
    case unauthorized
    case http(Int)
    case decoding(String)
    case transport(String)
}

/// Jellyfin client (M2-05) — auth, search, and direct-play URLs for own-library
/// playback. Over the `HTTPClient` seam; contract-tested
/// against recorded fixtures (Jellyfin has an OpenAPI spec).
public final class JellyfinClient: StatusMappedClient {
    let http: any HTTPClient
    func transportError(_ description: String) -> any Error { JellyfinError.transport(description) }
    func statusError(_ code: Int) -> any Error { code == 401 ? JellyfinError.unauthorized : JellyfinError.http(code) }
    private let serverURL: URL
    private let deviceID: String
    private let clientName: String

    public init(httpClient: any HTTPClient, serverURL: URL,
                deviceID: String = "den-tvos", clientName: String = "Den") {
        self.http = httpClient
        self.serverURL = serverURL
        self.deviceID = deviceID
        self.clientName = clientName
    }

    private var authHeader: String {
        "MediaBrowser Client=\"\(clientName)\", Device=\"Apple TV\", DeviceId=\"\(deviceID)\", Version=\"0.1.0\""
    }

    public func authenticate(username: String, password: String) async throws -> JellyfinSession {
        var request = URLRequest(url: serverURL.appendingPathComponent("Users/AuthenticateByName"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(authHeader, forHTTPHeaderField: "X-Emby-Authorization")
        request.httpBody = try JSONEncoder().encode(["Username": username, "Pw": password])

        let data = try await perform(request)
        let wire = try decode(Wire.AuthResponse.self, data)
        return JellyfinSession(serverURL: serverURL, userID: wire.user.id, accessToken: wire.accessToken)
    }

    // MARK: - Quick Connect (V2-10) — code login: initiate → user approves in their app → exchange.

    public func quickConnectInitiate() async throws -> JellyfinQuickConnect {
        var request = URLRequest(url: serverURL.appendingPathComponent("QuickConnect/Initiate"))
        request.httpMethod = "POST"
        request.setValue(authHeader, forHTTPHeaderField: "X-Emby-Authorization")
        let wire = try decode(Wire.QuickConnect.self, try await perform(request))
        return JellyfinQuickConnect(secret: wire.secret, code: wire.code)
    }

    public func quickConnectAuthenticated(secret: String) async throws -> Bool {
        let url = try serverURL.appending(path: "QuickConnect/Connect",
                                          query: [URLQueryItem(name: "secret", value: secret)])
        var request = URLRequest(url: url)
        request.setValue(authHeader, forHTTPHeaderField: "X-Emby-Authorization")
        return try decode(Wire.QuickConnectState.self, try await perform(request)).authenticated
    }

    public func authenticateWithQuickConnect(secret: String) async throws -> JellyfinSession {
        var request = URLRequest(url: serverURL.appendingPathComponent("Users/AuthenticateWithQuickConnect"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(authHeader, forHTTPHeaderField: "X-Emby-Authorization")
        request.httpBody = try JSONEncoder().encode(["Secret": secret])
        let wire = try decode(Wire.AuthResponse.self, try await perform(request))
        return JellyfinSession(serverURL: serverURL, userID: wire.user.id, accessToken: wire.accessToken)
    }

    public func search(term: String, year: Int? = nil, session: JellyfinSession) async throws -> [JellyfinItem] {
        var query = [
            URLQueryItem(name: "searchTerm", value: term),
            URLQueryItem(name: "IncludeItemTypes", value: "Movie,Series"),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "userId", value: session.userID),
            URLQueryItem(name: "Fields", value: "MediaSources"),
        ]
        if let year { query.append(URLQueryItem(name: "years", value: String(year))) }
        var request = URLRequest(url: try serverURL.appending(path: "Items", query: query))
        request.setValue("MediaBrowser Token=\"\(session.accessToken)\"", forHTTPHeaderField: "X-Emby-Authorization")
        let data = try await perform(request)
        return try decode(Wire.ItemsResponse.self, data).items.map { $0.toItem() }
    }

    /// A direct-play URL for an item (no transcode; the engine routes per-file).
    public func streamURL(itemID: String, session: JellyfinSession) -> URL {
        (try? serverURL.appending(path: "Videos/\(itemID)/stream", query: [
            URLQueryItem(name: "static", value: "true"),
            URLQueryItem(name: "api_key", value: session.accessToken),
        ])) ?? serverURL
    }

    /// A `StreamCandidate` for a matched item.
    public func candidate(for item: JellyfinItem, session: JellyfinSession) -> StreamCandidate {
        StreamCandidate(
            id: "jellyfin-\(item.id)", origin: .jellyfin,
            url: streamURL(itemID: item.id, session: session),
            title: item.name, container: item.container, videoCodec: item.videoCodec)
    }

    // MARK: - Transport

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try decodeJSON(type, from: data) { JellyfinError.decoding($0) }
    }

    enum Wire {
        struct AuthResponse: Decodable {
            let user: UserDTO
            let accessToken: String
            enum CodingKeys: String, CodingKey { case user = "User", accessToken = "AccessToken" }
        }
        struct UserDTO: Decodable {
            let id: String
            enum CodingKeys: String, CodingKey { case id = "Id" }
        }
        struct QuickConnect: Decodable {
            let secret: String
            let code: String
            enum CodingKeys: String, CodingKey { case secret = "Secret", code = "Code" }
        }
        struct QuickConnectState: Decodable {
            let authenticated: Bool
            enum CodingKeys: String, CodingKey { case authenticated = "Authenticated" }
        }
        struct ItemsResponse: Decodable {
            let items: [ItemDTO]
            enum CodingKeys: String, CodingKey { case items = "Items" }
        }
        struct ItemDTO: Decodable {
            let id: String
            let name: String
            let productionYear: Int?
            let type: String
            let mediaSources: [MediaSourceDTO]?
            enum CodingKeys: String, CodingKey {
                case id = "Id", name = "Name", productionYear = "ProductionYear"
                case type = "Type", mediaSources = "MediaSources"
            }
            func toItem() -> JellyfinItem {
                let source = mediaSources?.first
                let container = MediaContainer.from(pathExtension: source?.container ?? "")
                let codec = source?.videoCodec.flatMap { VideoCodec(rawValue: $0.lowercased()) }
                return JellyfinItem(id: id, name: name, year: productionYear, type: type,
                                    container: container, videoCodec: codec)
            }
        }
        struct MediaSourceDTO: Decodable {
            let container: String?
            let mediaStreams: [StreamDTO]?
            var videoCodec: String? { mediaStreams?.first { $0.type == "Video" }?.codec }
            enum CodingKeys: String, CodingKey { case container = "Container", mediaStreams = "MediaStreams" }
        }
        struct StreamDTO: Decodable {
            let type: String
            let codec: String?
            enum CodingKeys: String, CodingKey { case type = "Type", codec = "Codec" }
        }
    }
}
