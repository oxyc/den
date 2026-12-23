import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// FP-3 — Ed25519 provider identity for the dataset descriptor.
@Suite("Dataset signature (FP-3)")
struct DatasetSignatureTests {
    private static func descriptor(version: String = "v1",
                                   checksums: [String: String] = ["storeSha256": "aaa"],
                                   signature: String? = nil) -> DatasetDescriptor {
        DatasetDescriptor(datasetVersion: version, taxonomyVersion: "t02", checksums: checksums,
                          signature: signature)
    }

    /// Sign a descriptor the way a producer would, returning the descriptor with its signature attached.
    private static func signed(_ descriptor: DatasetDescriptor,
                               with key: Curve25519.Signing.PrivateKey) throws -> DatasetDescriptor {
        let raw = try key.signature(for: DatasetSignature.signingPayload(for: descriptor))
        return DatasetDescriptor(
            datasetVersion: descriptor.datasetVersion, taxonomyVersion: descriptor.taxonomyVersion,
            checksums: descriptor.checksums, signature: DatasetSignature.prefix + raw.base64EncodedString())
    }

    /// The same descriptor with its checksums replaced and its signature kept.
    private static func with(_ checksums: [String: String], from original: DatasetDescriptor) -> DatasetDescriptor {
        DatasetDescriptor(datasetVersion: original.datasetVersion, taxonomyVersion: original.taxonomyVersion,
                          checksums: checksums, signature: original.signature)
    }

    // MARK: - Trust model

    @Test("no pinned key ⇒ nothing is checked, and that is allowed")
    func test_unpinnedProviderPassesUntouched() {
        // Self-hosted addons are a first-class case, so Den must not refuse unsigned providers by default.
        let verdict = DatasetSignature.verify(Self.descriptor(), publicKey: nil)
        #expect(verdict == .unsigned)
        #expect(verdict.isAcceptable)
    }

    @Test("a correctly signed descriptor verifies")
    func test_validSignature() throws {
        let key = Curve25519.Signing.PrivateKey()
        let descriptor = try Self.signed(Self.descriptor(), with: key)
        #expect(DatasetSignature.verify(descriptor, publicKey: key.publicKey.rawRepresentation) == .valid)
    }

    @Test("pinning a key makes an unsigned descriptor a hard reject")
    func test_pinnedKeyRejectsUnsigned() {
        // Opting in that a provider is trusted must not degrade to trusting anyone — otherwise an attacker
        // just omits the signature.
        let key = Curve25519.Signing.PrivateKey()
        let verdict = DatasetSignature.verify(Self.descriptor(), publicKey: key.publicKey.rawRepresentation)
        #expect(verdict == .missingOrMalformed)
        #expect(!verdict.isAcceptable)
    }

    @Test("a signature from a different key is rejected")
    func test_wrongKeyRejected() throws {
        let signer = Curve25519.Signing.PrivateKey()
        let other = Curve25519.Signing.PrivateKey()
        let descriptor = try Self.signed(Self.descriptor(), with: signer)
        #expect(DatasetSignature.verify(descriptor, publicKey: other.publicKey.rawRepresentation) == .invalid)
    }

    @Test("an unparseable pinned key fails closed rather than falling back to unsigned")
    func test_malformedPinnedKeyFailsClosed() {
        // Treating a broken key as "no key" would silently remove the protection the user configured.
        let verdict = DatasetSignature.verify(Self.descriptor(), publicKey: Data([1, 2, 3]))
        #expect(verdict == .missingOrMalformed)
        #expect(!verdict.isAcceptable)
    }

    // MARK: - What the signature actually covers

