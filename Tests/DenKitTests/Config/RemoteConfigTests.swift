import Foundation
import Testing
@testable import DenKit

@Suite("SemanticVersion")
struct SemanticVersionTests {
    @Test("parses x.y.z and x.y")
    func test_parse() {
        #expect(SemanticVersion("1.2.3") == SemanticVersion(1, 2, 3))
        #expect(SemanticVersion("2.0") == SemanticVersion(2, 0, 0))
    }

    @Test("rejects malformed versions", arguments: ["", "1", "x.y.z", "1.2.3.4", "-1.0.0", "1.2.b"])
    func test_parseInvalid(input: String) {
        #expect(SemanticVersion(input) == nil)
    }

    @Test("orders correctly", arguments: zip(
        ["1.0.0", "1.0.0", "1.1.0", "0.9.9", "1.9.9"],
        ["1.0.1", "1.0.0", "1.1.9", "1.0.0", "2.0.0"]))
    func test_ordering(lower: String, higher: String) {
        let lhs = SemanticVersion(lower)!
        let rhs = SemanticVersion(higher)!
        #expect(lhs <= rhs)
    }
}

@Suite("RemoteConfig")
struct RemoteConfigTests {
    private func config() throws -> RemoteConfig {
        try RemoteConfigClient.decode(Fixtures.data("denedge/config.json"))
    }

    @Test("decodes the config fixture")
    func test_decode() throws {
        let cfg = try config()
        #expect(cfg.minSupportedVersion == SemanticVersion(0, 1, 0))
        #expect(cfg.recommendedVersion == SemanticVersion(0, 3, 0))
        #expect(cfg.notice?.message == "Welcome to Den.")
    }

    @Test("kill-switch: a flag off overrides a true default, addonModule on, unknown uses default")
    func test_features() throws {
        let cfg = try config()
        #expect(cfg.isEnabled("experimentalFlag", default: true) == false)  // killed
        #expect(cfg.isEnabled(Feature.addonModule, default: false) == true)
        #expect(cfg.isEnabled("unknownFlag", default: true) == true)        // local default
    }

    @Test("update gate: hard below min, soft below recommended, none above")
    func test_updateRequirement() throws {
        let cfg = try config()   // min 0.1.0, recommended 0.3.0
        #expect(cfg.updateRequirement(current: SemanticVersion(0, 0, 5)) == .hard)
        #expect(cfg.updateRequirement(current: SemanticVersion(0, 1, 0)) == .soft)
        #expect(cfg.updateRequirement(current: SemanticVersion(0, 2, 9)) == .soft)
        #expect(cfg.updateRequirement(current: SemanticVersion(0, 3, 0)) == .none)
        #expect(cfg.updateRequirement(current: SemanticVersion(1, 0, 0)) == .none)
    }

    @Test("client fetch parses a 200 config")
    func test_clientFetchSuccess() async throws {
        let mock = MockHTTPClient().on("/config", .ok(try Fixtures.data("denedge/config.json")))
        let client = RemoteConfigClient(httpClient: mock, baseURL: URL(string: "https://den-edge")!)
        let cfg = await client.fetch()
        #expect(cfg.minSupportedVersion == SemanticVersion(0, 1, 0))
    }

    @Test("client never throws — failures degrade to the permissive default", arguments: [500, 503])
    func test_clientFetchFailureDegrades(status: Int) async throws {
        let mock = MockHTTPClient().on("/config", .status(status))
        let client = RemoteConfigClient(httpClient: mock, baseURL: URL(string: "https://den-edge")!)
        #expect(await client.fetch() == RemoteConfig.permissiveDefault)
        #expect(await client.fetchAvailable() == nil)
    }

    @Test("malformed config degrades to the permissive default, not a crash")
    func test_clientMalformedDegrades() async throws {
        let mock = MockHTTPClient().on("/config", .json("{ not json"))
        let client = RemoteConfigClient(httpClient: mock, baseURL: URL(string: "https://den-edge")!)
        #expect(await client.fetch() == RemoteConfig.permissiveDefault)
        #expect(await client.fetchAvailable() == nil)
    }

    @Test("availability-aware refresh distinguishes a transport outage from a permissive config")
    func test_clientTransportFailureUnavailable() async {
        let mock = MockHTTPClient().on("/config", .failure(URLError(.notConnectedToInternet)))
        let client = RemoteConfigClient(httpClient: mock, baseURL: URL(string: "https://den-edge")!)
        #expect(await client.fetchAvailable() == nil)
        #expect(await client.fetch() == .permissiveDefault, "the legacy launch API remains fail-open")
    }
}
