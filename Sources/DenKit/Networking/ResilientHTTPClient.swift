import Foundation

/// Wraps any `HTTPClient` with the resilience policy (CC-05): per-request timeout,
/// bounded retries with exponential backoff + jitter on transient failures
/// (transport errors, 5xx), and a circuit breaker that fails fast when a
/// dependency is down. Drop-in: it *is* an `HTTPClient`, so clients are unchanged.
///
/// A rate limit (429, or a 503 carrying `Retry-After`) is NOT retried: it is returned at once and the
/// host's breaker is held open for the window the server named (at most `RetryPolicy.maxHostHold`), so every
/// other request to that host fails fast with `circuitOpen` instead of adding to the pile that tripped the
/// limit. A response reporting its rate-limit quota used up holds the host the same way, before any 429.
///
/// Deterministic under test — inject the sleeper, the jitter sample, and the clock.
public final class ResilientHTTPClient: HTTPClient {
    private let inner: any HTTPClient
    private let policy: RetryPolicy
    private let breakers: HostCircuitBreakers
    private let time: any TimeSource
    private let sleep: @Sendable (Duration) async throws -> Void
    private let jitter: @Sendable () -> Double

    /// - Parameter breakers: the per-host breaker pool. Pass one shared pool to every client that reaches the
    ///   same services, so they agree on which hosts are throttled or down; nil gives this client its own.
    public init(
        wrapping inner: any HTTPClient,
        policy: RetryPolicy = .default,
        breakers: HostCircuitBreakers? = nil,
        time: any TimeSource = SystemTimeSource(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }
    ) {
        self.inner = inner
        self.policy = policy
        self.breakers = breakers ?? HostCircuitBreakers(policy: policy, time: time)
        self.time = time
        self.sleep = sleep
        self.jitter = jitter
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await resilient(request) { try await self.inner.data(for: $0) }
    }

    public func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        try await resilient(request) { try await self.inner.boundedData(for: $0, maxBytes: maxBytes) }
    }

    /// Forward straight to the inner client so its streaming + `Range`-resume `download` is used (the default
    /// extension would instead buffer via `boundedData`). Resume itself provides the retry resilience here —
    /// the large-blob caller loops — so this deliberately bypasses the breaker/backoff wrapper.
    public func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int {
        try await inner.download(request, to: fileURL, maxBytes: maxBytes)
    }

    /// Current breaker state for a host — `host` or `host:port`, as `ThrottledHTTPClient.hostKey` spells it
    /// (for diagnostics / tests).
    public func breakerState(host: String) async -> CircuitBreaker.State { await breakers.state(host: host) }

    private func resilient(
        _ original: URLRequest,
        _ fetch: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) async throws -> (Data, HTTPURLResponse) {
        // Per host AND port: a down dependency (a dead LAN addon) opens the circuit only for itself, so it can't
        // fail TMDB, or the addon on the next port of the same box, with `circuitOpen`.
        let host = ThrottledHTTPClient.hostKey(original.url)
        // A request whose 429 is part of its protocol neither honours nor sets a host hold — see
        // `markRateLimitAsAnswer`. The marker is ours, so it never goes on the wire.
        let paced = original.rateLimitIsAnswer
        let oneAttempt = original.sendsOnce
        var request = original
        request.setValue(nil, forHTTPHeaderField: URLRequest.rateLimitAnswerHeader)
        request.setValue(nil, forHTTPHeaderField: URLRequest.heldTimeoutHeader)
        request.setValue(nil, forHTTPHeaderField: URLRequest.sendOnceHeader)
        guard await breakers.allowRequest(host: host, honouringHold: !paced) else { throw HTTPClientError.circuitOpen }
        do {
            let configuration = (timeout: original.heldTimeout ?? policy.timeout, oneAttempt: oneAttempt)
            let (data, response) = try await attempt(request, configuration: configuration,
                                                     host: host, honouringHold: !paced, fetch)
            if let until = policy.throttledUntil(for: response, now: time.now) {
                // Neither a success nor a failure: the host is up and has said when to come back. Reads and
                // writes alike: a write that drew a 429 (a scrobble, `/recommend`, den-edge's batch) is as much
                // evidence of the limit as a read, and the next write would draw another.
                if paced { await breakers.recordTrialAbandoned(host: host) } else { await hold(host, until: until) }
            } else if !policy.isRetryable(status: response.statusCode) {
                await breakers.recordSuccess(host: host)
                if !paced, let reset = RetryPolicy.quotaResetDelay(for: response, now: time.now), reset > 0 {
                    await hold(host, until: time.now.addingTimeInterval(reset))
                }
            }
            // An exhausted 5xx is already on the breaker: `attempt` records each failed try.
            return (data, response)
        } catch let error where error.isCancellation {
            // The caller gave up (e.g. you skimmed to the next Explore chip, cancelling its request).
            // That is NOT a dependency failure — never record it against the breaker, or a few cancels in a
            // row trip it open and the chip you land on fails with "Couldn't reach TMDB" on a healthy network.
            // But DO release the half-open trial gate: if this request was the breaker's single probe, a
            // cancel would otherwise wedge it open forever (why every request kept failing circuitOpen).
            await breakers.recordTrialAbandoned(host: host)
            throw error
        }
    }

    /// Close `host` until `until`, but never for longer than `RetryPolicy.maxHostHold`.
    private func hold(_ host: String, until: Date) async {
        await breakers.open(host: host, until: Swift.min(until, time.now.addingTimeInterval(RetryPolicy.maxHostHold)))
    }

    /// Methods safe to send twice. A POST whose response timed out may already have been applied — a tracker
    /// scrobble, a history write — so re-sending it duplicates the write. Those go out once, and the
    /// durable `PushOutbox` owns redelivery.
    private static let idempotentMethods: Set<String> = ["GET", "HEAD", "OPTIONS", "PUT", "DELETE"]

    private static func isIdempotent(_ request: URLRequest) -> Bool {
        idempotentMethods.contains(request.httpMethod?.uppercased() ?? "GET")
    }

    /// Send `request`, retrying a transient failure. Every failed try is recorded on the breaker, not only the
    /// last: six concurrent requests each retrying a failing host three times sent eighteen before the breaker
    /// heard of one. And a retry only goes out while the breaker still allows it, so once it opens — on this
    /// request's failures or a concurrent one's — the retries stop with it.
    private func attempt(
        _ request: URLRequest, configuration: (timeout: TimeInterval, oneAttempt: Bool),
        host: String, honouringHold: Bool,
        _ fetch: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    ) async throws -> (Data, HTTPURLResponse) {
        let attempts = Self.isIdempotent(request) && !configuration.oneAttempt ? policy.maxAttempts : 1
        for attempt in 1...attempts {
            var timed = request
            timed.timeoutInterval = configuration.timeout
            do {
                let (data, response) = try await fetch(timed)
                // A throttled response goes straight back; re-sending it inside the window is the one thing
                // the server asked us not to do.
                guard policy.isRetryable(status: response.statusCode),
                      policy.throttledUntil(for: response, now: time.now) == nil else { return (data, response) }
                await breakers.recordFailure(host: host)
                guard attempt < attempts,
                      await breakers.allowRequest(host: host, honouringHold: honouringHold) else { return (data, response) }
                try await backoff(attempt)
            } catch let error where error.isCancellation {
                throw error                     // don't retry/backoff a cancellation
            } catch {
                await breakers.recordFailure(host: host)
                guard attempt < attempts,
                      await breakers.allowRequest(host: host, honouringHold: honouringHold) else { throw error }
                try await backoff(attempt)
            }
        }
        throw HTTPClientError.nonHTTPResponse   // unreachable: the last attempt always returns or throws
    }

    private func backoff(_ attempt: Int) async throws {
        try await sleep(policy.delay(forAttempt: attempt, jitterSample: jitter()))
    }
}