    @Test("swapping the store checksum invalidates the signature")
    func test_tamperedStoreChecksumRejected() throws {
        // The store is the whole dataset, and v1 did not sign its checksum: re-pointing it at other bytes
        // must break the signature.
        let key = Curve25519.Signing.PrivateKey()
        let original = try Self.signed(Self.descriptor(checksums: ["storeSha256": "aaa"]), with: key)
        let tampered = Self.with(["storeSha256": "EVIL"], from: original)
        #expect(DatasetSignature.verify(tampered, publicKey: key.publicKey.rawRepresentation) == .invalid)
    }

    @Test("a checksum no code names is covered, and adding one invalidates the signature")
    func test_everyChecksumIsCovered() throws {
        let key = Curve25519.Signing.PrivateKey()
        let original = try Self.signed(
            Self.descriptor(checksums: ["storeSha256": "aaa", "fooSha256": "f1"]), with: key)
        #expect(DatasetSignature.verify(original, publicKey: key.publicKey.rawRepresentation) == .valid)
        let changed = Self.with(["storeSha256": "aaa", "fooSha256": "EVIL"], from: original)
        #expect(DatasetSignature.verify(changed, publicKey: key.publicKey.rawRepresentation) == .invalid)
        let added = Self.with(["storeSha256": "aaa", "fooSha256": "f1", "barSha256": "b1"], from: original)
        #expect(DatasetSignature.verify(added, publicKey: key.publicKey.rawRepresentation) == .invalid)
    }

    @Test("the payload is den.dataset.v2: versions, then every checksum sorted by key")
    func test_payloadShape() {
        let descriptor = Self.descriptor(checksums: ["storeSha256": "s", "aSha256": "a", "ZSha256": "z",
                                                     "labelsSha256": "l"])
        let payload = String(decoding: DatasetSignature.signingPayload(for: descriptor), as: UTF8.self)
        // Exactly the bytes den-dataset's signer and the box's atlas-dataset-sync.sh produce: byte-order
        // sort (upper case before lower), no trailing newline.
        #expect(payload == """
            den.dataset.v2
            datasetVersion=v1
            taxonomyVersion=t02
            ZSha256=z
            aSha256=a
            labelsSha256=l
            storeSha256=s
            """)
    }

    @Test("the decoder collects every top-level Sha256 string field, and nothing else")
    func test_decodedChecksums() throws {
        let json = """
        {"datasetVersion":"v1","taxonomyVersion":"t02","storeSha256":"s","fooSha256":"f",
         "storeBytes":3,"countSha256":7,"storeInputs":[{"sha256":"nested"}],"signature":"ed25519:AAAA"}
        """
        let decoded = try JSONDecoder().decode(DatasetDescriptor.self, from: Data(json.utf8))
        #expect(decoded.checksums == ["storeSha256": "s", "fooSha256": "f"])
    }

    @Test("the payload is stable across builds of the same descriptor")
    func test_payloadIsDeterministic() {
        // Producer and verifier must agree byte-for-byte; re-encoded JSON would not guarantee this.
        #expect(DatasetSignature.signingPayload(for: Self.descriptor())
            == DatasetSignature.signingPayload(for: Self.descriptor()))
        #expect(DatasetSignature.signingPayload(for: Self.descriptor(version: "v1"))
            != DatasetSignature.signingPayload(for: Self.descriptor(version: "v2")))
    }

    // MARK: - Key parsing

    @Test("a pasted key parses with or without the prefix and surrounding whitespace")
    func test_publicKeyParsing() {
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let base64 = key.base64EncodedString()
        #expect(DatasetSignature.publicKey(fromBase64: base64) == key)
        #expect(DatasetSignature.publicKey(fromBase64: "  \(DatasetSignature.prefix)\(base64)\n") == key)
    }

    @Test("a key of the wrong length is refused rather than pinned")
    func test_publicKeyRejectsWrongLength() {
        // Pinning something that can never verify would lock the user out of their own provider.
        #expect(DatasetSignature.publicKey(fromBase64: Data([1, 2, 3]).base64EncodedString()) == nil)
        #expect(DatasetSignature.publicKey(fromBase64: "not base64 at all!") == nil)
    }
}
