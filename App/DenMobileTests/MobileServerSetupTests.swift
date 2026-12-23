@testable import Den
import DenKit
import Foundation
import Testing

/// Records every request and refuses each with a 404, which nothing retries.
private actor RecordingEdge: HTTPClient {
    private(set) var urls: [URL] = []

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        urls.append(url)
        return (Data(), try #require(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)))
    }
}

@MainActor
@Suite("A phone with no Den server connects to one before linking")
struct MobileServerSetupTests {
    @Test("connecting a server points linking at it")
    func useServerRepointsPairing() async throws {
        let edge = RecordingEdge()
        let state = MobileAppState(secure: InMemorySecureStore(), http: edge,
                                   edgeURL: DenServerConfiguration.unconfiguredEdge, persistentHTTPCache: false)
        #expect(!state.hasServer, "the pairing screen opens on the connect step")
        await state.start()
        #expect(state.sessionState == .missing)

        let server = try #require(URL(string: "https://den-setup.test"))
        state.useServer(server)
        #expect(state.hasServer, "the pairing screen moves on to linking")
        await state.joinHousehold(code: "ABCD-EFGH-JKLM", label: "Phone")

        let pairing = await edge.urls.filter { $0.path().hasPrefix("/pair/") }
        #expect(!pairing.isEmpty, "the join reached the network")
        #expect(pairing.allSatisfy { $0.host() == "den-setup.test" }, "linking goes to the connected server: \(pairing)")
    }

    @Test("a build with a server opens straight on linking")
    func configuredBuildLinks() {
        let state = MobileAppState(secure: InMemorySecureStore(), http: RecordingEdge(),
                                   edgeURL: URL(string: "https://configured.test")!, persistentHTTPCache: false)
        #expect(state.hasServer)
    }
}
