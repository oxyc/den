@testable import Den
import DenKit
import Foundation
import Testing

/// The iPhone reaches add-ons through the same construction as the Apple TV (`AddonNetwork`): no cache under
/// `/stream`, whose answers carry expiring debrid links, and the one shared breaker pool.
@MainActor
@Suite("Mobile add-on network")
struct MobileAddonNetworkTests {
    @Test("a /stream answer that grants max-age is fetched again, with the persistent HTTP cache on")
    func streamIsNeverServedFromTheCache() async throws {
        let origin = ExpiringLinkHTTP()
        let state = MobileAppState(secure: InMemorySecureStore(), http: origin, persistentHTTPCache: true)
        let url = try #require(URL(string: "https://addon.test/\(UUID().uuidString)/stream/movie/tt1.json"))
        _ = try await state.addonClient.data(for: URLRequest(url: url))
        _ = try await state.addonClient.data(for: URLRequest(url: url))
        #expect(await origin.streamRequests == 2, "an expiring link must come from the add-on every time")
    }

    @Test("the add-on client shares the breaker pool every other add-on client uses")
    func breakersAreShared() async throws {
        let host = "breaker-\(UUID().uuidString.lowercased()).test"
        let url = try #require(URL(string: "https://\(host)/stream/movie/tt1.json"))
        let down = FailingHTTP()
        let other = AddonNetwork.client(over: down)
        for _ in 0..<3 { _ = try? await other.data(for: URLRequest(url: url)) }

        let origin = ExpiringLinkHTTP()
        let state = MobileAppState(secure: InMemorySecureStore(), http: origin)
        await #expect(throws: HTTPClientError.circuitOpen) {
            try await state.addonClient.data(for: URLRequest(url: url))
        }
        #expect(await origin.streamRequests == 0, "the host was already known to be down")
    }
}

private actor ExpiringLinkHTTP: HTTPClient {
    private(set) var streamRequests = 0

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        if url.path.contains("/stream/") { streamRequests += 1 }
        return (Data(#"{"streams":[{"url":"https://debrid.test/dl/1"}]}"#.utf8), HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json", "Cache-Control": "public, max-age=3600"]
        )!)
    }
}

private struct FailingHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.cannotConnectToHost)
    }
}
