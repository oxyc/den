import Foundation
import Testing
@testable import DenKit

@Suite("The Den server comes from build settings, and none is a valid answer")
struct DenServerConfigurationTests {
    @Test("bare hosts get https for the public names and http for the LAN bootstrap")
    func bareHosts() {
        let server = DenServerConfiguration(info: [
            DenServerConfiguration.apiKey: "d-api.den.example",
            DenServerConfiguration.webKey: "d.den.example",
            DenServerConfiguration.lanBootstrapKey: "192.168.1.10:8094",
        ])
        #expect(server.api == URL(string: "https://d-api.den.example"))
        #expect(server.web == URL(string: "https://d.den.example"))
        #expect(server.lanBootstrap == URL(string: "http://192.168.1.10:8094"))
        #expect(server.isConfigured)
        #expect(server.hosts == ["d-api.den.example", "d.den.example", "192.168.1.10"])
    }

    @Test("a value with its own scheme keeps it")
    func explicitScheme() {
        let server = DenServerConfiguration(info: [DenServerConfiguration.apiKey: "http://den.example:8094"])
        #expect(server.api == URL(string: "http://den.example:8094"))
    }

    @Test("empty, missing, whitespace or non-http values mean no server")
    func unconfigured() {
        for info: [String: Any] in [[:], [DenServerConfiguration.apiKey: ""], [DenServerConfiguration.apiKey: "  "],
                                    [DenServerConfiguration.apiKey: "ftp://den.example"]] {
            let server = DenServerConfiguration(info: info)
            #expect(!server.isConfigured, "\(info)")
            #expect(server.hosts.isEmpty, "\(info)")
        }
        #expect(DenServerConfiguration.none.hosts.isEmpty)
    }

    @Test("a test run's server names only reserved hosts that never resolve")
    func testRunServer() {
        let server = DenServerConfiguration.testRun
        #expect(server.isConfigured)
        #expect(server.web != nil)
        #expect(!server.hosts.isEmpty)
        #expect(server.hosts.allSatisfy { $0.hasSuffix(".example") })
    }

    /// The scheme has no URLSession handler, so a request still built against it fails on the device.
    @Test("the unconfigured edge never reaches the network")
    func unconfiguredEdgeFailsLocally() async {
        let request = URLRequest(url: DenServerConfiguration.unconfiguredEdge.appending(path: "routes"))
        do {
            _ = try await URLSession(configuration: .ephemeral).data(for: request)
            Issue.record("a request to the unconfigured edge succeeded")
        } catch let error as URLError {
            #expect(error.code == .unsupportedURL)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
}
