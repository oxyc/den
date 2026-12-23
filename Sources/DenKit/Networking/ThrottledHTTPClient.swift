import Foundation

/// A fair async counting semaphore — bounds how many tasks run a section at once; excess tasks
/// suspend (FIFO) until a slot frees. Actor-safe by construction.
///
/// A queued waiter LEAVES the queue when its task is cancelled. It used to be unable to: the wait was a
/// non-throwing continuation with no cancellation handler, so a cancelled request stayed parked until a
/// slot was handed to it — up to the full 45s `.aggressive` timeout behind a host that accepts and never
/// answers. It also kept its place in line, so the slot went to a dead task that dropped it immediately,
/// delaying the live task behind it.
public actor AsyncSemaphore {
    private var available: Int
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    public init(value: Int) { available = max(1, value) }

    /// Throws `CancellationError` if cancelled while queued. A throw means NO slot was taken, so the
    /// caller must not release one.
    public func acquire() async throws {
        if available > 0 { available -= 1; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.abandon(id) }
        }
    }

    /// How many tasks are parked waiting for a slot.
    public var waiting: Int { waiters.count }

    private func abandon(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    public func release() {
        if waiters.isEmpty { available += 1 } else { waiters.removeFirst().continuation.resume() }
    }
}

/// Paces request STARTS so the request RATE stays under a ceiling — concurrency alone doesn't bound rate
/// (six fast cache-miss requests are a spike), which is what actually trips TMDB's throttling on a launch /
/// browse burst. Serializes the "next allowed start" instant; a request that arrives early sleeps until it.
/// Generic over its clock so a test can advance one; the app paces on `ContinuousClock`, which a wall-clock
/// change cannot move.
actor RequestPacer<C: Clock> where C.Duration == Duration {
    private let minInterval: Duration
    private let clock: C
    private var nextStart: C.Instant?

    init(minInterval: Duration, clock: C) {
        self.minInterval = minInterval
        self.clock = clock
    }

    init(minInterval: Duration) where C == ContinuousClock {
        self.init(minInterval: minInterval, clock: ContinuousClock())
    }

    /// Throws if cancelled while waiting for its slot, and gives that slot back.
    ///
    /// A reservation is made before the sleep, so an abandoned request used to leave a permanent gap in
    /// the schedule that the next REAL request paid for. On tvOS that is not a rare case — a focus change
    /// cancels continuously — and the debt had no bound: measured at ~4s after 100 cancelled requests, all
    /// of it landing on whichever request came next, which on this path is the viewer pressing Play.
    func pace() async throws {
        let now = clock.now
        let start = nextStart.map { Swift.max(now, $0) } ?? now
        nextStart = start.advanced(by: minInterval)
        guard start > now else { return }
        do {
            try await clock.sleep(until: start, tolerance: nil)
        } catch {
            // Nothing was sent, so the interval this request reserved is free again. Hand it back by
            // pulling the schedule forward, never earlier than now.
            if let reserved = nextStart {
                nextStart = Swift.max(clock.now, reserved.advanced(by: .zero - minInterval))
            }
            throw error
        }
    }
}

/// A per-host gate + pacer, so a slow/hanging host holds only ITS OWN slots. One shared client
/// (`cachedHTTP`) fronts TMDB, OMDb, and DoesTheDogDie; a single global gate let a slow OMDb/DTDD request
/// (held for the full retry+backoff window, ~20s) starve every healthy TMDB request behind it — the same
/// one-bad-host contamination the per-host circuit breaker fixed, one layer up.
actor HostThrottles {
    private let maxConcurrent: Int
    private let minInterval: Duration?
    private var throttles: [String: (gate: AsyncSemaphore, pacer: RequestPacer<ContinuousClock>?)] = [:]

    init(maxConcurrent: Int, minInterval: Duration?) {
        self.maxConcurrent = maxConcurrent
        self.minInterval = minInterval
    }

    func throttle(for host: String) -> (gate: AsyncSemaphore, pacer: RequestPacer<ContinuousClock>?) {
        if let existing = throttles[host] { return existing }
        let created = (AsyncSemaphore(value: maxConcurrent), minInterval.map { RequestPacer(minInterval: $0) })
        throttles[host] = created
        return created
    }
}

/// Wraps any `HTTPClient` to cap **concurrent** requests AND their **rate** (CC-05 follow-up), **per host**.
/// The browse/home screens fan out a request per genre row, and detail fetches detail+credits+recos+… in
/// parallel; with no cap a burst trips TMDB's throttling (429). Bounding concurrency + spacing starts keeps
/// the burst under TMDB's limit. Keyed by host so an unrelated slow host (OMDb/DTDD) can't consume TMDB's
/// slots. Compose it BELOW the cache (so cache hits aren't throttled) and above the resilient/transport layers.
public final class ThrottledHTTPClient: HTTPClient {
    private let inner: any HTTPClient
    private let hosts: HostThrottles
    private let unpaced: @Sendable (URL) -> Bool

    /// `unpaced` requests keep the concurrency cap but skip the spacing: Den's own services answer from their caches
    /// and limit their own upstream calls, so spacing them only queued a screen's requests behind each other (Home's
    /// 262 catalogs paid 40 ms each, and a title page waited behind them).
    public init(wrapping inner: any HTTPClient, maxConcurrent: Int, minInterval: Duration? = nil,
                unpaced: @escaping @Sendable (URL) -> Bool = { _ in false }) {
        self.inner = inner
        self.hosts = HostThrottles(maxConcurrent: maxConcurrent, minInterval: minInterval)
        self.unpaced = unpaced
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await gated(request) { try await self.inner.data(for: request) }
    }

    public func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        try await gated(request) { try await self.inner.boundedData(for: request, maxBytes: maxBytes) }
    }

    /// Hold a slot on the request's HOST for the duration of `work`, releasing it on success or throw.
    /// A throw from `acquire` means no slot was taken, so it is deliberately outside the do/catch.
    private func gated(_ request: URLRequest,
                       _ work: () async throws -> (Data, HTTPURLResponse)) async throws -> (Data, HTTPURLResponse) {
        let (gate, pacer) = await hosts.throttle(for: Self.hostKey(request.url))
        let paced = request.url.map { !unpaced($0) } ?? true
        try await gate.acquire()
        do {
            // Space starts so a burst can't exceed the rate ceiling, not just the slot count.
            if paced { try await pacer?.pace() }
            let result = try await work()
            await gate.release()
            return result
        } catch {
            await gate.release()
            throw error
        }
    }

    /// The throttle key: host AND port. Host alone collapsed every self-hosted addon into one throttle,
    /// because they share a LAN box and differ only by port (scout :8080, atlas :8081, subtitles :8093).
    /// That is precisely the one-bad-host contamination this class exists to prevent — a slow atlas
    /// catalog fetch was holding slots the Play path needed.
    static func hostKey(_ url: URL?) -> String {
        guard let url, let host = url.host else { return "" }
        guard let port = url.port else { return host }
        return "\(host):\(port)"
    }
}
