import Foundation
import Testing
@testable import DenKit

/// Every den addon writes the caller's `X-Request-Id` into its request log line, and Den logs the same id
/// on its side — the one field that joins a device log line to the server line for the same request.
@Suite("X-Request-Id tags every addon request")
struct AddonRequestIDTests {
    private let base = URL(string: "http://192.168.1.10:8080")!

    @Test("each request carries its own eight-hex id")
    func test_eachRequestTagged() async throws {
        let mock = MockHTTPClient()
        mock.on("/stream/", .json(#"{"streams":[]}"#))
        let client = AddonClient(httpClient: mock, baseURL: base)
        _ = try await client.streams(type: .movie, id: "tt1")
        _ = try await client.streams(type: .movie, id: "tt1")

        let ids = mock.allRequests.compactMap { $0.value(forHTTPHeaderField: "X-Request-Id") }
        #expect(ids.count == 2)
        #expect(ids.allSatisfy { $0.count == 8 && $0.allSatisfy(\.isHexDigit) }, "\(ids)")
        #expect(Set(ids).count == 2, "a reused id would join two requests into one story")
    }

    @Test("the embed POST is tagged too")
    func test_embedTagged() async throws {
        let mock = MockHTTPClient()
        mock.on("/embed", .json(#"{"vector":[1,-2]}"#))
        _ = try await AddonClient(httpClient: mock, baseURL: base).queryEmbed("heist")
        #expect(mock.lastRequest?.value(forHTTPHeaderField: "X-Request-Id") != nil)
    }

    /// A failed request is the one most worth finding on the server side.
    @Test("a failing request is still tagged")
    func test_failureTagged() async throws {
        let mock = MockHTTPClient()
        mock.on("/stream/", .status(503))
        await #expect(throws: AddonError.http(503)) {
            try await AddonClient(httpClient: mock, baseURL: base).streams(type: .movie, id: "tt1")
        }
        #expect(mock.lastRequest?.value(forHTTPHeaderField: "X-Request-Id") != nil)
    }
}
