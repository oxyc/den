import DenKit
import Foundation

/// The media servers in the library log (den-spec library-v2 §3): `servers.jellyfin` and `servers.plex` as the server
/// URL, `servers.jellyfin.user` as the Jellyfin user id, and each token in `keys` under the kind's name.
extension SettingsLogBridge {
    static let jellyfinUser = "jellyfin.user"

    struct AppliedServers {
        var changed = Set<String>()
        var durable = true
    }

    private enum ServerAdoption { case saved, held, persistenceFailed }

    private struct NoServerCheck: Error {}

    /// What the log says about one kind: its URL, user and token.
    private struct Described {
        let url: String
        let user: String?
        let token: String
    }

    /// Each kind as its URL (and user) with its token for `keys`, nil for no server. A kind holding a server from the
    /// log reports that server, so another device's removal or fix still reaches this TV; a kind whose token couldn't
    /// be read is left out, so it can't look removed.
    func serverSettings(_ store: ServerStore) async -> (servers: [String: ConfigValue?], tokens: [String: ConfigValue?]) {
        await MainActor.run {
            var group: [String: ConfigValue?] = [:]
            var tokens: [String: ConfigValue?] = [:]
            for kind in ConnectedServer.Kind.allCases {
                let described: Described?
                if let held = store.held[kind] {
                    described = Described(url: held.url, user: held.userID, token: held.token)
                } else if store.unreadable.contains(kind) {
                    continue
                } else {
                    described = store.servers.first { $0.kind == kind }
                        .map { Described(url: $0.url.absoluteString, user: $0.userID, token: $0.token) }
                }
                group.updateValue(described.map { .string($0.url) }, forKey: kind.rawValue)
                tokens.updateValue(described.map { .string($0.token) }, forKey: kind.rawValue)
                if kind == .jellyfin { group.updateValue(described?.user.map(ConfigValue.string), forKey: Self.jellyfinUser) }
            }
            return (group, tokens)
        }
    }

    // swiftlint:disable cyclomatic_complexity
    /// Take servers another device connected, changed or removed. A removal applies at once. Otherwise the server is
    /// what changed over what this TV reports for the kind (the held server, else its own), and it is saved once
    /// `checkServer` proves it works here (`adopt`). A value this TV won't try is ignored and logged: a URL that
    /// isn't https (or http to a LAN host), a URL moved to another scheme, host or port without a token in the same
    /// pull, or a missing token or Jellyfin user. A refused token or held-state Keychain write makes the complete
    /// settings apply non-durable, keeping the log cursor before this edit for retry.
    func applyServers(_ values: [String: ConfigValue?], tokens: [String: ConfigValue?],
                      to store: ServerStore) async -> AppliedServers {
        var result = AppliedServers()
        for kind in ConnectedServer.Kind.allCases {
            let name = kind.rawValue
            guard values.keys.contains(name) || tokens.keys.contains(name)
                || (kind == .jellyfin && values.keys.contains(Self.jellyfinUser)) else { continue }
            let (current, held) = await MainActor.run { (store.servers.first { $0.kind == kind }, store.held[kind]) }
            let base: Described? = held.map { Described(url: $0.url, user: $0.userID, token: $0.token) }
                ?? current.map { Described(url: $0.url.absoluteString, user: $0.userID, token: $0.token) }
            let urlValue: ConfigValue? = values.keys.contains(name) ? values[name].flatMap { $0 } : base.map { .string($0.url) }
            guard let urlValue else {
                if current != nil || held != nil {
                    if await MainActor.run(body: { store.remove(kind) }) {
                        result.changed.insert(name)
                    } else {
                        result.durable = false
                    }
                }
                continue
            }
            guard let server = describedServer(kind, urlValue, values: values, tokens: tokens, base: base) else { continue }
            if server == current {
                if !(await MainActor.run { store.clearHeld(kind) }) { result.durable = false }
                continue
            }
            // The same server failing again keeps counting toward its backoff; a changed one starts over.
            let failures = held.flatMap { $0.url == server.url.absoluteString && $0.token == server.token ? $0.failures : nil }
            switch await adopt(server, into: store, failures: failures ?? 0) {
            case .saved: result.changed.insert(name)
            case .held: break
            case .persistenceFailed: result.durable = false
            }
        }
        return result
    }
    // swiftlint:enable cyclomatic_complexity

