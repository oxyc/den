import DenKit
import Foundation
import Observation

/// Persists connected Jellyfin/Plex servers (M2-08). Metadata in `UserDefaults`; the access
/// token in the Keychain (CC-07) — never in the synced DB or logs. One server per kind in v1.
@MainActor
@Observable
final class ServerStore {
    /// A server another device wrote to the library log that this TV hasn't taken: the server refused its sign-in
    /// here (`rejected`), or couldn't be reached and is tried again on each sync.
    struct HeldServer: Codable, Equatable, Sendable {
        var url: String
        var userID: String?
        var token: String
        var rejected: Bool
        /// Checks in a row that couldn't reach the server, and when the next one is due.
        var failures: Int?
        var nextAttempt: Date?
    }

    private(set) var servers: [ConnectedServer] = []
    /// Kinds whose metadata is stored but whose token couldn't be read. The library log leaves them out, so a
    /// failed Keychain read doesn't reach every device as a removed server.
    private(set) var unreadable: Set<ConnectedServer.Kind> = []
    /// Servers from the log waiting on this TV, by kind. The TV reports these to the log in place of its own, so
    /// another device's removal or fix still reaches it.
    private(set) var held: [ConnectedServer.Kind: HeldServer] = [:]

    private let defaults: UserDefaults
    private let secure: any SecureStore
    nonisolated static let metaKey = "den.servers.v1"

    init(defaults: UserDefaults = .standard, secure: any SecureStore = AppSecrets.secureStore) {
        self.defaults = defaults
        self.secure = secure
        load()
        loadHeld()
    }

    /// Commits the token before publishing its metadata. A refused Keychain write leaves the complete previous
    /// server in memory and on disk, so reopening can never combine replacement metadata with the old token.
    @discardableResult
    func save(_ server: ConnectedServer) -> Bool {
        guard secure.set(server.token, for: tokenKey(server.kind)) else {
            DenLog.shared.error(.auth, "the \(server.kind.rawValue) token couldn't be written to the Keychain")
            return false
        }
        servers.removeAll { $0.kind == server.kind }
        servers.append(server)
        unreadable.remove(server.kind)
        persistMetadata()
        return clearHeld(server.kind)
    }

    @discardableResult
    func remove(_ kind: ConnectedServer.Kind) -> Bool {
        guard secure.set(nil, for: tokenKey(kind)) else {
            DenLog.shared.error(.auth, "the \(kind.rawValue) token couldn't be removed from the Keychain")
            return false
        }
        servers.removeAll { $0.kind == kind }
        unreadable.remove(kind)
        persistMetadata()
        return clearHeld(kind)
    }

    /// Keep a server from the log that this TV hasn't taken. False (and logged) when the Keychain refused it.
    @discardableResult
    func hold(_ server: HeldServer, for kind: ConnectedServer.Kind) -> Bool {
        var all = held
        all[kind] = server
        return persistHeld(all)
    }

    @discardableResult
    func clearHeld(_ kind: ConnectedServer.Kind) -> Bool {
        guard held[kind] != nil else { return true }
        var all = held
        all[kind] = nil
        return persistHeld(all)
    }

    @discardableResult
    private func persistHeld(_ all: [ConnectedServer.Kind: HeldServer]) -> Bool {
        do {
            let byName = Dictionary(uniqueKeysWithValues: all.map { ($0.key.rawValue, $0.value) })
            let json = all.isEmpty ? nil : String(decoding: try JSONEncoder().encode(byName), as: UTF8.self)
            guard secure.set(json, for: .heldServers) else {
                DenLog.shared.error(.auth, "the servers held from the library log couldn't be written to the Keychain")
                return false
            }
            held = all
            return true
        } catch {
            DenLog.shared.error(.auth, "the servers held from the library log couldn't be encoded: \(error)")
            return false
        }
    }

    private func loadHeld() {
        switch secure.read(.heldServers) {
        case .value(let json):
            do {
                let byName = try JSONDecoder().decode([String: HeldServer].self, from: Data(json.utf8))
                held = Dictionary(uniqueKeysWithValues: byName.compactMap { name, server in
                    ConnectedServer.Kind(rawValue: name).map { ($0, server) }
                })
            } catch {
                DenLog.shared.error(.auth, "the servers held from the library log don't decode: \(error)")
            }
        case .missing: break
        case .failed:
            DenLog.shared.error(.auth, "the servers held from the library log couldn't be read from the Keychain")
        }
    }

    private func tokenKey(_ kind: ConnectedServer.Kind) -> SecretKey {
        kind == .jellyfin ? .jellyfinToken : .plexToken
    }

    private struct Meta: Codable { let kind: ConnectedServer.Kind; let url: URL; let userID: String? }

    private func persistMetadata() {
        let meta = servers.map { Meta(kind: $0.kind, url: $0.url, userID: $0.userID) }
        defaults.set(try? JSONEncoder().encode(meta), forKey: Self.metaKey)
    }

    private func load() {
        guard let meta = defaults.decodeQuarantining([Meta].self, forKey: Self.metaKey) else { return }
        servers = meta.compactMap { entry in
            guard let token = secure.string(for: tokenKey(entry.kind)) else {
                DenLog.shared.error(.auth, "the \(entry.kind.rawValue) server's token isn't in the Keychain")
                unreadable.insert(entry.kind)
                return nil
            }
            return ConnectedServer(kind: entry.kind, url: entry.url, userID: entry.userID, token: token)
        }
    }
}
