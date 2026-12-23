import DenKit
import Foundation
import Observation

/// Whether a configured connection actually **works**, as distinct from merely having a credential
/// stored. A token in the Keychain proves only that a token is in the Keychain: a service can revoke it,
/// and an API key can stop being accepted while staying perfectly well-formed. Settings reported
/// "Connected" off credential presence alone, so an account answering 403 to every single call —
/// reads, writes, the lot — still read as connected, and the one screen that could have said so agreed
/// that everything was fine.
enum ConnectionHealth: Equatable {
    /// No credential stored.
    case absent
    /// Credential stored, not yet proven this launch.
    case checking
    /// A real call succeeded.
    case ok
    /// The service refused the credential (or couldn't be reached). Carries the reason for the screen.
    case failing(String)

    /// The reason, when there is one — shown on the connection's own screen, not in the summary row.
    var reason: String? {
        switch self {
        case .failing(let why): return why
        case .absent, .checking, .ok: return nil
        }
    }
}

/// Verifies the BYO-key connections (TMDB / OMDb / doesthedogdie) by making one real, cheap request each.
///
/// Each key screen already validates on save; this re-checks at launch, because "it worked when I typed it
/// in" and "it works now" are different claims, and only the second one is worth putting on a status row.
/// The probes are fixed, always-present titles so a failure means the key, not the catalogue.
@MainActor
@Observable
final class KeyHealthModel {
    private(set) var tmdb: ConnectionHealth = .checking
    private(set) var omdb: ConnectionHealth = .checking
    private(set) var contentWarnings: ConnectionHealth = .checking

    /// App-wide, because the launch task verifies and Settings reads — and threading one status object
    /// through `AppModel` would push that file past its length gate for no gain. The HTTP client is passed
    /// per call rather than stored, which also keeps this injectable in a test.
    static let shared = KeyHealthModel()

    func verifyAll(http: any HTTPClient) async {
        async let tmdbResult = Self.verifyTMDB(http: http, key: AppSecrets.tmdbAPIKey)
        async let omdbResult = Self.verifyOMDb(http: http, key: AppSecrets.omdbAPIKey)
        async let warningsResult = Self.verifyWarnings(http: http, key: AppSecrets.doesTheDogDieKey)
        (tmdb, omdb, contentWarnings) = await (tmdbResult, omdbResult, warningsResult)
        for (name, health) in [("TMDB", tmdb), ("OMDb", omdb), ("doesthedogdie", contentWarnings)] {
            if let reason = health.reason { DenLog.shared.error(.auth, "\(name) key rejected: \(reason)") }
        }
    }

    private static func verifyTMDB(http: any HTTPClient, key: String) async -> ConnectionHealth {
        guard !key.isEmpty else { return .absent }
        do {
            _ = try await TMDBClient(httpClient: http, apiKey: key).trending(.movie)
            return .ok
        } catch {
            return .failing(DenErrorCopy.message(for: error))
        }
    }

    private static func verifyOMDb(http: any HTTPClient, key: String) async -> ConnectionHealth {
        guard !key.isEmpty else { return .absent }
        do {
            try await RatingsClient(httpClient: http, baseURL: DenEdge.baseURL()).check(key: key)
            return .ok
        } catch RatingsError.http(let code) where code == 401 || code == 403 {
            return .failing("OMDb didn't accept this key.")
        } catch {
            DenLog.shared.error(.auth, "OMDb probe failed: \(error)")
            return .failing(DenErrorCopy.message(for: error))
        }
    }

    private static func verifyWarnings(http: any HTTPClient, key: String) async -> ConnectionHealth {
        guard !key.isEmpty else { return .absent }
        do {
            try await DoesTheDogDieClient(httpClient: http, baseURL: DenEdge.baseURL()).check(key: key)
            return .ok
        } catch DoesTheDogDieError.http(let code) where code == 401 || code == 403 {
            return .failing("doesthedogdie didn't accept this key.")
        } catch DoesTheDogDieError.http(let code) {
            return .failing("doesthedogdie returned HTTP \(code).")
        } catch {
            DenLog.shared.error(.auth, "doesthedogdie probe failed: \(error)")
            return .failing(DenErrorCopy.message(for: error))
        }
    }
}

/// One sentence naming every connection that verified as broken, or nil when they're all fine.
///
/// Shown once at launch, because the alternative is how both of today's dead credentials were found: by
/// noticing something was missing hours later and going looking. A rejected key produces no error at the
/// point of use — content warnings simply never appear, a watchlist simply never syncs — so nothing ever
/// prompts the viewer to check Settings.
enum ConnectionNotice {
    static func message(simkl: ConnectionHealth,
                        tmdb: ConnectionHealth, omdb: ConnectionHealth,
                        contentWarnings: ConnectionHealth) -> String? {
        let broken = [("SIMKL", simkl), ("TMDB", tmdb),
                      ("OMDb", omdb), ("content warnings", contentWarnings)]
            .filter { if case .failing = $0.1 { return true } else { return false } }
            .map(\.0)
        guard !broken.isEmpty else { return nil }
        let names = ListFormatter.localizedString(byJoining: broken)
        // Named, and pointed somewhere: a notice that says only "something is wrong" is a worse version
        // of saying nothing.
        return broken.count == 1
            ? "\(names) isn't working — check Settings › Connections."
            : "\(names) aren't working — check Settings › Connections."
    }
}