    /// The server the log describes for `kind`, or nil (logged) when it isn't one this TV will try.
    private func describedServer(_ kind: ConnectedServer.Kind, _ urlValue: ConfigValue, values: [String: ConfigValue?],
                                 tokens: [String: ConfigValue?], base: Described?) -> ConnectedServer? {
        let name = kind.rawValue
        guard case .string(let urlString) = urlValue, let url = URL(string: urlString),
              url.scheme == "https" || url.scheme == "http", AddonClient.acceptsAddonURL(url) else {
            DenLog.shared.error(.library, "library log: the \(name) server from another device isn't https, or http to a LAN host — ignored")
            return nil
        }
        let token: String
        if tokens.keys.contains(name) {
            guard case .string(let sent)? = tokens[name].flatMap({ $0 }), !sent.isEmpty else {
                DenLog.shared.error(.library, "library log: the \(name) server from another device has no usable token — ignored")
                return nil
            }
            token = sent
        } else {
            guard let base, let baseURL = URL(string: base.url), Self.sameOrigin(baseURL, url) else {
                DenLog.shared.error(.library, "library log: the \(name) server from another device moved to another host "
                                    + "without its token — ignored")
                return nil
            }
            token = base.token
        }
        var userID: String?
        if kind == .jellyfin {
            let userValue: ConfigValue? = values.keys.contains(Self.jellyfinUser)
                ? values[Self.jellyfinUser].flatMap { $0 } : base?.user.map(ConfigValue.string)
            guard case .string(let id)? = userValue, !id.isEmpty else {
                DenLog.shared.error(.library, "library log: the jellyfin server from another device has no user id — ignored")
                return nil
            }
            userID = id
        }
        return ConnectedServer(kind: kind, url: url, userID: userID, token: token)
    }

    /// Check a server from the log and save it. A refusal (401/403) holds it as refused until another device or this
    /// one changes it. Any other failure holds it to be tried again (`retryHeldServers`) after a wait that doubles
    /// with each failure in a row; `failures` is how many came before this check.
    private func adopt(_ server: ConnectedServer, into store: ServerStore, failures: Int) async -> ServerAdoption {
        let host = server.url.host ?? "no host"
        do {
            guard let checkServer else { throw NoServerCheck() }
            try await checkServer(server)
            return await MainActor.run { store.save(server) } ? .saved : .persistenceFailed
        } catch {
            let rejected = Self.isRejection(error)
            var held = ServerStore.HeldServer(url: server.url.absoluteString, userID: server.userID, token: server.token,
                                              rejected: rejected)
            if rejected {
                DenLog.shared.error(.library, "library log: the \(server.kind.rawValue) server another device connected "
                                    + "(\(host)) refused its sign-in here — not taken: \(error)")
            } else {
                let delay = Self.retryDelay(afterFailures: failures + 1)
                held.failures = failures + 1
                held.nextAttempt = clock().addingTimeInterval(delay)
                DenLog.shared.warning(.library, "library log: couldn't check the \(server.kind.rawValue) server another "
                                      + "device connected (\(host)) — trying again in \(Int(delay / 60)) min: \(error)")
            }
            return await MainActor.run { store.hold(held, for: server.kind) } ? .held : .persistenceFailed
        }
    }

    /// Check again each held server whose last check couldn't reach it and whose wait has passed. Run once per sync,
    /// before the log is read (`LibraryLogSync.beforeSync`), never from `settings()`, which a sync reads several times.
    func retryHeldServers() async {
        guard let servers else { return }
        let now = clock()
        let due = await MainActor.run {
            servers.held.filter { !$0.value.rejected && ($0.value.nextAttempt ?? .distantPast) <= now }
        }
        for (kind, held) in due {
            guard let url = URL(string: held.url) else { continue }
            let server = ConnectedServer(kind: kind, url: url, userID: held.userID, token: held.token)
            if case .saved = await adopt(server, into: servers, failures: held.failures ?? 0) {
                DenLog.shared.info(.library, "library log: took the \(kind.rawValue) server held from another device")
            }
        }
    }

    /// The wait before checking a held server again: a minute after the first failure, doubling, at most six hours.
    static func retryDelay(afterFailures failures: Int) -> TimeInterval {
        min(60 * pow(2, Double(max(failures, 1) - 1)), 6 * 60 * 60)
    }

    /// Whether a failed check is the server turning the token down, not a failure to ask.
    static func isRejection(_ error: any Error) -> Bool {
        if let jellyfin = error as? JellyfinError { return jellyfin == .unauthorized || jellyfin == .http(403) }
        if let plex = error as? PlexError { return plex == .unauthorized || plex == .http(403) }
        return (error as? URLError)?.code == .userAuthenticationRequired
    }

    /// Same scheme, host and port.
    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased() && lhs.host?.lowercased() == rhs.host?.lowercased()
            && lhs.port == rhs.port
    }
}
