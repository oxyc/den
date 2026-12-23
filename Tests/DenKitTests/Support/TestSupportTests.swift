import Foundation
import Testing
@testable import DenKit

/// Self-tests for the test infrastructure (M0-02). The helpers are code too —
/// each gets its own proof so later tickets can lean on them.
@Suite("Test infrastructure")
struct TestSupportTests {
    private struct SampleDTO: Decodable, Equatable {
        let id: Int
        let title: String
        let year: Int
    }

    // M0-02 AC1 — a model decodes from a stubbed response through the HTTPClient seam.
    @Test("mock seam returns a stubbed body the caller can decode")
    func test_infra_mockSeamDecodes() async throws {
        let mock = MockHTTPClient()
            .on("/movie/550", .json(#"{"id":550,"title":"Fight Club","year":1999}"#))

        let request = URLRequest(url: URL(string: "https://api.themoviedb.org/3/movie/550")!)
        let (data, response) = try await mock.data(for: request)

        #expect(response.statusCode == 200)
        let dto = try JSONDecoder().decode(SampleDTO.self, from: data)
        #expect(dto == SampleDTO(id: 550, title: "Fight Club", year: 1999))
        #expect(mock.requestCount == 1)
    }

    @Test("mock surfaces injected status codes and transport errors")
    func test_infra_mockInjectsFailures() async throws {
        let mock = MockHTTPClient()
            .on("/rate-limited", .status(429))
            .on("/boom", .failure(URLError(.timedOut)))

        let (_, rl) = try await mock.data(for: URLRequest(url: URL(string: "https://x/rate-limited")!))
        #expect(rl.statusCode == 429)

        await #expect(throws: URLError.self) {
            _ = try await mock.data(for: URLRequest(url: URL(string: "https://x/boom")!))
        }
    }

    // M0-02 AC (fixtures loader) — the shared Fixtures tree loads + decodes.
    @Test("fixtures loader reads the shared Fixtures tree")
    func test_infra_fixturesLoad() throws {
        let dto = try Fixtures.decode(SampleDTO.self, from: "infra/sample.json")
        #expect(dto == SampleDTO(id: 550, title: "Fight Club", year: 1999))
    }

    @Test("fixtures loader fails loudly on a missing file")
    func test_infra_fixturesMissingThrows() {
        #expect(throws: Fixtures.FixtureError.self) {
            _ = try Fixtures.data("infra/does_not_exist.json")
        }
    }

    @Test("TestTimeSource advances deterministically without sleeping")
    func test_infra_testClockAdvances() {
        let clock = TestTimeSource(Date(timeIntervalSince1970: 1_000))
        #expect(clock.now == Date(timeIntervalSince1970: 1_000))
        clock.advance(by: 60)
        #expect(clock.now == Date(timeIntervalSince1970: 1_060))
    }

    @Test("live-smoke is gated off unless RUN_LIVE_SMOKE=1")
    func test_infra_liveSmokeGated() {
        // In normal PR runs the env var is unset → suites must skip.
        if ProcessInfo.processInfo.environment["RUN_LIVE_SMOKE"] == nil {
            #expect(LiveSmoke.isEnabled == false)
        }
    }
}

// M0-02 AC2 — real `URLSession` exercised through the Mutex-backed URLProtocol.
@Suite("URLProtocol mock")
struct MutexURLProtocolTests {
    @Test("real URLSession routes through MutexURLProtocol")
    func test_infra_urlProtocolMock() async throws {
        let session = MutexURLProtocol.session(Self.pong(#"{"pong":true}"#))
        let (data, http) = try await session.data(
            for: URLRequest(url: URL(string: "https://example.com/ping")!)
        )
        #expect(http.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self) == #"{"pong":true}"#)
    }

    @Test("concurrent sessions each reach only their own handler")
    func test_infra_urlProtocolMock_isolated() async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for index in 0..<50 {
                group.addTask {
                    let body = #"{"session":\#(index)}"#
                    let (data, _) = try await MutexURLProtocol.session(Self.pong(body))
                        .data(for: URLRequest(url: URL(string: "https://example.com/ping")!))
                    return String(decoding: data, as: UTF8.self) == body
                }
            }
            for try await answeredByOwnHandler in group { #expect(answeredByOwnHandler) }
        }
    }

    private static func pong(_ body: String) -> MutexURLProtocol.Handler {
        { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }
    }
}