public extension URLRequest {
    /// The marker's header name. `ResilientHTTPClient` strips it before sending.
    static let rateLimitAnswerHeader = "X-Den-Rate-Limit-Is-Answer"

    /// Mark a request whose protocol answers 429 as a normal step rather than as a limit on the host — an OAuth
    /// device-code poll, where 429 means "slow_down" (RFC 8628). The poll paces itself by that answer, and
    /// holding the host would turn the next poll into `circuitOpen` and fail the sign-in. A marked request's
    /// 429 closes nothing, and a hold set by other requests doesn't stop it.
    mutating func markRateLimitAsAnswer() { setValue("1", forHTTPHeaderField: Self.rateLimitAnswerHeader) }

    /// Whether `markRateLimitAsAnswer` was called.
    var rateLimitIsAnswer: Bool { value(forHTTPHeaderField: Self.rateLimitAnswerHeader) != nil }

    /// The marker's header name for `allowHeldAnswer`. `ResilientHTTPClient` strips it before sending.
    static let heldTimeoutHeader = "X-Den-Held-Timeout"

    /// Internal marker for a GET whose response itself is protocol data and must reach its caller without
    /// automatic retries. Useful for expensive, user-triggered work where replaying a 5xx can repeat the
    /// whole operation. Like the other request markers, `ResilientHTTPClient` removes it before transport.
    static let sendOnceHeader = "X-Den-Send-Once"

    /// Ask `ResilientHTTPClient` to make at most one transport attempt.
    mutating func sendOnce() { setValue("1", forHTTPHeaderField: Self.sendOnceHeader) }

    /// Whether `sendOnce()` was called.
    var sendsOnce: Bool { value(forHTTPHeaderField: Self.sendOnceHeader) != nil }

    /// Mark a request the server may hold before answering (den-edge's `?wait=`): it gets `timeout` seconds instead
    /// of the policy's, which is far shorter than any hold.
    mutating func allowHeldAnswer(timeout: TimeInterval) {
        setValue(String(timeout), forHTTPHeaderField: Self.heldTimeoutHeader)
    }

    /// The timeout `allowHeldAnswer` set.
    var heldTimeout: TimeInterval? { value(forHTTPHeaderField: Self.heldTimeoutHeader).flatMap(TimeInterval.init) }
}

private extension Error {
    /// A request the caller abandoned — a Swift `CancellationError` or a URLSession `.cancelled` — NOT a
    /// dependency failure. Excluded from breaker accounting + retries so transient UI cancellations
    /// (e.g. skimming the Explore chip rail) can't trip the circuit open.
    var isCancellation: Bool {
        self is CancellationError || (self as? URLError)?.code == .cancelled
    }
}
