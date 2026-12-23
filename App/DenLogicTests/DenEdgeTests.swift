import CryptoKit
import Foundation
import Testing
@testable import Den
import DenKit

/// M5-05 — proves the den-edge URL override is read by den-edge calls (it was read-only).
@Suite("DenEdge URL override (M5-05)")
struct DenEdgeTests {
    /// A build configured with a server; the real build's own configuration is whatever Secrets.xcconfig says.
    private static let server = DenServerConfiguration(
        api: URL(string: "https://d-api.den.example"), web: URL(string: "https://d.den.example"),
        lanBootstrap: URL(string: "http://192.168.1.10:8094")
    )

    @Test("a configured custom URL is used when the custom-server opt-in is on (AC1)")
    func test_settings_denEdgeURLOverride() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        defaults.set(true, forKey: DenEdge.customKey)
        defaults.set("https://my-edge.example", forKey: DenEdge.storageKey)
        #expect(DenEdge.baseURL(defaults, server: Self.server) == URL(string: "https://my-edge.example")!)
    }

    @Test("a custom URL set while the opt-in is off is ignored → the build's server")
    func test_denEdge_customOffIgnoresURL() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        defaults.set("https://my-edge.example", forKey: DenEdge.storageKey)   // stored but not opted in
        #expect(DenEdge.baseURL(defaults, server: Self.server, testRun: false) == Self.server.api)
    }

    @Test("no override → the build's den-edge")
    func test_denEdge_default() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        #expect(DenEdge.baseURL(defaults, server: Self.server, testRun: false) == Self.server.api)
        #expect(DenEdge.isConfigured(defaults, server: Self.server))
    }

    /// A build with no `DEN_EDGE_*` settings has no server: every den-edge request is addressed at a URL that
    /// fails on the device, the phone has no page to open, and only a custom server configures it.
    @Test("no build server and no custom server → nothing to reach")
    func test_denEdge_unconfigured() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        #expect(!DenEdge.isConfigured(defaults, server: .none))
        #expect(DenEdge.baseURL(defaults, server: .none, testRun: false) == DenServerConfiguration.unconfiguredEdge)
        #expect(DenEdge.bootstrapURL(defaults, server: .none, testRun: false)
                == DenServerConfiguration.unconfiguredEdge)
        #expect(DenEdge.companionBaseURL(defaults, server: .none) == nil)
        defaults.set(true, forKey: DenEdge.customKey)
        defaults.set("https://my-edge.example", forKey: DenEdge.storageKey)
        #expect(DenEdge.isConfigured(defaults, server: .none))
        #expect(DenEdge.baseURL(defaults, server: .none, testRun: false) == URL(string: "https://my-edge.example")!)
    }

    /// These tests run hosted in the app, so this process is exactly the test run that used to sync against the
    /// live den-edge.
    @Test("a test run never resolves den-edge to a production host, even through a custom server")
    func test_denEdge_testRunNeverProduction() throws {
        #expect(AppEnvironment.current.isTestRun)
        #expect(AppEnvironment(arguments: ["--uitesting"]).isTestRun)
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        for server in [Self.server, DenServerConfiguration.current] {
            for url in [DenEdge.baseURL(defaults, server: server), DenEdge.bootstrapURL(defaults, server: server)] {
                #expect(!server.hosts.contains(url.host() ?? ""), "\(url)")
            }
        }
        defaults.set(true, forKey: DenEdge.customKey)
        defaults.set(try #require(Self.server.api).absoluteString, forKey: DenEdge.storageKey)
        #expect(!Self.server.hosts.contains(DenEdge.baseURL(defaults, server: Self.server).host() ?? ""))
    }

    @MainActor
    @Test("an XCTest-hosted launch builds the isolated graph and starts no network work")
    func test_hostedGraphIsIsolated() async throws {
        let transport = HostedGraphCountingHTTP()
        let environment = AppEnvironment(
            arguments: ["Den"], environment: ["XCTestConfigurationFilePath": "/tmp/hosted.xctestconfiguration"]
        )
        let model = AppModel(environment: environment, testingTransport: transport)
        #expect(environment.isTestRun && !environment.isUITesting)
        #expect(model.http is ResilientHTTPClient)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!(await transport.hasRequests))
    }

    /// Requests are addressed at den-edge's public name and routed home from there; the LAN address is only
    /// what the routes table is fetched from. Tying the two together is what made reaching den-edge away
    /// from home depend on the table publishing the LAN address publicly.
    @Test("the request origin is the public name; the table is bootstrapped from the LAN")
    func test_denEdge_requestOriginAndBootstrapDiffer() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        #expect(DenEdge.baseURL(defaults, server: Self.server, testRun: false).scheme == "https")
        #expect(DenEdge.bootstrapURL(defaults, server: Self.server, testRun: false) == Self.server.lanBootstrap)
        #expect(DenEdge.baseURL(defaults, server: Self.server, testRun: false)
                != DenEdge.bootstrapURL(defaults, server: Self.server, testRun: false))
    }

    @Test("a build with no LAN address bootstraps from its public name")
    func test_denEdge_noLANBootstrap() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let server = DenServerConfiguration(api: Self.server.api, web: Self.server.web, lanBootstrap: nil)
        #expect(DenEdge.bootstrapURL(defaults, server: server, testRun: false) == server.api)
    }

    @Test("a self-hoster's custom server is both roles — they gave one address, there is no second to probe")
    func test_denEdge_customIsBothRoles() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        defaults.set(true, forKey: DenEdge.customKey)
        defaults.set("https://my-edge.example", forKey: DenEdge.storageKey)
        #expect(DenEdge.bootstrapURL(defaults, server: Self.server) == URL(string: "https://my-edge.example")!)
        #expect(DenEdge.bootstrapURL(defaults, server: Self.server) == DenEdge.baseURL(defaults, server: Self.server))
    }

    @Test("the phone is sent to Den on the web's public HTTPS name, or to the custom server when there is one")
    func test_denEdge_companionURL() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        #expect(DenEdge.companionBaseURL(defaults, server: Self.server) == Self.server.web)
        #expect(DenEdge.companionBaseURL(defaults, server: Self.server)?.scheme == "https")
        defaults.set(true, forKey: DenEdge.customKey)
        defaults.set("https://my-edge.example", forKey: DenEdge.storageKey)
        #expect(DenEdge.companionBaseURL(defaults, server: Self.server) == URL(string: "https://my-edge.example")!)
    }
}

private actor HostedGraphCountingHTTP: HTTPClient {
    private(set) var count = 0
    var hasRequests: Bool { count >= 1 }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        count += 1
        throw URLError(.unsupportedURL)
    }
}
