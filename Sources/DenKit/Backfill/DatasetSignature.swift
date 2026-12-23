import CryptoKit
import Foundation

/// FP-3 — optional Ed25519 provider identity for the `dataset` descriptor.
///
/// The blobs are already sha256-pinned *by the descriptor*, which stops a corrupted or truncated download —
/// but not a substituted one, because whoever serves the descriptor also states the checksums. Signing the
/// descriptor closes that: a provider that cannot produce the signature cannot change what you download.
/// Under sideloading that matters more than it used to, since no store review sits between Den and a
/// compromised dataset host.
///
/// **Trust model — opt in, then fail closed.** With no pinned key for a provider, nothing is verified and
/// behaviour is exactly as before (`.unsigned`); Den does not refuse unsigned providers, because self-hosted
/// addons are a first-class case. Once a key *is* pinned, a missing, malformed or wrong signature is a hard
/// reject — opting in that a provider is trusted must not silently degrade to trusting anyone.
///
/// **Platform crypto only** (CryptoKit `Curve25519.Signing`): no third-party crypto, no private API, and no
/// entitlement — so this cannot become an obstacle to an App Store submission later.
public enum DatasetSignature {
    /// `ed25519:` + base64 of the 64-byte raw signature.
    public static let prefix = "ed25519:"

    public enum Verdict: Sendable, Equatable {
        /// No key pinned for this provider — nothing was checked (the default, unchanged behaviour).
        case unsigned
        case valid
        /// A signature was required and present, but does not verify against the pinned key.
        case invalid
        /// A key is pinned but the descriptor carries no signature, or one that isn't parseable.
        case missingOrMalformed

        /// May the app use this descriptor? Only `.invalid`/`.missingOrMalformed` block it — an unpinned
        /// provider is allowed through untouched.
        public var isAcceptable: Bool { self == .unsigned || self == .valid }
    }

    /// The exact bytes a provider signs: `den.dataset.v2`.
    ///
    /// Deliberately a field-tagged, newline-joined string rather than re-encoded JSON: JSON key order isn't
    /// stable across encoders, so a canonical form built from the decoded values is the only way producer and
    /// verifier reliably agree. The leading domain tag stops a signature made for some other Den message being
    /// replayed as a dataset descriptor, and the `field=` tags stop two adjacent values being slid past each
    /// other (`a=1,b=23` vs `a=12,b=3`).
    ///
    /// After the two versions comes one `key=value` line for EVERY `…Sha256` field, sorted by key in byte
    /// order. The checksums are signed rather than the bytes, so signing stays cheap and the sha256 pinning
    /// carries the rest — sign the checksum, and the store it names is transitively covered. All of them
    /// rather than a fixed list: v1 named six blob fields, and when the store became the whole dataset
    /// `storeSha256` was not one of them.
    ///
    /// The same bytes are built by den-dataset's signer, `scripts/sign-dataset.swift` and the box's
    /// `deploy/atlas-dataset-sync.sh`, which checks the release before atlas loads it.
    public static func signingPayload(for descriptor: DatasetDescriptor) -> Data {
        let keys = descriptor.checksums.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        let lines = ["den.dataset.v2",
                     "datasetVersion=\(descriptor.datasetVersion)",
                     "taxonomyVersion=\(descriptor.taxonomyVersion)"]
            + keys.map { "\($0)=\(descriptor.checksums[$0] ?? "")" }
        return Data(lines.joined(separator: "\n").utf8)
    }

    /// Verify `descriptor` against a pinned raw 32-byte Ed25519 public key. `publicKey: nil` ⇒ `.unsigned`.
    public static func verify(_ descriptor: DatasetDescriptor, publicKey: Data?) -> Verdict {
        guard let publicKey else { return .unsigned }
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else {
            // A pinned key we can't parse is a configuration error, and treating it as "no key" would
            // silently drop the protection the user asked for.
            return .missingOrMalformed
        }
        guard let raw = descriptor.signature, raw.hasPrefix(prefix),
              let signature = Data(base64Encoded: String(raw.dropFirst(prefix.count))) else {
            return .missingOrMalformed
        }
        return key.isValidSignature(signature, for: signingPayload(for: descriptor)) ? .valid : .invalid
    }

    /// Parse a pinned key as the user would paste it: base64 of the 32 raw bytes, optionally `ed25519:`-
    /// prefixed, whitespace tolerated. nil ⇒ not a usable key, so the caller keeps the previous policy
    /// rather than pinning something that can never verify.
    public static func publicKey(fromBase64 text: String) -> Data? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(prefix) { trimmed = String(trimmed.dropFirst(prefix.count)) }
        guard let data = Data(base64Encoded: trimmed), data.count == 32 else { return nil }
        return data
    }
}
