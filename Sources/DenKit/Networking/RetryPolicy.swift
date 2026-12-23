import Foundation

/// Per-dependency networking policy (CC-05): timeout,
/// bounded retries, exponential backoff with jitter, circuit-breaker thresholds.
/// Pure, table-tested with a `TestClock` — no real `Task.sleep` in the logic.
public struct RetryPolicy: Sendable {
    public var maxAttempts: Int
    public var timeout: TimeInterval
    public var baseDelay: Duration
    public var maxDelay: Duration
    public var multiplier: Double
    /// Jitter fraction 0…1: that share of each delay is randomized (full=1).
    public var jitter: Double
    public var breakerThreshold: Int
    public var breakerCooldown: TimeInterval

    public init(
        maxAttempts: Int = 3, timeout: TimeInterval = 8,
        baseDelay: Duration = .milliseconds(200), maxDelay: Duration = .seconds(5),
        multiplier: Double = 2, jitter: Double = 0.5,
        breakerThreshold: Int = 5, breakerCooldown: TimeInterval = 30
    ) {
        self.maxAttempts = maxAttempts
        self.timeout = timeout
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.multiplier = multiplier
        self.jitter = jitter
        self.breakerThreshold = breakerThreshold
        self.breakerCooldown = breakerCooldown
    }

    /// TMDB/OMDb-grade defaults. Short breaker cooldown (6s, not 30s): TMDB recovers in well under a
    /// second, so a brief blip shouldn't fail every request for half a minute — fail fast, then re-probe soon.
    public static let `default` = RetryPolicy(breakerThreshold: 6, breakerCooldown: 6)
    /// Addon `/stream` — fail fast, but never faster than the addon's own budget.
    ///
    /// This was 6s, and den-scout gives each upstream indexer 8s (`SCRAPE_TIMEOUT_MS`) before
    /// giving up on it. So whenever an indexer was slow, Den abandoned the request first, retried,
    /// abandoned again, and reported the addon unreachable — while the addon was healthy and about to
    /// answer `200 {"streams":[]}` with an `X-Den-Degraded` header explaining itself. A timeout under
    /// the addon's own means Den can never see a considered answer, only its own impatience.
    ///
    /// den-scout's worst case is the sum of two budgets, not one: it waits for every indexer (8s, since
    /// `scrapeAll` gathers rather than races) and THEN probes the top releases' containers inside the same
    /// request (12s). ~20s cold. It caches both, so only the first ask for a title is slow — but that first
    /// ask is exactly the one a viewer makes when they press play.
    ///
    /// A host that is simply down still fails at once (refused, not timed out), and the per-host breaker
    /// stops asking after 3 failures — so the pathological "accepts, then hangs" case is bounded by the
    /// breaker rather than by this number.
    /// ONE attempt, not two: a retry helps a flaky server, and this one is slow by design — asking again
    /// just doubles the wait and re-runs work the addon is already doing. Measured on device: scout began
    /// scraping at 21:31:37 and had not answered 20s later, so two 10s attempts bought nothing but a
    /// second identical request.
    public static let aggressive = RetryPolicy(
        maxAttempts: 1, timeout: 45, baseDelay: .milliseconds(120), maxDelay: .seconds(2),
        breakerThreshold: 3, breakerCooldown: 20)

    /// Backoff for `attempt` (1-based), given a jitter sample in [0,1].
    /// `delay = capped * (1 - jitter) + capped * jitter * sample`, capped at `maxDelay`.
    public func delay(forAttempt attempt: Int, jitterSample: Double) -> Duration {
        let exponent = max(0, attempt - 1)
        let rawSeconds = baseDelay.seconds * pow(multiplier, Double(exponent))
        let capped = min(rawSeconds, maxDelay.seconds)
        let clampedSample = Swift.max(0, Swift.min(1, jitterSample))
        let jittered = capped * (1 - jitter) + capped * jitter * clampedSample
        return .seconds(jittered)
    }

    /// Whether an HTTP status warrants a retry (5xx is transient). A 429 is not: the server is saying
    /// "you are asking too often", and asking again within a second is exactly the wrong answer — see
    /// `throttledUntil(for:now:)`.
    public func isRetryable(status: Int) -> Bool {
        (500...599).contains(status)
    }

    /// How long a host stays closed after a 429 that doesn't say. Short: without `Retry-After` there's no
    /// telling how long the limit lasts, and a rate limit usually clears in seconds.
    public static let defaultThrottle: TimeInterval = 30
    /// The longest wait a server may ask for. An hour covers a debrid's hourly add budget; beyond that a
    /// broken or hostile header ("come back in a week") would leave a source dark until the app restarts.
    public static let maxRetryAfter: TimeInterval = 3600
    /// The longest a server's window closes a whole HOST for every request. Far shorter than
    /// `maxRetryAfter`: a long window usually names one budget (scout's hourly debrid adds), and holding the
    /// host for all of it would take the addon's other routes down with it. Past this the host gets one
    /// request at a time again, and a still-throttled answer closes it for another round — one request per
    /// round is not hammering. The caller that owns the budget (the outbox, the readiness poll) still waits
    /// out the full window.
    public static let maxHostHold: TimeInterval = 120

