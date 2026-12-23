import DenKit
import Foundation
import Synchronization

/// A credential-free view of one household media-server connection.
///
/// The synchronized URL, user id and token stay inside the settings bridge. Presentation receives only a
/// normalized origin, never a path, query, fragment, token, or account identifier.
public struct PairedServerConnection: Sendable, Equatable, Identifiable {
    public let kind: ConnectedServer.Kind
    public let origin: String
    public var id: ConnectedServer.Kind { kind }

    public var name: String {
        switch kind {
        case .jellyfin: "Jellyfin"
        case .plex: "Plex"
        }
    }
}

/// Profile tracker state deliberately contains no token or stable provider account id.
public struct PairedTrackerConnection: Sendable, Equatable, Identifiable {
    public enum Provider: String, Sendable, CaseIterable { case simkl }
    public let provider: Provider
    public var id: Provider { provider }
    public var name: String { "SIMKL" }
}

/// Display-safe SIMKL PIN challenge. Access tokens never cross this boundary.
public struct PairedSimklChallenge: Sendable, Equatable {
    public let userCode: String
    public let verificationURL: URL
    public let interval: TimeInterval
    public let expiresAt: Date
    let operation: UInt64

    init(pin: SimklPin, operation: UInt64, now: Date = Date()) {
        userCode = pin.userCode
        verificationURL = URL(string: pin.verificationURL) ?? URL(string: "https://simkl.com/pin")!
        interval = max(TimeInterval(pin.interval), 1)
        expiresAt = now.addingTimeInterval(TimeInterval(pin.expiresIn))
        self.operation = operation
    }
}

