import Foundation
import Testing
@testable import DenKit

/// FP-1 — `AddonClient.dataset()` fetches `{base}/dataset.json` with the same https-only + size-cap guards as
/// `manifest()`, and the `dataset` resource declaration routes like any Stremio resource.
@Suite("AddonClient dataset (FP-1)")
struct AddonClientDatasetTests {
    private let base = URL(string: "https://addon.example")!

    @Test("dataset() fetches /dataset.json and decodes the descriptor")
    func test_datasetFetch() async throws {
        let mock = MockHTTPClient().on("/dataset.json", .ok(try Fixtures.data("dataset/valid.json")))
        let d = try await AddonClient(httpClient: mock, baseURL: base).dataset()
        #expect(d.signature == "ed25519:deadbeef")
        #expect(mock.lastRequest?.url?.absoluteString.hasSuffix("/dataset.json") == true)
    }

    @Test("queryEmbed() POSTs the query to /embed and decodes the int8 vector")
    func test_queryEmbed() async throws {
        // den-embed sends values in [-127, 127] (its symmetric quantizer) — decoded verbatim to Int8.
        let mock = MockHTTPClient().on("/embed", .ok(Data(#"{"vector":[10,-20,127,-127],"dims":4,"model":"bge-m3"}"#.utf8)))
        let vec = try await AddonClient(httpClient: mock, baseURL: base).queryEmbed("a heist thriller")
        #expect(vec == [10, -20, 127, -127])
        #expect(mock.lastRequest?.httpMethod == "POST")
        #expect(mock.lastRequest?.url?.absoluteString.hasSuffix("/embed") == true)
        let body = try #require(mock.lastRequest?.httpBody)
        #expect(try JSONDecoder().decode([String: String].self, from: body)["text"] == "a heist thriller")
    }

    @Test("dataset(): http (non-https) base rejected before any request")
    func test_datasetInsecureScheme() async {
        let mock = MockHTTPClient()
        await #expect(throws: AddonError.insecureScheme) {
            _ = try await AddonClient(httpClient: mock,
                                      baseURL: URL(string: "http://insecure.example")!).dataset()
        }
        #expect(mock.requestCount == 0)
    }

    @Test("dataset(): oversize response rejected by the byte cap")
    func test_datasetOversize() async throws {
        // A body larger than the client's cap must be refused (untrusted addon can't OOM us).
        let big = Data(repeating: 0x7b, count: 4096)   // "{"… never valid, but the cap fires first
        let mock = MockHTTPClient().on("/dataset.json", .ok(big))
        let client = AddonClient(httpClient: mock, baseURL: base, maxResponseBytes: 1024)
        await #expect(throws: AddonError.responseTooLarge) { _ = try await client.dataset() }
    }

    @Test("dataset resource declaration is recognized; a stream-only addon does not provide it")
    func test_datasetResourceProvides() {
        let withDS = AddonManifest(id: "a", name: "A", version: "1",
                                   resources: ["dataset", "catalog"], types: ["movie"])
        let without = AddonManifest(id: "b", name: "B", version: "1",
                                    resources: ["stream"], types: ["movie"])
        #expect(withDS.provides(DenAddonResource.dataset))
        #expect(!without.provides(DenAddonResource.dataset))
    }
}
