import Foundation
import Testing
@testable import DenKit

@Suite("Test runs stay off the production den-edge")
struct TestRunEdgeGuardTests {
    /// The household's den-edge names as a configured build carries them (`DenServerConfiguration.hosts`).
    static let production = DenServerConfiguration(info: [
        DenServerConfiguration.apiKey: "d-api.den.example",
        DenServerConfiguration.lanBootstrapKey: "192.168.1.10:8094",
    ]).hosts

    @Test("a UI-test launch and an XCTest-hosted app are test runs; a normal launch is not")
    func test_isTestRun() {
        #expect(TestRunEdgeGuard.isTestRun(arguments: ["Den", "--uitesting"], environment: [:]))
        #expect(TestRunEdgeGuard.isTestRun(arguments: ["Den"],
                                           environment: ["XCTestConfigurationFilePath": "/tmp/x.xctestconfiguration"]))
        #expect(!TestRunEdgeGuard.isTestRun(arguments: ["Den", "--no-binge"], environment: ["HOME": "/"]))
    }

    @Test("in a test run the production den-edge, public or LAN, becomes an address that never resolves")
    func test_productionRefusedInTestRun() {
        #expect(Self.production == ["d-api.den.example", "192.168.1.10"])
        for raw in ["https://d-api.den.example", "http://192.168.1.10:8094", "https://D-API.den.example/lib/x/batch"] {
            let guarded = TestRunEdgeGuard.edge(URL(string: raw)!, productionHosts: Self.production, testRun: true)
            #expect(guarded == TestRunEdgeGuard.unreachableEdge, "\(raw)")
            #expect(!Self.production.contains(guarded.host() ?? ""))
        }
    }

    @Test("a local fake edge stays reachable in a test run, and a normal launch is untouched")
    func test_otherEdgesUntouched() {
        let fake = URL(string: "http://127.0.0.1:8094")!
        #expect(TestRunEdgeGuard.edge(fake, productionHosts: Self.production, testRun: true) == fake)
        let live = URL(string: "https://d-api.den.example")!
        #expect(TestRunEdgeGuard.edge(live, productionHosts: Self.production, testRun: false) == live)
    }

    @Test("the hosted-test transport rejects an attributable public URL before asking its wrapped transport")
    func test_transportRejectsPublicURL() async {
        let transport = TestRunHTTPClient(wrapping: NeverHTTP())
        do {
            _ = try await transport.data(for: URLRequest(url: URL(string: "https://api.example.test/live")!))
            Issue.record("public request unexpectedly reached the transport")
        } catch let rejection as TestRunHTTPClient.Rejection {
            #expect(rejection == .unapprovedURL("https://api.example.test/live"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test("an explicitly local fixture server remains reachable")
    func test_transportAllowsLoopback() async throws {
        let transport = TestRunHTTPClient(wrapping: FixtureHTTP())
        let (_, response) = try await transport.data(
            for: URLRequest(url: URL(string: "http://127.0.0.1:9876/fixture")!)
        )
        #expect(response.statusCode == 204)
    }
}

private struct NeverHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        Issue.record("wrapped transport was asked for \(request.url?.absoluteString ?? "<missing>")")
        throw URLError(.unknown)
    }
}

private struct FixtureHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        (Data(), HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!)
    }
}
