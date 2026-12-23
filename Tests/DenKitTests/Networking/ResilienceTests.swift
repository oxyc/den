import Foundation
import Synchronization
import Testing
@testable import DenKit

/// Records requested backoff durations and returns immediately (no real sleep).
final class RecordingSleeper: @unchecked Sendable {
    private let recorded = Mutex<[Duration]>([])
    var sleep: @Sendable (Duration) async throws -> Void {
        { duration in self.recorded.withLock { $0.append(duration) } }
    }
    var delays: [Duration] { recorded.withLock { $0 } }
    var count: Int { recorded.withLock { $0.count } }
}

@Suite("Networking resilience")
struct ResilienceTests {
    private func okData() -> Data { Data(#"{"ok":true}"#.utf8) }

    @Test("backoff grows exponentially, is capped, and applies jitter")
    func test_backoff_sequence() {
        let policy = RetryPolicy(baseDelay: .milliseconds(100), maxDelay: .seconds(1),
                                 multiplier: 2, jitter: 0.5)
        // jitterSample 1 → full capped value; sample 0 → capped*(1-jitter).
        #expect(policy.delay(forAttempt: 1, jitterSample: 1).seconds == 0.1)
        #expect(policy.delay(forAttempt: 2, jitterSample: 1).seconds == 0.2)
        #expect(policy.delay(forAttempt: 3, jitterSample: 1).seconds == 0.4)
        #expect(policy.delay(forAttempt: 10, jitterSample: 1).seconds == 1.0)   // capped
        #expect(policy.delay(forAttempt: 1, jitterSample: 0).seconds == 0.05)   // (1-jitter)*0.1
    }

    @Test("retryable status classification", arguments: zip(
        [200, 404, 429, 500, 503, 418],
        [false, false, false, true, true, false]))
    func test_isRetryable(status: Int, expected: Bool) {
        #expect(RetryPolicy().isRetryable(status: status) == expected)
    }

    // 1_700_000_000 = Tue, 14 Nov 2023 22:13:20 GMT (TestTimeSource's default start).
    @Test("Retry-After parses delta-seconds and every HTTP-date form; junk is nil", arguments: [
        ("120", 120.0), (" 5 ", 5), ("0", 0),
        ("Tue, 14 Nov 2023 22:15:20 GMT", 120),          // IMF-fixdate
        ("Tuesday, 14-Nov-23 22:15:20 GMT", 120),        // obsolete RFC 850
        ("Tue Nov 14 22:15:20 2023", 120),               // obsolete asctime
        ("Tue, 14 Nov 2023 22:12:20 GMT", -60),          // already past
    ] as [(String, Double)])
    func test_retryAfterParsing(value: String, expected: Double) {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(RetryPolicy.retryAfterDelay(value, now: now) == expected)
    }

    @Test("Retry-After junk is not a delay", arguments: ["", "soon", "-5", "1.5", "١٢"])
    func test_retryAfterJunk(value: String) {
        #expect(RetryPolicy.retryAfterDelay(value, now: Date()) == nil)
    }

    @Test("throttle window: 429 default, header honoured and capped; bare 503 isn't a throttle")
    func test_throttledUntil() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func response(_ status: Int, _ retryAfter: String? = nil) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: "https://api.example")!, statusCode: status, httpVersion: nil,
                            headerFields: retryAfter.map { ["Retry-After": $0] })!
        }
        let policy = RetryPolicy()
        #expect(policy.throttledUntil(for: response(429), now: now) == now.addingTimeInterval(30))
        #expect(policy.throttledUntil(for: response(429, "garbage"), now: now) == now.addingTimeInterval(30))
        #expect(policy.throttledUntil(for: response(429, "90"), now: now) == now.addingTimeInterval(90))
        #expect(policy.throttledUntil(for: response(429, "86400"), now: now) == now.addingTimeInterval(3600))
        #expect(policy.throttledUntil(for: response(429, "Tue, 14 Nov 2023 22:12:20 GMT"), now: now) == now)
        #expect(policy.throttledUntil(for: response(503, "45"), now: now) == now.addingTimeInterval(45))
        #expect(policy.throttledUntil(for: response(503), now: now) == nil)
        #expect(policy.throttledUntil(for: response(503, "garbage"), now: now) == nil)
        #expect(policy.throttledUntil(for: response(500, "45"), now: now) == nil)
        #expect(policy.throttledUntil(for: response(200, "45"), now: now) == nil)
    }

    @Test("a 429 is returned at once, not retried, and holds the host open for its Retry-After")
    func test_429_holdsHostForRetryAfter() async throws {
        let clock = TestTimeSource()
        let sleeper = RecordingSleeper()
        let mock = MockHTTPClient()
            .onSequence("/x", [.status(429).with(headers: ["Retry-After": "120"]), .ok(okData())])
            .on("other.example", .ok(okData()))
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
                                         time: clock, sleep: sleeper.sleep, jitter: { 1 })

        let (_, response) = try await client.data(for: req("/x"))
        #expect(response.statusCode == 429)
        #expect(mock.requestCount == 1)               // no retry
        #expect(sleeper.delays.isEmpty)               // and no backoff
        #expect(await client.breakerState(host: "api.example") == .open)

        await #expect(throws: HTTPClientError.circuitOpen) { _ = try await client.data(for: req("/x")) }
        #expect(mock.requestCount == 1)               // fast-failed inside the window
        // Only that host: another one sharing the client still goes out.
        _ = try await client.data(for: URLRequest(url: URL(string: "https://other.example/y")!))

        clock.advance(by: 119)
        #expect(await client.breakerState(host: "api.example") == .open)
        clock.advance(by: 2)
        #expect(await client.breakerState(host: "api.example") == .closed)
        let (_, after) = try await client.data(for: req("/x"))
        #expect(after.statusCode == 200)
    }

    @Test("a 429 with an HTTP-date Retry-After holds the host until that moment")
    func test_429_httpDate() async throws {
        let clock = TestTimeSource()     // 22:13:20 GMT
        let mock = MockHTTPClient().on("/x", .status(429).with(headers: ["Retry-After": "Tue, 14 Nov 2023 22:14:20 GMT"]))
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
                                         time: clock, sleep: { _ in }, jitter: { 1 })
        _ = try await client.data(for: req("/x"))
        clock.advance(by: 59)
        #expect(await client.breakerState(host: "api.example") == .open)
        clock.advance(by: 1)
        #expect(await client.breakerState(host: "api.example") == .closed)
    }

    @Test("a 429 without Retry-After holds for the short default; a long one closes the host for maxHostHold only")
    func test_429_defaultAndCap() async throws {
        let clock = TestTimeSource()
        let mock = MockHTTPClient()
            .on("/bare", .status(429))
            .on("other.example", .status(429).with(headers: ["Retry-After": "999999"]))
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
                                         time: clock, sleep: { _ in }, jitter: { 1 })
        _ = try await client.data(for: req("/bare"))
        _ = try await client.data(for: URLRequest(url: URL(string: "https://other.example/z")!))
        clock.advance(by: 31)
        #expect(await client.breakerState(host: "api.example") == .closed)
        #expect(await client.breakerState(host: "other.example") == .open)
        clock.advance(by: 90)   // 121 s: the header asked for far longer, but the whole host isn't held for it
        #expect(await client.breakerState(host: "other.example") == .closed)
    }

    @Test("every failed try counts against the breaker, and retries stop once it opens")
    func test_retriesChargeBreaker() async throws {
        let sleeper = RecordingSleeper()
        let mock = MockHTTPClient().on("/x", .status(503))
        let client = ResilientHTTPClient(wrapping: mock,
                                         policy: RetryPolicy(maxAttempts: 3, breakerThreshold: 4, breakerCooldown: 30),
                                         time: TestTimeSource(), sleep: sleeper.sleep, jitter: { 1 })
        _ = try await client.data(for: req("/x"))   // three tries, three failures: still under the threshold
        #expect(mock.requestCount == 3)
        _ = try await client.data(for: req("/x"))   // the fourth failure opens it, so this request isn't retried
        #expect(mock.requestCount == 4)
        #expect(sleeper.count == 2)
        #expect(await client.breakerState(host: "api.example") == .open)
    }

    @Test("a 503 with Retry-After is a throttle (no retry); a bare 503 still retries")
    func test_503_retryAfter() async throws {
        let sleeper = RecordingSleeper()
        let mock = MockHTTPClient().on("/x", .status(503).with(headers: ["Retry-After": "10"]))
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
                                         time: TestTimeSource(), sleep: sleeper.sleep, jitter: { 1 })
        let (_, response) = try await client.data(for: req("/x"))
        #expect(response.statusCode == 503)
        #expect(mock.requestCount == 1)
        #expect(sleeper.delays.isEmpty)
        #expect(await client.breakerState(host: "api.example") == .open)
    }

    @Test("a POST's 429 holds the host like a read's (a scrobble, /recommend, den-edge's batch)")
    func test_429_postHoldsHost() async throws {
        let mock = MockHTTPClient().on("/recommend", .status(429).with(headers: ["Retry-After": "20"]))
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
                                         time: TestTimeSource(), sleep: { _ in }, jitter: { 1 })
        var post = req("/recommend")
        post.httpMethod = "POST"
        let (_, response) = try await client.data(for: post)
        #expect(response.statusCode == 429)
        #expect(await client.breakerState(host: "api.example") == .open)
        await #expect(throws: HTTPClientError.circuitOpen) { _ = try await client.data(for: post) }
        #expect(mock.requestCount == 1)
    }

    @Test("a 429 on a half-open trial doesn't wedge the breaker once its window passes")
    func test_429_onHalfOpenTrial() async throws {
        let clock = TestTimeSource()
        let breaker = CircuitBreaker(threshold: 1, cooldown: 10, time: clock)
        await breaker.recordFailure()                        // open
        clock.advance(by: 11)
        #expect(await breaker.allowRequest())                // the half-open trial
        await breaker.open(until: clock.now.addingTimeInterval(30))   // …which drew a 429
        #expect(await breaker.allowRequest() == false)
        clock.advance(by: 31)
        #expect(await breaker.allowRequest())                // a fresh trial, not stuck behind the old one
    }

    @Test("a success already in flight doesn't cut a Retry-After window short")
    func test_successDoesNotShortenHold() async {
        let clock = TestTimeSource()
        let breaker = CircuitBreaker(threshold: 5, cooldown: 10, time: clock)
        await breaker.open(until: clock.now.addingTimeInterval(60))
        await breaker.recordSuccess()
        #expect(await breaker.state == .open)
        await breaker.open(until: clock.now.addingTimeInterval(5))    // an earlier window never shrinks it
        clock.advance(by: 30)
        #expect(await breaker.state == .open)
    }

    @Test("retries 5xx then succeeds; records one backoff per retry")
    func test_retry_5xxThenSuccess() async throws {
        let sleeper = RecordingSleeper()
        let mock = MockHTTPClient().onSequence("/x", [.status(503), .status(503), .ok(okData())])
        let client = ResilientHTTPClient(
            wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
            time: TestTimeSource(), sleep: sleeper.sleep, jitter: { 1 })

        let (_, response) = try await client.data(for: req("/x"))
        #expect(response.statusCode == 200)
        #expect(mock.requestCount == 3)
        #expect(sleeper.count == 2)               // two retries
        #expect(await client.breakerState(host: "api.example") == .closed)
    }

    @Test("retries a transport error then succeeds")
    func test_retry_transportThenSuccess() async throws {
        let sleeper = RecordingSleeper()
        let mock = MockHTTPClient().onSequence("/x", [.failure(URLError(.timedOut)), .ok(okData())])
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
                                         time: TestTimeSource(), sleep: sleeper.sleep, jitter: { 0.5 })
        let (_, response) = try await client.data(for: req("/x"))
        #expect(response.statusCode == 200)
        #expect(mock.requestCount == 2)
    }

    @Test("a POST goes out once — a timed-out write may already have landed")
    func test_noRetry_post() async throws {
        let sleeper = RecordingSleeper()
        let mock = MockHTTPClient().onSequence("/x", [.failure(URLError(.timedOut)), .ok(okData())])
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
                                         time: TestTimeSource(), sleep: sleeper.sleep, jitter: { 0.5 })
        var post = req("/x")
        post.httpMethod = "POST"
        await #expect(throws: URLError.self) { try await client.data(for: post) }
        #expect(mock.requestCount == 1)
        #expect(sleeper.delays.isEmpty)
    }

    @Test("does not retry a non-retryable 404")
    func test_noRetry_404() async throws {
        let sleeper = RecordingSleeper()
        let mock = MockHTTPClient().on("/x", .status(404))
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
                                         time: TestTimeSource(), sleep: sleeper.sleep, jitter: { 1 })
        let (_, response) = try await client.data(for: req("/x"))
        #expect(response.statusCode == 404)
        #expect(mock.requestCount == 1)
        #expect(sleeper.delays.isEmpty)
    }

    @Test("exhausted retries return the last 5xx response")
    func test_exhausted_returnsLast() async throws {
        let sleeper = RecordingSleeper()
        let mock = MockHTTPClient().on("/x", .status(503))
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
                                         time: TestTimeSource(), sleep: sleeper.sleep, jitter: { 1 })
        let (_, response) = try await client.data(for: req("/x"))
        #expect(response.statusCode == 503)
        #expect(mock.requestCount == 3)
    }

    @Test("circuit opens after threshold failures, then fails fast")
    func test_circuit_opensAndFailsFast() async throws {
        let sleeper = RecordingSleeper()
        let mock = MockHTTPClient().on("/x", .status(503))
        let client = ResilientHTTPClient(
            wrapping: mock,
            policy: RetryPolicy(maxAttempts: 1, breakerThreshold: 2, breakerCooldown: 30),
            time: TestTimeSource(), sleep: sleeper.sleep, jitter: { 1 })

        _ = try await client.data(for: req("/x"))   // failure 1
        _ = try await client.data(for: req("/x"))   // failure 2 → opens
        #expect(await client.breakerState(host: "api.example") == .open)

        await #expect(throws: HTTPClientError.circuitOpen) {
            _ = try await client.data(for: req("/x"))
        }
        #expect(mock.requestCount == 2)              // 3rd never reached the inner client
    }

    @Test("a cancelled request is NOT a failure — never trips the breaker (Explore chip-skim regression)")
    func test_cancellation_doesNotTripBreaker() async throws {
        let sleeper = RecordingSleeper()
        // threshold=2: two *real* failures would open it; cancellations must never count toward that.
        let mock = MockHTTPClient().on("/x", .failure(URLError(.cancelled)))
        let client = ResilientHTTPClient(
            wrapping: mock,
            policy: RetryPolicy(maxAttempts: 1, breakerThreshold: 2, breakerCooldown: 30),
            time: TestTimeSource(), sleep: sleeper.sleep, jitter: { 1 })

        for _ in 0..<5 {
            await #expect(throws: URLError.self) { _ = try await client.data(for: req("/x")) }
        }
        #expect(await client.breakerState(host: "api.example") == .closed)   // 5 cancels in a row, breaker STILL closed
        #expect(mock.requestCount == 5)                    // each reached the inner (never fast-failed)
    }

    @Test("circuit half-opens after cooldown and closes on a success")
    func test_circuit_halfOpenRecovers() async throws {
        let clock = TestTimeSource()
        let sleeper = RecordingSleeper()
        let mock = MockHTTPClient().onSequence("/x", [.status(503), .status(503), .ok(okData())])
        let client = ResilientHTTPClient(
            wrapping: mock,
            policy: RetryPolicy(maxAttempts: 1, breakerThreshold: 2, breakerCooldown: 30),
            time: clock, sleep: sleeper.sleep, jitter: { 1 })

        _ = try await client.data(for: req("/x"))    // 503 → fail 1
        _ = try await client.data(for: req("/x"))    // 503 → fail 2 → open
        #expect(await client.breakerState(host: "api.example") == .open)

        clock.advance(by: 31)                          // past cooldown
        #expect(await client.breakerState(host: "api.example") == .halfOpen)

        let (_, response) = try await client.data(for: req("/x"))  // trial → 200 → closes
        #expect(response.statusCode == 200)
        #expect(await client.breakerState(host: "api.example") == .closed)
    }

    @Test("a failing host opens only ITS breaker — another host stays closed (dead-LAN-addon isolation)")
    func test_circuit_perHostIsolation() async throws {
        let mock = MockHTTPClient().on("/manifest", .status(503)).on("/x", .ok(okData()))
        let client = ResilientHTTPClient(
            wrapping: mock,
            policy: RetryPolicy(maxAttempts: 1, breakerThreshold: 2, breakerCooldown: 30),
            time: TestTimeSource(), sleep: { _ in }, jitter: { 1 })

        let addon = URLRequest(url: URL(string: "http://192.168.1.10/manifest")!)   // an unreachable LAN addon
        _ = try await client.data(for: addon)   // fail 1
        _ = try await client.data(for: addon)   // fail 2 → opens 192.168.1.10 only
        #expect(await client.breakerState(host: "192.168.1.10") == .open)
        #expect(await client.breakerState(host: "api.example") == .closed)   // TMDB's host untouched

        // A different host still goes through (NOT fast-failed with circuitOpen).
        let (_, response) = try await client.data(for: req("/x"))
        #expect(response.statusCode == 200)
    }

    @Test("applies the per-request timeout")
    func test_timeoutApplied() async throws {
        let mock = MockHTTPClient().on("/x", .ok(okData()))
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(timeout: 6),
                                         time: TestTimeSource(), sleep: { _ in }, jitter: { 0 })
        _ = try await client.data(for: req("/x"))
        #expect(mock.lastRequest?.timeoutInterval == 6)
    }

    @Test("a request den-edge may hold keeps its own longer timeout, and the marker never goes on the wire")
    func test_heldTimeout() async throws {
        let mock = MockHTTPClient().on("/x", .ok(okData()))
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(timeout: 6),
                                         time: TestTimeSource(), sleep: { _ in }, jitter: { 0 })
        var request = req("/x")
        request.allowHeldAnswer(timeout: 35)
        _ = try await client.data(for: request)
        #expect(mock.lastRequest?.timeoutInterval == 35)
        #expect(mock.lastRequest?.value(forHTTPHeaderField: URLRequest.heldTimeoutHeader) == nil)
    }

    @Test("send-once returns the first retryable response and strips its marker")
    func test_sendOnce() async throws {
        let mock = MockHTTPClient().onSequence("/x", [.status(503), .ok(okData())])
        let client = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
                                         time: TestTimeSource(), sleep: { _ in }, jitter: { 0 })
        var request = req("/x")
        request.sendOnce()
        let (_, response) = try await client.data(for: request)
        #expect(response.statusCode == 503)
        #expect(mock.requestCount == 1)
        #expect(mock.lastRequest?.value(forHTTPHeaderField: URLRequest.sendOnceHeader) == nil)
    }

    private func req(_ path: String) -> URLRequest {
        URLRequest(url: URL(string: "https://api.example\(path)")!)
    }
}
