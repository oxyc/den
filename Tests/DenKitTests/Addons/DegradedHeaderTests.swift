import Foundation
import Testing
@testable import DenKit

/// The header end to end, not just the enum. den-scout answers a broken-upstream request `200` with an
/// empty list and explains itself in `X-Den-Degraded`; Den read the body and ignored the header, so a
/// debrid outage reached the viewer as "check your plugins are running".
@Suite("X-Den-Degraded reaches the caller")
struct DegradedHeaderTests {
    private let base = URL(string: "http://192.168.1.10:8080/manifest.json")!
    private func client(_ mock: MockHTTPClient) -> AddonClient {
        AddonClient(httpClient: mock, baseURL: base.deletingLastPathComponent())
    }

    private func emptyStreams(degraded: String?) -> MockHTTPClient {
        let mock = MockHTTPClient()
        var stub = MockHTTPClient.Stub.json(#"{"streams":[]}"#)
        if let degraded { stub = stub.with(headers: ["X-Den-Degraded": degraded]) }
        mock.on("/stream/", stub)
        return mock
    }

    @Test("a degraded header is carried through verbatim as degradedReason")
    func test_headerReachesTheResult() async throws {
        let degraded = try await client(emptyStreams(degraded: "service"))
            .streamsResult(type: .tv, id: "tt1:1:1")
        #expect(degraded.degradedReason == "service")
        #expect(degraded.streams.isEmpty)
        // The address travels with it, so a message can name which addon rather than "your plugins".
        #expect(degraded.address.contains("192.168.1.10"))
    }

    /// An empty list with NO header is a genuine "no sources", and must not be dressed up as an outage.
    @Test("a healthy empty answer is not degraded")
    func test_healthyEmptyIsNotDegraded() async throws {
        let result = try await client(emptyStreams(degraded: nil)).streamsResult(type: .tv, id: "tt1:1:1")
        #expect(result.degradedReason == nil)
        #expect(result.streams.isEmpty)
    }

    @Test("an empty degraded header stays nil")
    func test_emptyHeaderIgnored() async throws {
        let result = try await client(emptyStreams(degraded: ""))
            .streamsResult(type: .tv, id: "tt1:1:1")
        #expect(result.degradedReason == nil)
    }
}
