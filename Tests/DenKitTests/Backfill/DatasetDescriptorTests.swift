import Foundation
import Testing
@testable import DenKit

/// The `dataset.json` descriptor, decoded from UNTRUSTED addon input.
///
/// All the download-safety checks this suite used to carry — https-only blob URLs, path-safe version tokens,
/// positive sizes — went with the downloader; nothing is fetched from a descriptor any more. What is left is
/// what the app still acts on, and every case here is a way a bad or old descriptor could silently take a
/// capability away: a feature going quiet because a field was absent rather than false.
@Suite("DatasetDescriptor")
struct DatasetDescriptorTests {
    /// A descriptor with only the required fields — what a provider that publishes nothing optional serves.
    private func decode(_ extraFields: String = "") throws -> DatasetDescriptor {
        let json = """
        {\(extraFields)"datasetVersion":"v1","taxonomyVersion":"t01"}
        """
        return try JSONDecoder().decode(DatasetDescriptor.self, from: Data(json.utf8))
    }

    @Test("a real descriptor decodes, signature and all")
    func test_decode() throws {
        let d = try JSONDecoder().decode(DatasetDescriptor.self, from: try Fixtures.data("dataset/valid.json"))
        #expect(d.datasetVersion == "2026-07-01")
        #expect(d.taxonomyVersion == "t01")
        #expect(d.signature == "ed25519:deadbeef")
    }

    @Test("malformed JSON throws rather than yielding an empty descriptor")
    func test_malformedDecodeThrows() {
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(DatasetDescriptor.self, from: Data("not json".utf8))
        }
    }

    @Test("a missing required field throws")
    func test_missingFieldThrows() {
        // Both versions are in the signed payload, so a descriptor without one cannot be verified.
        for json in [#"{"datasetVersion":"v1"}"#, #"{"taxonomyVersion":"t01"}"#] {
            #expect(throws: (any Error).self) {
                _ = try JSONDecoder().decode(DatasetDescriptor.self, from: Data(json.utf8))
            }
        }
    }

    /// ADDON-03. Absent must decode to false rather than throwing: a descriptor published before the field —
    /// or one already persisted on a device being updated — would otherwise fail to load entirely, which
    /// takes away every capability at once instead of the one that is missing.
    @Test("embed: absent is false, not a decode failure")
    func test_embedCapability() throws {
        #expect(try decode().embed == nil)
        #expect(try decode().providesEmbed == false)
        #expect(try decode("\"embed\":true,").providesEmbed == true)
        #expect(try decode("\"embed\":false,").providesEmbed == false)
        let legacy = try JSONDecoder().decode(DatasetDescriptor.self, from: try Fixtures.data("dataset/valid.json"))
        #expect(legacy.providesEmbed == false)
    }

    /// The one declaration that gates the whole corpus: rows, taxonomy, labels, scores and `/recommend` all
    /// hang off `queries`. Absent means an atlas from before the field, or one running with `INDEX_QUERIES`
    /// off, both of which 404 those routes — so absent has to read as false and not as "try anyway".
    @Test("queries: absent is false, not a decode failure")
    func test_queriesCapability() throws {
        #expect(try decode().queries == nil)
        #expect(try decode().providesQueries == false)
        #expect(try decode("\"queries\":true,").providesQueries == true)
        #expect(try decode("\"queries\":false,").providesQueries == false)
    }

    /// A store-only descriptor: what den-atlas serves once the corpus lives in the store alone and the
    /// label and vector blobs stop being published (#113 §1.2).
    ///
    /// This is the case that must not throw. A decode failure here is not one missing field — it is the
    /// whole descriptor failing, so the addon is skipped and the app silently loses every corpus feature:
    /// the label rows, the taxonomy, a title's labels, semantic and attribute search, More Like This and the
    /// billboard ranking. `AtlasIndex` answers empty by design, so nothing would show a
    /// viewer an error. The app reads `queries`, `embed` and `signature`; nothing else has to be there.
    @Test("a store-only descriptor still decodes")
    func test_storeOnlyDescriptor() throws {
        let json = """
        {"datasetVersion":"5b1c3213b6a1","taxonomyVersion":"t02","queries":true,"embed":true}
        """
        let d = try JSONDecoder().decode(DatasetDescriptor.self, from: Data(json.utf8))
        #expect(d.providesQueries)
        #expect(d.providesEmbed)
        #expect(d.checksums.isEmpty)
    }

    /// Fields the app no longer reads — the old blob entries, the embedding model — must be ignored rather
    /// than fail the decode, which would drop the addon and every corpus feature with it.
    @Test("an older descriptor with blob entries still decodes")
    func test_legacyFieldsIgnored() throws {
        let blob = #"{"url":"https://x/l.json","sha256":"abc","bytes":1}"#
        let d = try decode(#""embeddingModel":"bge-m3","dims":8,"count":1,"labels":\#(blob),"vectors":\#(blob),"#)
        #expect(d.datasetVersion == "v1")
        #expect(d.checksums.isEmpty)
    }

    /// The descriptor is persisted between launches, so what it encodes has to decode back identically —
    /// a capability lost in the round trip would go quiet only on the second launch.
    @Test("a descriptor round-trips through Codable with its capabilities intact")
    func test_codableRoundTrip() throws {
        let original = DatasetDescriptor(datasetVersion: "v1", taxonomyVersion: "t01",
                                         checksums: ["storeSha256": "s"],
                                         signature: "ed25519:AAAA", embed: true, queries: true)
        let decoded = try JSONDecoder().decode(DatasetDescriptor.self,
                                               from: try JSONEncoder().encode(original))
        #expect(decoded == original)
        #expect(decoded.providesEmbed)
        #expect(decoded.providesQueries)
        #expect(decoded.signature == "ed25519:AAAA")
    }
}
