import CryptoKit
import Foundation

/// Den's storage and wire representation for the household Owner PIN.
///
/// This type owns only format validation, hashing, and verification. Storage policy, mutation ordering, and
/// authorization remain with each client's parental-controls coordinator.
public enum ParentalPINCredential {
    /// A newly-entered PIN is exactly four ASCII digits.
    public static func isValidPIN(_ pin: String) -> Bool {
        pin.count == 4 && pin.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// The PIN as stored and synced: `sha256:<base64 16-byte salt>:<base64 SHA-256(salt ‖ UTF-8 PIN)>`.
    public static func hashPIN(_ pin: String, salt: Data? = nil) -> String {
        let salt = salt ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        precondition(salt.count == 16, "a parental PIN salt must contain exactly 16 bytes")
        let digest = Data(SHA256.hash(data: salt + Data(pin.utf8)))
        return "sha256:\(salt.base64EncodedString()):\(digest.base64EncodedString())"
    }

    /// Whether a stored or synced value is one Den may accept: the salted hash, or a legacy plain four-digit PIN.
    public static func isStoredPIN(_ value: String) -> Bool {
        parseHash(value) != nil || isValidPIN(value)
    }

    /// Recomputes a salted hash, or compares an older locally-stored plain PIN directly.
    ///
    /// Callers accepting a value from the wire must first require ``isStoredPIN(_:)``. The plain comparison remains
    /// intentionally broader for compatibility with old local builds that allowed non-four-digit PINs.
    public static func matches(_ pin: String, stored: String) -> Bool {
        guard let parsed = parseHash(stored) else { return stored == pin }
        return Data(SHA256.hash(data: parsed.salt + Data(pin.utf8))) == parsed.digest
    }

    /// Fail-closed verification for a value received from an authenticated settings document.
    /// Unlike ``matches(_:stored:)``, malformed input is never interpreted as legacy local plaintext.
    public static func matchesStoredPIN(_ pin: String, stored: String) -> Bool {
        isStoredPIN(stored) && matches(pin, stored: stored)
    }

    /// Whether a value is the canonical salted hash rather than a legacy plain PIN.
    public static func isHash(_ value: String) -> Bool { parseHash(value) != nil }

    private static func parseHash(_ value: String) -> (salt: Data, digest: Data)? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "sha256",
              let salt = Data(base64Encoded: String(parts[1])), salt.count == 16,
              let digest = Data(base64Encoded: String(parts[2])), digest.count == 32 else { return nil }
        return (salt, digest)
    }
}