/// Household-scoped server members of `set:servers` plus their paired token members in `set:keys`.
///
/// This actor is an in-memory capability boundary. It restores secrets only from the encrypted log, exposes only
/// `PairedServerConnection`, and will not become a writer until a pull has reached the authenticated head.
actor PairedServerSettings {
    struct Receipt: Sendable {
        fileprivate let servers: [ConnectedServer.Kind: ConnectedServer]
        fileprivate let edited: Set<ConnectedServer.Kind>
        fileprivate let revision: UInt64
    }

    private struct State: Sendable {
        var active = true
        var authorized = false
        var servers: [ConnectedServer.Kind: ConnectedServer] = [:]
        var edited = Set<ConnectedServer.Kind>()
        var revision: UInt64 = 0
    }

    private nonisolated let state = Mutex(State())

    func hydrate(_ snapshot: [String: [String: ConfigValue?]]) {
        state.withLock { state in
            guard state.active, !Task.isCancelled else { return }
            let serverValues = snapshot["servers"] ?? [:]
            let keys = snapshot["keys"] ?? [:]
            for kind in ConnectedServer.Kind.allCases {
                let name = kind.rawValue
                let connection: ConnectedServer?
                guard case .string(let rawURL)? = Self.value(serverValues, name),
                      case .string(let token)? = Self.value(keys, name), !token.isEmpty,
                      let url = URL(string: rawURL), Self.acceptsCredentialTarget(url) else {
                    connection = nil
                    if state.edited.contains(kind), state.servers[kind] != connection { continue }
                    state.edited.remove(kind)
                    state.servers[kind] = connection
                    continue
                }
                let userID: String?
                if kind == .jellyfin {
                    guard case .string(let user)? = Self.value(serverValues, "jellyfin.user"), !user.isEmpty else {
                        connection = nil
                        if state.edited.contains(kind), state.servers[kind] != connection { continue }
                        state.edited.remove(kind)
                        state.servers[kind] = connection
                        continue
                    }
                    userID = user
                } else {
                    userID = nil
                }
                connection = ConnectedServer(kind: kind, url: url, userID: userID, token: token)
                if state.edited.contains(kind), state.servers[kind] != connection { continue }
                state.edited.remove(kind)
                state.servers[kind] = connection
            }
            state.revision &+= 1
        }
    }

    func apply(_ changes: [String: [String: ConfigValue?]]) {
        // LibraryLog hydrates the complete cursor before `apply`; retaining a second partial-merge path here would
        // risk pairing a changed origin with an older token. The complete authenticated snapshot is authoritative.
        _ = changes
    }

    func authorize(reachedHead: Bool) {
        state.withLock { state in
            guard state.active else { return }
            state.authorized = reachedHead
        }
    }

    func settings() -> [String: [String: ConfigValue?]] {
        state.withLock { state in
            guard state.active, state.authorized, !Task.isCancelled, !state.edited.isEmpty else { return [:] }
            var servers: [String: ConfigValue?] = [:]
            var keys: [String: ConfigValue?] = [:]
            for kind in state.edited {
                let connection = state.servers[kind]
                servers.updateValue(connection.map { .string($0.url.absoluteString) }, forKey: kind.rawValue)
                keys.updateValue(connection.map { .string($0.token) }, forKey: kind.rawValue)
                if kind == .jellyfin {
                    servers.updateValue(connection?.userID.map(ConfigValue.string), forKey: "jellyfin.user")
                }
            }
            return ["servers": servers, "keys": keys]
        }
    }

    func snapshot() -> [PairedServerConnection]? {
        state.withLock { state in
            guard state.active, state.authorized, !Task.isCancelled else { return nil }
            return state.servers.values.compactMap { server in
                guard let origin = Self.origin(server.url) else { return nil }
                return PairedServerConnection(kind: server.kind, origin: origin)
            }.sorted { $0.name < $1.name }
        }
    }

    func replace(_ server: ConnectedServer) -> Receipt? {
        state.withLock { state in
            guard state.active, state.authorized, !Task.isCancelled, Self.acceptsCredentialTarget(server.url),
                  !server.token.isEmpty,
                  server.kind != .jellyfin || server.userID?.isEmpty == false else { return nil }
            guard state.servers[server.kind] != server else { return nil }
            let receipt = Receipt(servers: state.servers, edited: state.edited, revision: state.revision &+ 1)
            state.servers[server.kind] = server
            state.edited.insert(server.kind)
            state.revision &+= 1
            return receipt
        }
    }

    func remove(_ kind: ConnectedServer.Kind) -> Receipt? {
        state.withLock { state in
            guard state.active, state.authorized, !Task.isCancelled, state.servers[kind] != nil else { return nil }
            let receipt = Receipt(servers: state.servers, edited: state.edited, revision: state.revision &+ 1)
            state.servers[kind] = nil
            state.edited.insert(kind)
            state.revision &+= 1
            return receipt
        }
    }

    func rollback(_ receipt: Receipt) {
        state.withLock { state in
            guard state.active, state.revision == receipt.revision else { return }
            state.servers = receipt.servers
            state.edited = receipt.edited
            state.revision &+= 1
        }
    }

    nonisolated func invalidateAuthorization() {
        state.withLock { $0.authorized = false }
    }

    nonisolated func deactivate() {
        state.withLock {
            $0.active = false
            $0.authorized = false
            $0.servers.removeAll(keepingCapacity: false)
            $0.edited.removeAll(keepingCapacity: false)
        }
    }

    private nonisolated static func value(_ group: [String: ConfigValue?], _ key: String) -> ConfigValue? {
        group.keys.contains(key) ? group[key].flatMap { $0 } : nil
    }

    nonisolated static func acceptsCredentialTarget(_ url: URL) -> Bool {
        guard url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.scheme == "https" || url.scheme == "http" else { return false }
        return AddonClient.acceptsAddonURL(url)
    }

    private nonisolated static func origin(_ url: URL) -> String? {
        guard acceptsCredentialTarget(url), let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else { return nil }
        var result = "\(scheme)://\(host)"
        if let port = url.port { result += ":\(port)" }
        return result
    }
}
