import Foundation

/// Per-dependency circuit breaker (CC-05). After `threshold` consecutive failures
/// the circuit **opens** (fail fast for `cooldown`), then **half-opens** to allow a
/// single trial; a success closes it, a failure re-opens it. An `actor` (the
/// "breakers are actors" rule), timed via the injected `TimeSource`.
///
/// The server can also close it directly — `open(until:)`, for a 429 / `Retry-After` — which holds it open
/// for exactly that window regardless of the failure count.
public actor CircuitBreaker {
    public enum State: Equatable, Sendable { case closed, open, halfOpen }

    private let threshold: Int
    private let cooldown: TimeInterval
    private let time: any TimeSource

    private var consecutiveFailures = 0
    private var openedAt: Date?
    private var trialInFlight = false
    /// A window the server asked for (`Retry-After`). Kept apart from the failure-driven `openedAt`: it
    /// isn't evidence the host is down, so it needs no half-open probe afterwards, and a success that was
    /// already in flight when it landed must not cut it short.
    private var heldUntil: Date?

    public init(threshold: Int, cooldown: TimeInterval, time: any TimeSource) {
        self.threshold = threshold
        self.cooldown = cooldown
        self.time = time
    }

    public var state: State {
        if let heldUntil, time.now < heldUntil { return .open }
        return failureState
    }

    /// The state the failure count alone gives, ignoring any server-requested window.
    private var failureState: State {
        guard let openedAt else { return .closed }
        return time.now.timeIntervalSince(openedAt) >= cooldown ? .halfOpen : .open
    }

    /// Fail fast until `date` — the host told us when to come back. A later window wins over an earlier
    /// one, never the reverse. Releases the half-open trial gate too: the trial that drew the 429 got its
    /// answer, and a gate left set would keep the breaker from ever probing again once the window passes.
    public func open(until date: Date) {
        heldUntil = Swift.max(heldUntil ?? date, date)
        trialInFlight = false
    }

    /// May a request proceed now? (Opens the half-open trial gate.) `honouringHold: false` looks past a
    /// server-requested window, for a request whose protocol paces itself (an OAuth device-code poll).
    public func allowRequest(honouringHold: Bool = true) -> Bool {
        switch honouringHold ? state : failureState {
        case .closed:
            return true
        case .open:
            return false
        case .halfOpen:
            // Allow exactly one trial through.
            if trialInFlight { return false }
            trialInFlight = true
            return true
        }
    }

    public func recordSuccess() {
        consecutiveFailures = 0
        openedAt = nil
        trialInFlight = false
    }

    public func recordFailure() {
        trialInFlight = false
        consecutiveFailures += 1
        if consecutiveFailures >= threshold {
            openedAt = time.now
        }
    }

    /// A half-open trial was abandoned (the caller cancelled it) before it completed. Release the trial gate
    /// WITHOUT counting a failure — otherwise a cancelled probe (e.g. a view re-firing + cancelling its load)
    /// leaves `trialInFlight` stuck true and the breaker can never probe again: wedged open forever.
    public func recordTrialAbandoned() { trialInFlight = false }
}

/// One `CircuitBreaker` **per host**, so a flaky dependency (e.g. an unreachable LAN addon at
/// `http://192.168.x.x`) opens the circuit only for ITS host — not for every other host that shares the
/// same `ResilientHTTPClient` (TMDB, OMDb, the other addons). A single global breaker meant one dead LAN
/// plugin failed *all* networking with `circuitOpen` until the cooldown. Keyed by host AND port
/// (`ThrottledHTTPClient.hostKey`): the self-hosted addons share one LAN address and differ only by port, so a
/// throttled atlas must not close scout.
///
/// One pool can back several `ResilientHTTPClient`s. Clients that reach the same services should share it:
/// otherwise each keeps its own idea of whether a host is throttled or down, and a 429 one of them was told
/// about never stops the others.
public actor HostCircuitBreakers {
    private let threshold: Int
    private let cooldown: TimeInterval
    private let time: any TimeSource
    private var breakers: [String: CircuitBreaker] = [:]

    public init(threshold: Int, cooldown: TimeInterval, time: any TimeSource) {
        self.threshold = threshold
        self.cooldown = cooldown
        self.time = time
    }

    /// A pool with `policy`'s breaker thresholds, for sharing across the clients built on that policy.
    public init(policy: RetryPolicy, time: any TimeSource = SystemTimeSource()) {
        self.init(threshold: policy.breakerThreshold, cooldown: policy.breakerCooldown, time: time)
    }

    private func breaker(for host: String) -> CircuitBreaker {
        if let existing = breakers[host] { return existing }
        let created = CircuitBreaker(threshold: threshold, cooldown: cooldown, time: time)
        breakers[host] = created
        return created
    }

    public func allowRequest(host: String, honouringHold: Bool = true) async -> Bool {
        await breaker(for: host).allowRequest(honouringHold: honouringHold)
    }
    public func recordSuccess(host: String) async { await breaker(for: host).recordSuccess() }
    public func recordFailure(host: String) async { await breaker(for: host).recordFailure() }
    public func open(host: String, until date: Date) async { await breaker(for: host).open(until: date) }
    public func recordTrialAbandoned(host: String) async { await breaker(for: host).recordTrialAbandoned() }
    public func state(host: String) async -> CircuitBreaker.State { await breaker(for: host).state }
}
