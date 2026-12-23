import Foundation

/// **Field-diagnosis sink.** Ships redacted log lines to a collector on the local network, so a failure on
/// the Apple TV can be read as it happens instead of reconstructed afterwards from what the screen did. Off
/// unless a collector is configured (`DenRemoteLogHost` from a personal build's Secrets.xcconfig, or the
/// `den.remoteLogURL` default); nothing is sent otherwise.
///
/// Deliberately minimal and deliberately not a product feature:
/// - Only ever sends what already passed the `Redactor` — this sits behind `DenLog`, like every other sink.
/// - LAN/plaintext is allowed on purpose (`NSAllowsLocalNetworking` already covers the addons). The
///   collector is the deploy kit's `deploy/log-collector.py` service, or the same script in a terminal.
/// - Fire-and-forget with a hard cap on the queue: diagnosis must never slow playback down, and a collector
///   that goes away must never grow memory without bound. Dropped lines are counted and reported, because a
///   log with a silent gap in it is worse than one that admits the gap.
/// - A collector that is down or refusing is asked less and less often (see `backoff`), not once a second plus
///   once per warning; the batch it didn't take waits at the head of the queue, within the same cap.
public final class RemoteLogSink: LogSink, @unchecked Sendable {
    /// The collectors in order of preference: the one on the LAN, then den-edge's `/device-log`, which hands the
    /// same batch to it from anywhere. A post that gets no answer at all moves to the next one.
    private let endpoints: [URL]
    private var active = 0
    /// The collector's `LOG_TOKEN`, sent as a bearer token; nil = sent without one.
    private let token: String?
    private let session: URLSession
    private let queue = DispatchQueue(label: "fi.oxy.den.remotelog")
    private var pending: [String] = []
    private var dropped = 0
    private var flushing = false
    /// Whether a one-shot flush is due. Armed only while lines wait, so an idle sink costs no wakeups.
    private var flushArmed = false
    /// Posts that failed in a row, and the moment the next may go out. Both clear on the first success.
    private var failures = 0
    private var backoffUntil: Date?
    private let jitter: @Sendable () -> Double
    private let time: any TimeSource
    private let sleep: @Sendable (Duration) async throws -> Void
    /// Batched rather than one request per line: a stall produces a burst, and a request each would put the
    /// diagnosis in the way of the thing being diagnosed.
    private static let flushInterval: TimeInterval = 1.0
    private static let maxPending = 500
    private static let baseBackoff: TimeInterval = 2
    private static let maxBackoff: TimeInterval = 300

    /// - Parameter jitter: a sample in [0, 1] spreading each backoff; injectable so tests can pin it.
    /// - Parameters time, sleep: the clock the backoff is measured on and the wait before each flush; injectable so
    ///   tests advance them instead of waiting out the 1 s tick and the backoff.
    public init?(endpoint: URL?, fallbacks: [URL] = [], token: String? = nil, session: URLSession = .shared,
                 jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
                 time: any TimeSource = SystemTimeSource(),
                 sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        guard let endpoint else { return nil }
        self.endpoints = [endpoint] + fallbacks
        self.token = token
        self.session = session
        self.jitter = jitter
        self.time = time
        self.sleep = sleep
    }

    /// Seconds to wait after `failures` failed posts in a row: doubling from `baseBackoff` up to `maxBackoff`,
    /// the upper half of each step randomized by `jitterSample`, and never shorter than the collector's own
    /// `Retry-After`.
    static func backoff(failures: Int, retryAfter: TimeInterval?, jitterSample: Double) -> TimeInterval {
        let step = Swift.min(baseBackoff * pow(2, Double(Swift.max(0, failures - 1))), maxBackoff)
        let jittered = step * (0.5 + 0.5 * Swift.min(1, Swift.max(0, jitterSample)))
        return Swift.max(jittered, retryAfter ?? 0)
    }

