import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// FP-3 — the per-provider pinned-key store.
@Suite("Trusted key store (FP-3)")
struct TrustedKeyStoreTests {
    private func store() -> TrustedKeyStore {
        let suite = "den.trustkey.\(UUID().uuidString)"
        return TrustedKeyStore(defaults: UserDefaults(suiteName: suite) ?? .standard)
    }

    private static let providerA = URL(string: "https://a.example/manifest.json")!
    private static let providerB = URL(string: "https://b.example/manifest.json")!

    @Test("unpinned is the default, and is not an error")
    func test_defaultIsUnpinned() {
        let store = store()
        #expect(store.key(for: Self.providerA) == nil)
        #expect(!store.isPinned(Self.providerA))
    }

    @Test("a pinned key round-trips")
    func test_pinRoundTrip() {
        let store = store()
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        #expect(store.pin(key.base64EncodedString(), for: Self.providerA))
        #expect(store.key(for: Self.providerA) == key)
        #expect(store.isPinned(Self.providerA))
    }

    @Test("every pin is listed by manifest URL as plain base64, however it was pasted")
    func test_pinsListed() {
        let store = store()
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        store.pin("ed25519:\(key.base64EncodedString())", for: Self.providerA)
        #expect(store.pins == [Self.providerA.absoluteString: key.base64EncodedString()])
        store.unpin(Self.providerA)
        #expect(store.pins.isEmpty)
    }

    @Test("a stored value that isn't a usable key is left out of the pins")
    func test_pinsSkipUnusableValues() {
        let defaults = UserDefaults(suiteName: "den.trustkey.\(UUID().uuidString)")!
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        defaults.set([Self.providerA.absoluteString: key, Self.providerB.absoluteString: "not-a-key"],
                     forKey: "den.datasetTrustedKeys")
        let store = TrustedKeyStore(defaults: defaults)
        #expect(store.pins == [Self.providerA.absoluteString: key])
        #expect(!store.isPinned(Self.providerB))
    }

    @Test("the reported URLs live in the pins' own defaults")
    func test_reportedSharesDefaults() {
        let defaults = UserDefaults(suiteName: "den.trustkey.\(UUID().uuidString)")!
        let store = TrustedKeyStore(defaults: defaults)
        #expect(store.reported.isEmpty)
        store.reported = [Self.providerB.absoluteString, Self.providerA.absoluteString]
        #expect(TrustedKeyStore(defaults: defaults).reported == [Self.providerA.absoluteString, Self.providerB.absoluteString])
        #expect(TrustedKeyStore(defaults: UserDefaults(suiteName: "den.trustkey.\(UUID().uuidString)")!).reported.isEmpty)
    }

    @Test("trusting one provider says nothing about another")
    func test_keysArePerProvider() {
        // A shared pin would mean installing a second addon silently inherits the first's trust.
        let store = store()
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        store.pin(key.base64EncodedString(), for: Self.providerA)
        #expect(store.isPinned(Self.providerA))
        #expect(!store.isPinned(Self.providerB))
    }

    @Test("an unusable key is refused rather than stored")
    func test_badKeyIsRefused() {
        // Storing it would fail every future sync with nothing on screen explaining why.
        let store = store()
        #expect(!store.pin("not-a-key", for: Self.providerA))
        #expect(!store.pin(Data([1, 2, 3]).base64EncodedString(), for: Self.providerA))
        #expect(!store.isPinned(Self.providerA))
    }

    @Test("the ed25519: prefix and stray whitespace are accepted as pasted")
    func test_pinAcceptsPastedForm() {
        let store = store()
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        #expect(store.pin("  ed25519:\(key.base64EncodedString())\n", for: Self.providerA))
        #expect(store.key(for: Self.providerA) == key)
    }

    @Test("unpinning returns the provider to unverified, not to blocked")
    func test_unpinRestoresDefault() {
        // "Stop verifying" must mean "sync as before", not "refuse this provider".
        let store = store()
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        store.pin(key.base64EncodedString(), for: Self.providerA)
        store.unpin(Self.providerA)
        #expect(store.key(for: Self.providerA) == nil)
        #expect(DatasetSignature.verify(
            DatasetDescriptor(datasetVersion: "v", taxonomyVersion: "t", checksums: ["storeSha256": "a"]),
            publicKey: store.key(for: Self.providerA)) == .unsigned)
    }

    @Test("the lookup closure sees a key pinned after it was created")
    func test_lookupIsNotSnapshotted() {
        // Settings pins a key mid-session; the next refresh must honour it without a relaunch.
        let store = store()
        let lookup = store.lookup()
        #expect(lookup(Self.providerA) == nil)
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        store.pin(key.base64EncodedString(), for: Self.providerA)
        #expect(lookup(Self.providerA) == key)
    }
}
