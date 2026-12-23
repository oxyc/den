import DenKit
import Foundation

/// Mobile's app-level Cloudflare Access capability. A complete pair from the currently installed bundle is one
/// authority and rotates as one unit with that app release. The two legacy Keychain items are fallback only for an
/// unexpanded/development bundle, and are accepted only when both reads succeed with non-empty values.
///
/// Mobile has no Access editor or household-keys receiver, so persisting the bundle adds no user authority; it only
/// creates a two-item transaction that can tear. Resolve once during composition and retain one proven pair instead.
struct MobileAccessCredentials: Equatable, Sendable {
    enum Source: Equatable, Sendable { case bundle, legacyKeychain }
    enum Unavailable: Equatable, Sendable { case absentOrIncomplete, keychainReadFailed }
    enum Resolution: Equatable, Sendable {
        case available(MobileAccessCredentials, source: Source)
        case unavailable(Unavailable)
    }

    let id: String
    let secret: String

    static func resolve(secure: any SecureStore, bundledID: String, bundledSecret: String) -> Resolution {
        if let bundled = pair(id: bundledID, secret: bundledSecret) {
            return .available(bundled, source: .bundle)
        }

        // Always take one complete snapshot. A failed member cannot fall through to its bundled counterpart, and
        // reading both keeps the decision independent of which member happened to be present.
        let id = secure.read(.cfAccessClientID)
        let secret = secure.read(.cfAccessClientSecret)
        guard case .value(let storedID) = id, case .value(let storedSecret) = secret else {
            if id == .failed || secret == .failed { return .unavailable(.keychainReadFailed) }
            return .unavailable(.absentOrIncomplete)
        }
        guard let stored = pair(id: storedID, secret: storedSecret) else {
            return .unavailable(.absentOrIncomplete)
        }
        return .available(stored, source: .legacyKeychain)
    }

    private static func pair(id: String, secret: String) -> MobileAccessCredentials? {
        guard !id.isEmpty, !secret.isEmpty else { return nil }
        return MobileAccessCredentials(id: id, secret: secret)
    }
}