    public func write(_ event: LogEvent) {
        guard event.isSafeForSink else { return }
        let line = "\(Self.stamp.string(from: event.time)) [\(event.level)] \(event.category.rawValue): \(event.message)"
        // A warning or error goes out now rather than on the next tick: it is the line most worth reading,
        // and the one most likely to be followed by a crash that takes the pending batch down with it.
        let urgent = event.level >= .warning
        queue.async {
            guard self.pending.count < Self.maxPending else { self.dropped += 1; return }
            self.pending.append(line)
            if urgent { self.flush() }
            self.armFlush()
        }
    }

    /// Whether a flush is due — for tests; reads on the sink's queue.
    var isFlushArmed: Bool { queue.sync { flushArmed } }

    /// Whether a post is in flight — for tests; reads on the sink's queue.
    var isPosting: Bool { queue.sync { flushing } }

    /// Schedule one flush if lines wait and none is due: after `flushInterval`, or once a backoff ends. A post
    /// in flight re-arms from `settle` instead, since its batch may come back.
    private func armFlush() {
        guard !flushArmed, !flushing, !pending.isEmpty else { return }
        flushArmed = true
        let wait = Swift.max(Self.flushInterval, backoffUntil.map { $0.timeIntervalSince(time.now) } ?? 0)
        let sleep = self.sleep
        Task { [weak self] in
            try? await sleep(.seconds(wait))
            guard let self else { return }
            self.queue.async {
                self.flushArmed = false
                self.flush()
                self.armFlush()
            }
        }
    }

    private func flush() {
        guard !flushing, !pending.isEmpty else { return }
        if let backoffUntil, time.now < backoffUntil { return }
        var lines = pending
        if dropped > 0 {
            lines.append("… \(dropped) line(s) dropped (collector unreachable or too slow)")
            dropped = 0
        }
        // Frozen before it is captured: the completion handler runs on another thread, and a `var` crossing
        // that boundary is a race the compiler now refuses to let pass unremarked.
        let batch = lines
        pending.removeAll(keepingCapacity: true)
        flushing = true
        var request = URLRequest(url: endpoints[active])
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = Data(batch.joined(separator: "\n").utf8)
        session.dataTask(with: request) { [weak self] _, response, _ in
            guard let self else { return }
            // Bound once rather than re-reading `self?` inside the nested dispatch: settle() must run to put
            // the batch back, so it cannot be left to whether self is still alive a second time.
            let http = response as? HTTPURLResponse
            self.queue.async { self.settle(batch, response: http) }
        }.resume()
    }

    /// A 2xx clears the backoff. Anything else — no answer, a 5xx, a 429 — waits longer before the next post
    /// and puts the batch back at the head of the queue; lines past the cap are counted as dropped. A 4xx
    /// refusing the batch itself (a bad token, a body too large) would be refused again, so that batch is
    /// dropped and counted instead of retried forever.
    private func settle(_ batch: [String], response: HTTPURLResponse?) {
        flushing = false
        defer { armFlush() }   // lines logged during the post, or the batch put back
        let status = response?.statusCode
        if let status, (200..<300).contains(status) {
            failures = 0
            backoffUntil = nil
            return
        }
        // No answer at all says this collector can't be reached from where the device is now — the LAN one from
        // away from home. The next one is tried straight away with the same batch; only a full round of them
        // without an answer starts the backoff.
        if status == nil, endpoints.count > 1 {
            active = (active + 1) % endpoints.count
            if active != 0 {
                pending = Array((batch + pending).prefix(Self.maxPending))
                return
            }
        }
        failures += 1
        let retryAfter = response.flatMap { RetryPolicy.retryAfter(for: $0, now: time.now) }
        backoffUntil = time.now.addingTimeInterval(Self.backoff(failures: failures, retryAfter: retryAfter,
                                                              jitterSample: jitter()))
        if let status, (400..<500).contains(status), status != 408, status != 429 {
            dropped += batch.count
            return
        }
        let kept = batch + pending
        dropped += Swift.max(0, kept.count - Self.maxPending)
        pending = Array(kept.prefix(Self.maxPending))
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
}