    /// How long `response` asks the client to wait, in seconds from `now`, capped at `maxRetryAfter` and never
    /// negative; nil when it says nothing. Read in order of precedence:
    /// - `Retry-After` (delta-seconds or HTTP-date);
    /// - an exhausted rate-limit quota (`quotaResetDelay`).
    public static func retryAfter(for response: HTTPURLResponse, now: Date) -> TimeInterval? {
        let wait = response.value(forHTTPHeaderField: "Retry-After").flatMap { retryAfterDelay($0, now: now) }
            ?? quotaResetDelay(for: response, now: now)
        return wait.map { Swift.min(Swift.max(0, $0), maxRetryAfter) }
    }

    /// When `response` asks the client to back off, the moment it may ask again; nil otherwise.
    /// - a **429** always throttles — for its `retryAfter`, or `defaultThrottle` when it has none;
    /// - a **503 with a parseable `Retry-After`** throttles for that long (a planned outage or an overloaded
    ///   server announcing when to return); a bare 503 stays an ordinary retryable 5xx.
    /// The wait is capped at `maxRetryAfter`; a date already in the past means "now".
    public func throttledUntil(for response: HTTPURLResponse, now: Date) -> Date? {
        let wait: TimeInterval
        switch response.statusCode {
        case 429: wait = Self.retryAfter(for: response, now: now) ?? Self.defaultThrottle
        case 503:
            guard let retryAfter = response.value(forHTTPHeaderField: "Retry-After")
                .flatMap({ Self.retryAfterDelay($0, now: now) }) else { return nil }
            wait = Swift.min(Swift.max(0, retryAfter), Self.maxRetryAfter)
        default: return nil
        }
        return now.addingTimeInterval(wait)
    }

    /// Seconds until a rate-limit quota the response reports as used up resets; nil when the response
    /// reports none, or has quota left. Lets a client stop BEFORE the request that would draw a 429.
    ///
    /// Reads the IETF draft's structured `RateLimit: "policy";r=0;t=30` (r = remaining, t = seconds to
    /// reset), its earlier `RateLimit: limit=10, remaining=0, reset=30` form, and the separate
    /// `RateLimit-Remaining`/`RateLimit-Reset` and legacy `X-RateLimit-Remaining`/`X-RateLimit-Reset`
    /// pairs. A legacy reset past 1e9 is a Unix time (GitHub's form), not a delay.
    public static func quotaResetDelay(for response: HTTPURLResponse, now: Date) -> TimeInterval? {
        if let field = response.value(forHTTPHeaderField: "RateLimit") {
            var pairs: [String: String] = [:]
            for item in field.split(separator: ",") {
                var params: [String: String] = [:]
                for param in item.split(separator: ";") {
                    let parts = param.split(separator: "=", maxSplits: 1)
                        .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                    guard parts.count == 2 else { continue }
                    params[parts[0]] = parts[1]
                    pairs[parts[0]] = parts[1]
                }
                if params["r"] == "0", let reset = params["t"].flatMap(TimeInterval.init) { return reset }
            }
            if pairs["remaining"] == "0", let reset = pairs["reset"].flatMap(TimeInterval.init) { return reset }
        }
        for prefix in ["RateLimit-", "X-RateLimit-"] {
            guard response.value(forHTTPHeaderField: prefix + "Remaining")?
                    .trimmingCharacters(in: .whitespaces) == "0",
                  let reset = response.value(forHTTPHeaderField: prefix + "Reset")
                    .flatMap({ TimeInterval($0.trimmingCharacters(in: .whitespaces)) }) else { continue }
            return reset > 1_000_000_000 ? reset - now.timeIntervalSince1970 : reset
        }
        return nil
    }

    /// Parse a `Retry-After` value (RFC 9110 §10.2.3) into seconds from `now`: either delta-seconds
    /// (`120`) or an HTTP-date (`Wed, 21 Oct 2015 07:28:00 GMT`, plus the two obsolete date forms a
    /// server may still send). nil when it's neither. A past date is a negative delay; callers clamp.
    public static func retryAfterDelay(_ value: String, now: Date) -> TimeInterval? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty, trimmed.allSatisfy(\.isASCIIDigit) {
            return TimeInterval(trimmed)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date.timeIntervalSince(now) }
        }
        return nil
    }
}

private extension Character {
    /// `0`–`9` only — `isNumber` would also accept other scripts' digits and fractions, which
    /// `TimeInterval(_:)` then either rejects or reads differently.
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}

extension Duration {
    /// Seconds as a `Double` (components are (seconds, attoseconds)).
    var seconds: Double {
        let (s, attos) = components
        return Double(s) + Double(attos) / 1e18
    }
}
