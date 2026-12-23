import Foundation

/// A Jellyfin or Plex server the user connected (M2-08). `token` is sensitive — the app persists it in
/// the Keychain (CC-07), never in the synced DB or logs; the rest is plain metadata.
public struct ConnectedServer: Sendable, Equatable, Codable, Identifiable {
    public enum Kind: String, Sendable, Codable, CaseIterable { case jellyfin, plex }
    public let kind: Kind
    public let url: URL
    public let userID: String?   // Jellyfin only
    public let token: String

    public var id: String { "\(kind.rawValue):\(url.absoluteString)" }

    public init(kind: Kind, url: URL, userID: String?, token: String) {
        self.kind = kind
        self.url = url
        self.userID = userID
        self.token = token
    }
}

/// The real auth path behind Settings → "Connect" (M2-08). Authenticates against the user's
/// Jellyfin/Plex server and returns a `ConnectedServer`; throws on bad credentials. Headless +
/// deterministic via an injected `HTTPClient`.
public struct ServerConnector: Sendable {
    private let http: any HTTPClient

    public init(http: any HTTPClient) { self.http = http }

    /// Jellyfin: username/password → an access token (throws on 401/unreachable).
    public func connectJellyfin(url: URL, username: String, password: String) async throws -> ConnectedServer {
        let session = try await JellyfinClient(httpClient: http, serverURL: url)
            .authenticate(username: username, password: password)
        return ConnectedServer(kind: .jellyfin, url: url, userID: session.userID, token: session.accessToken)
    }

    /// Plex: validate the supplied token with one authenticated request (a bad token throws).
    public func connectPlex(url: URL, token: String) async throws -> ConnectedServer {
        _ = try await PlexClient(httpClient: http, serverURL: url, token: token)
            .search(term: "den-connect-probe")
        return ConnectedServer(kind: .plex, url: url, userID: nil, token: token)
    }

    /// Check a server connected elsewhere (another device, through the library log): one authenticated request
    /// with its token. Throws when the token doesn't work there, the server can't be reached, or a Jellyfin server
    /// has no user id.
    public func check(_ server: ConnectedServer) async throws {
        switch server.kind {
        case .jellyfin:
            guard let userID = server.userID, !userID.isEmpty else { throw JellyfinError.unauthorized }
            let session = JellyfinSession(serverURL: server.url, userID: userID, accessToken: server.token)
            _ = try await JellyfinClient(httpClient: http, serverURL: server.url)
                .search(term: "den-connect-probe", session: session)
        case .plex:
            _ = try await connectPlex(url: server.url, token: server.token)
        }
    }
}
