import Foundation

/// FP-3 — the Ed25519 public keys the user has pinned, one per dataset provider.
///
/// Deliberately **not** a keychain item: a public key is not a secret, and putting it in the keychain would
/// add an entitlement-shaped dependency for no security gain. What matters is integrity — a key an attacker
/// could silently *replace* would defeat the pin — and on a sideloaded tvOS app, app-container defaults are
/// as tamper-resistant as the app binary itself.
///
/// Keyed by the provider's manifest URL, so trusting one addon says nothing about any other.
public struct TrustedKeyStore: @unchecked Sendable {
    // `UserDefaults` isn't `Sendable` but is documented thread-safe; this holds no other state.
    // (Same convention as `DefaultsTrackerListSnapshotStore`.)
    private let defaults: UserDefaults
    private static let key = "den.datasetTrustedKeys"
    /// The defaults key the pins live under, for a reader that watches it change.
    public static var pinsKey: String { key }
    private static let reportedKey = "den.datasetTrustedKeys.reported"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private var stored: [String: String] {
        get { defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:] }
        nonmutating set { defaults.set(newValue, forKey: Self.key) }
    }

    /// The raw 32-byte key pinned for `manifestURL`, or nil when the provider isn't pinned (⇒ unverified,
    /// which is the default and is allowed).
    public func key(for manifestURL: URL) -> Data? {
        stored[manifestURL.absoluteString].flatMap { DatasetSignature.publicKey(fromBase64: $0) }
    }

    /// Every pinned key, base64 of the raw 32 bytes, by manifest URL — what the library log's `trust` group carries.
    /// A stored value that isn't a usable key (from an older build) is left out, as `key(for:)` leaves it out.
    public var pins: [String: String] {
        stored.filter { DatasetSignature.publicKey(fromBase64: $0.value) != nil }
    }

    /// The manifest URLs a pin has been reported to the library log for, so one unpinned since goes out as removed.
    /// Kept in the same defaults as the pins.
    public var reported: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.reportedKey) ?? []) }
        nonmutating set { defaults.set(newValue.sorted(), forKey: Self.reportedKey) }
    }

    /// Whether a provider has a key pinned — drives the UI's "Verified"/"Not verified" line without
    /// exposing the bytes.
    public func isPinned(_ manifestURL: URL) -> Bool { key(for: manifestURL) != nil }

    /// Pin a key as pasted by the user. Returns false (and changes nothing) when the text isn't a usable
    /// Ed25519 public key — storing an unusable key would fail every future sync with no way to tell why.
    @discardableResult
    public func pin(_ text: String, for manifestURL: URL) -> Bool {
        guard let parsed = DatasetSignature.publicKey(fromBase64: text) else { return false }
        var all = stored
        all[manifestURL.absoluteString] = parsed.base64EncodedString()
        stored = all
        return true
    }

    /// Stop verifying this provider. Not "trust nothing" — it returns the provider to the unpinned default,
    /// which is how an unsigned self-hosted addon is meant to work.
    public func unpin(_ manifestURL: URL) {
        var all = stored
        all.removeValue(forKey: manifestURL.absoluteString)
        stored = all
    }

    /// A `@Sendable` lookup the descriptor check can carry off the main actor. Reads on each call rather
    /// than snapshotting, so a key pinned in Settings is in force the next time a provider is resolved.
    public func lookup() -> @Sendable (URL) -> Data? {
        let store = self
        return { url in store.key(for: url) }
    }
}
