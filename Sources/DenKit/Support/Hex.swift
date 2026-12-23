import Foundation

public extension Sequence where Element == UInt8 {
    /// Lowercase hex of the bytes — the `map { String(format: "%02x", $0) }.joined()` idiom (SHA-256
    /// digests, trigram keys) written once. Works for any byte sequence (`SHA256.Digest`, `String.utf8`, …).
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
