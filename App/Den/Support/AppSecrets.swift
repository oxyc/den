import DenKit
import Foundation

/// Resolves runtime keys: **Keychain first** (iCloud-synced, the production home per
/// CC-07 / SPEC), falling back to the xcconfig → Info.plist value for local dev.
/// In v1 these are the user's own keys (BYO). Empty → the UI shows an "add your key"
/// state rather than crashing.
enum AppSecrets {
    /// The Keychain behind one in-memory cache: the TMDB key and the library key are asked for on every request, and
    /// a write through the store (a key reset, a new API key) is seen by the next read.
    static let secureStore: any SecureStore = CachingSecureStore(wrapping: KeychainSecureStore())

    static var tmdbAPIKey: String { resolve(.tmdbAPIKey, infoPlist: "DenTMDBAPIKey") }
    static var omdbAPIKey: String { resolve(.omdbAPIKey, infoPlist: "DenOMDbAPIKey") }
    /// doesthedogdie.com content-warnings key (BYO). Empty → the feature stays off.
    static var doesTheDogDieKey: String { resolve(.doesTheDogDieKey, infoPlist: "DenDDDAPIKey") }
    /// Den's SIMKL app client id (public app identifier; SIMKL's PIN flow + API use `client_id` only — no
    /// secret). Info.plist ← Secrets.xcconfig. Empty → SIMKL connect stays unavailable.
    static var simklClientID: String { (Bundle.main.object(forInfoDictionaryKey: "DenSimklClientID") as? String) ?? "" }
    static var hasTMDBKey: Bool { !tmdbAPIKey.isEmpty }
    /// The Cloudflare Access service token for reaching addons away from home. A complete
    /// user/household pair is tvOS authority and wins over the build. The build is a complete-pair fallback only:
    /// it is never persisted as two writes and never combined with one stored member.
    static func accessCredentials(
        secure: any SecureStore = secureStore,
        bundledID: String = (Bundle.main.object(forInfoDictionaryKey: "DenCFAccessClientID") as? String) ?? "",
        bundledSecret: String = (Bundle.main.object(forInfoDictionaryKey: "DenCFAccessClientSecret") as? String) ?? ""
    ) -> (id: String, secret: String)? {
        if let stored = AccessCredentialMutation.completePair(in: secure) { return stored }
        guard !bundledID.isEmpty, !bundledSecret.isEmpty else { return nil }
        return (bundledID, bundledSecret)
    }

    private static func resolve(_ key: SecretKey, infoPlist: String) -> String {
        if let stored = secureStore.string(for: key), !stored.isEmpty { return stored }
        return (Bundle.main.object(forInfoDictionaryKey: infoPlist) as? String) ?? ""
    }
}
