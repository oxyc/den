import Foundation
import Testing
@testable import DenKit

/// How the shared HTTP layer reads a server's rate limits and holds a host for them.
@Suite("Rate limits")
struct RateLimitTests {
    private func okData() -> Data { Data(#"{"ok":true}"#.utf8) }

    private func req(_ path: String) -> URLRequest {
        URLRequest(url: URL(string: "https://api.example\(path)")!)
    }

    @Test("Retry-After wins; an exhausted quota's reset is read without it")
    func test_retryAfterSources() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)     // 2023-11-14T22:13:20Z
        func response(_ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: "https://api.example")!, statusCode: 429, httpVersion: nil, headerFields: headers)!
        }
        let quota = #""default";r=0;t=40"#
        #expect(RetryPolicy.retryAfter(for: response(["Retry-After": "5", "RateLimit": quota]), now: now) == 5)
        #expect(RetryPolicy.retryAfter(for: response(["RateLimit": quota]), now: now) == 40)
        #expect(RetryPolicy.retryAfter(for: response(["Retry-After": "86400"]), now: now) == 3600)
        #expect(RetryPolicy.retryAfter(for: response([:]), now: now) == nil)
        #expect(RetryPolicy().throttledUntil(for: response(["RateLimit": quota]), now: now) == now.addingTimeInterval(40))
    }

    @Test("rate-limit headers: an exhausted quota's reset in each form; quota left says nothing", arguments: [
        (["RateLimit": #""default";r=0;t=30"#], 30),                      // IETF draft, structured
        (["RateLimit": #""default";r=5;t=30"#], nil),
        (["RateLimit": "limit=10, remaining=0, reset=12"], 12),            // earlier draft
        (["RateLimit-Remaining": "0", "RateLimit-Reset": "7"], 7),
        (["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1700000090"], 90),   // a Unix time
        (["X-RateLimit-Remaining": "3", "X-RateLimit-Reset": "20"], nil),
        ([:], nil),
    ] as [([String: String], Double?)])
    func test_quotaResetDelay(headers: [String: String], expected: Double?) {
        let response = HTTPURLResponse(url: URL(string: "https://api.example")!, statusCode: 200, httpVersion: nil,
                                       headerFields: headers)!
        #expect(RetryPolicy.quotaResetDelay(for: response, now: Date(timeIntervalSince1970: 1_700_000_000)) == expected)
    }

    @Test("a response reporting its quota used up holds the host until the reset, before any 429")
    func test_exhaustedQuotaHoldsHost() async throws {
        let clock = TestTimeSource()
        let mock = MockHTTPClient()
            .on("/x", .ok(okData()).with(headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "15"]))
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
                                         time: clock, sleep: { _ in }, jitter: { 1 })
        let (_, response) = try await client.data(for: req("/x"))
        #expect(response.statusCode == 200)
        await #expect(throws: HTTPClientError.circuitOpen) { _ = try await client.data(for: req("/x")) }
        #expect(mock.requestCount == 1)
        clock.advance(by: 16)
        #expect(await client.breakerState(host: "api.example") == .closed)
    }

    @Test("clients sharing a breaker pool share a throttle — and one port's hold leaves the next port open")
    func test_sharedPool() async throws {
        let clock = TestTimeSource()
        let pool = HostCircuitBreakers(policy: .aggressive, time: clock)
        let mock = MockHTTPClient()
            .on(":8081/recommend", .status(429).with(headers: ["Retry-After": "30"]))
            .setFallback(.ok(okData()))
        let recommend = ResilientHTTPClient(wrapping: mock, policy: .aggressive, breakers: pool, time: clock,
                                            sleep: { _ in }, jitter: { 1 })
        let embed = ResilientHTTPClient(wrapping: mock, policy: .aggressive, breakers: pool, time: clock,
                                        sleep: { _ in }, jitter: { 1 })
        var ask = URLRequest(url: URL(string: "http://192.168.1.10:8081/recommend")!)
        ask.httpMethod = "POST"
        _ = try await recommend.data(for: ask)
        var vector = URLRequest(url: URL(string: "http://192.168.1.10:8081/embed")!)
        vector.httpMethod = "POST"
        await #expect(throws: HTTPClientError.circuitOpen) { _ = try await embed.data(for: vector) }
        #expect(mock.requestCount == 1, "the second client never asked the throttled atlas")
        let (_, scout) = try await embed.data(for: URLRequest(url: URL(string: "http://192.168.1.10:8080/stream")!))
        #expect(scout.statusCode == 200, "scout, on the next port of the same box, is not held")
    }

    @Test("a request marked as answering with 429 (a device-code poll's slow_down) neither sets nor honours a hold")
    func test_429_answerIsExempt() async throws {
        let mock = MockHTTPClient()
            .on("/oauth/device/token", .status(429))
            .on("/sync/history", .status(429).with(headers: ["Retry-After": "60"]))
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
                                         time: TestTimeSource(), sleep: { _ in }, jitter: { 1 })
        var poll = req("/oauth/device/token")
        poll.httpMethod = "POST"
        poll.markRateLimitAsAnswer()
        for _ in 0..<3 {
            let (_, response) = try await client.data(for: poll)   // each poll reaches the server and reads 429
            #expect(response.statusCode == 429)
        }
        #expect(await client.breakerState(host: "api.example") == .closed)
        #expect(mock.allRequests.allSatisfy { !$0.rateLimitIsAnswer }, "the marker never goes on the wire")

        var write = req("/sync/history")
        write.httpMethod = "POST"
        _ = try await client.data(for: write)                     // an ordinary write's 429 closes the host…
        #expect(await client.breakerState(host: "api.example") == .open)
        let (_, polled) = try await client.data(for: poll)        // …and the sign-in poll still goes out
        #expect(polled.statusCode == 429)
        #expect(mock.requestCount == 5)
    }
}
