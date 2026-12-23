import Foundation
import os

/// Privacy-minimized failures sent to den-edge's shared `/diagnostics/failure` route. Every client-provided
/// string is a closed enum except the app release and a freshly generated correlation UUID. There is no field
/// capable of carrying a URL, identifier, filename, local path, response body, user text or arbitrary log line.
public enum FailureAudit {
    public enum Platform: String, Codable, Sendable, CaseIterable {
        case web, ios, ipados, webos, tizen, androidTv = "android_tv", appleTv = "apple_tv"
    }
    public enum Operation: String, Codable, Sendable, Hashable, CaseIterable {
        case playback, session, receipt, authority, persistence, recovery, uncaught, navigation, cast
        case sourceLookup = "source_lookup"
    }
    public enum Kind: String, Codable, Sendable, Hashable, CaseIterable {
        case transport, http, timeout, `protocol`, storage, authority, cancelled, uncaught, other
    }
    public enum Outcome: String, Codable, Sendable, Hashable, CaseIterable {
        case terminal, recovered, retryExhausted = "retry_exhausted"
    }
    public enum DurationBucket: String, Codable, Sendable, Hashable, CaseIterable {
        case fast, slow, deadline
    }
    public enum Route: String, Codable, Sendable, Hashable, CaseIterable {
        case page, remuxSession = "remux_session", remuxGrant = "remux_grant", castConfig = "cast_config"
        case castReceiver = "cast_receiver", receiptDrain = "receipt_drain", receiptApply = "receipt_apply"
        case receiptAck = "receipt_ack", contentService = "content_service"
    }
    public enum ErrorClass: String, Codable, Sendable, Hashable, CaseIterable {
        case typeError = "type_error", referenceError = "reference_error", rangeError = "range_error"
        case syntaxError = "syntax_error", domException = "dom_exception", networkError = "network_error"
        case abortError = "abort_error", mediaError = "media_error", decodeError = "decode_error"
        case quotaError = "quota_error", unknown
    }
    public enum Module: String, Codable, Sendable, Hashable, CaseIterable {
        case app, player, billboard, row, settings, cast, router, other
    }

    /// The exact cross-platform wire schema. Platform-specific fields remain representable so one strict server
    /// decoder serves every client; native callers normally leave `frame` and `module` absent.
    public struct Event: Codable, Equatable, Sendable {
        public let platform: Platform
        public let operation: Operation
        public let kind: Kind
        public let outcome: Outcome
        public let correlation: String
        public let release: String?
        public let route: Route?
        public let status: UInt16?
        public let generation: UInt32?
        public let attempt: UInt8?
        public let errorClass: ErrorClass?
        public let module: Module?
        public let frame: String?
        public let uncaught: Bool?
        public let durationBucket: DurationBucket?
        public let priorList: Bool?
    }

    private static let state = OSAllocatedUnfairLock<FailureDelivery?>(initialState: nil)

    /// Configures one identity-free delivery owner for this process. Reconfiguration cancels the prior owner's
    /// request/retry before activating the replacement, fencing a late completion from an old server selection.
    public static func configure(baseURL: URL, platform: Platform, session: URLSession? = nil,
                                 bundle: Bundle = .main, queueURL: URL? = nil) {
        let delivery = FailureDelivery(
            baseURL: baseURL, platform: platform, release: release(in: bundle),
            session: session,
            queueURL: queueURL ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("den-failure-reports.json")
        )
        let previous = state.withLock { value -> FailureDelivery? in
            defer { value = delivery }
            return value
        }
        Task.detached(priority: .utility) {
            await previous?.stop()
            await delivery.start()
        }
    }

    /// Records a meaningful terminal/recovered failure boundary. Expected cancellation is deliberately not an
    /// event: callers must return on `CancellationError` or stale authority instead of calling this method.
    public static func report(operation: Operation, kind: Kind, outcome: Outcome = .terminal,
                              route: Route? = nil, status: Int? = nil, generation: UInt32? = nil,
                              attempt: UInt8? = nil, errorClass: ErrorClass? = nil,
                              module: Module? = nil, uncaught: Bool? = nil,
                              durationBucket: DurationBucket? = nil, priorList: Bool? = nil) {
        guard kind != .cancelled else { return }
        let delivery = state.withLock { $0 }
        let submission = FailureSubmission(operation: operation, kind: kind, outcome: outcome, route: route,
                                           status: status, generation: generation, attempt: attempt,
                                           errorClass: errorClass, module: module, uncaught: uncaught,
                                           durationBucket: durationBucket, priorList: priorList)
        Task.detached(priority: .utility) {
            await delivery?.report(submission)
        }
    }

    /// Tries retained offline work now. Called on foreground/reconnect; delivery remains best-effort and never
    /// delays the lifecycle transition.
    public static func resume() {
        let delivery = state.withLock { $0 }
        Task.detached(priority: .utility) { await delivery?.resume() }
    }

    private static func release(in bundle: Bundle) -> String? {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let raw = [version, build].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: "+")
        guard !raw.isEmpty, raw.utf8.count <= 64,
              raw.utf8.allSatisfy({ byte in
                  (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 122)
                      || byte == 46 || byte == 43 || byte == 45
              }) else { return nil }
        return raw
    }
}

struct FailureSubmission: Sendable {
    let operation: FailureAudit.Operation
    let kind: FailureAudit.Kind
    let outcome: FailureAudit.Outcome
    let route: FailureAudit.Route?
    let status: Int?
    let generation: UInt32?
    let attempt: UInt8?
    let errorClass: FailureAudit.ErrorClass?
    let module: FailureAudit.Module?
    let uncaught: Bool?
    let durationBucket: FailureAudit.DurationBucket?
    let priorList: Bool?
}

/// One actor owns the request, durable queue and retry timer, so replacement and cancellation have a single fence.
actor FailureDelivery {
    struct Pending: Codable, Equatable, Sendable {
        let event: FailureAudit.Event
        let createdAt: Date
        var attempt: UInt8
        var nextAttemptAt: Date
    }

    private struct StoredQueue: Codable {
        let destination: String
        let pending: [Pending]
    }

    struct Fingerprint: Hashable, Sendable {
        let operation: FailureAudit.Operation
        let kind: FailureAudit.Kind
        let outcome: FailureAudit.Outcome
        let route: FailureAudit.Route?
        let status: UInt16?
        let generation: UInt32?
        let errorClass: FailureAudit.ErrorClass?
        let module: FailureAudit.Module?
        let uncaught: Bool?
        let durationBucket: FailureAudit.DurationBucket?
        let priorList: Bool?

        init(event: FailureAudit.Event) {
            operation = event.operation
            kind = event.kind
            outcome = event.outcome
            route = event.route
            status = event.status
            generation = event.generation
            errorClass = event.errorClass
            module = event.module
            uncaught = event.uncaught
            durationBucket = event.durationBucket
            priorList = event.priorList
        }
    }

    static let maxPending = 16
    static let retention: TimeInterval = 5 * 60
    static let maxAttempts: UInt8 = 2
    static let dedupeWindow: TimeInterval = 60
    static let maxPerMinute = 20
    static let maxBodyBytes = 2_048

    private let endpoint: URL
    private let destinationID: String
    private let platform: FailureAudit.Platform
    private let release: String?
    private var session: URLSession?
    private let queueURL: URL
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private var pending: [Pending] = []
    private var fingerprints: [Fingerprint: Date] = [:]
    private var sentAt: [Date] = []
    private var active = true
    private var started = false
    private var draining = false
    private var requestTask: Task<(Data, HTTPURLResponse), any Error>?
    private var retryTask: Task<Void, Never>?

    init(baseURL: URL, platform: FailureAudit.Platform, release: String?, session: URLSession? = nil, queueURL: URL,
         now: @escaping @Sendable () -> Date = Date.init,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        endpoint = baseURL.appending(path: "diagnostics/failure")
        destinationID = Self.fingerprint(baseURL.appending(path: "diagnostics/failure"))
        self.platform = platform
        self.release = release
        self.session = session
        self.queueURL = queueURL
        self.now = now
        self.sleep = sleep
    }

    func start() async {
        guard active else { return }
        var retained: [Pending] = []
        if let data = try? Data(contentsOf: queueURL),
           let saved = try? JSONDecoder().decode(StoredQueue.self, from: data),
           saved.destination == destinationID {
            retained = saved.pending
        }
        // A launch can report the prior crash immediately after configure(), before this actor gets its start
        // turn. Merge that event with the retained offline queue instead of overwriting either side.
        let correlations = Set(retained.map(\.event.correlation))
        retained.append(contentsOf: pending.filter { !correlations.contains($0.event.correlation) })
        pending = Array(retained.suffix(Self.maxPending))
        started = true
        let time = now()
        prune(at: time)
        for item in pending where time.timeIntervalSince(item.createdAt) < Self.dedupeWindow {
            fingerprints[Fingerprint(event: item.event)] = item.createdAt
        }
        persist()
        await drain()
    }

    func stop() {
        active = false
        retryTask?.cancel()
        requestTask?.cancel()
        retryTask = nil
        requestTask = nil
    }

    var queuedCount: Int { pending.count }
    var isActive: Bool { active }

    func report(_ submission: FailureSubmission) async {
        guard active, submission.kind != .cancelled else { return }
        let status = submission.status.flatMap { (100...599).contains($0) ? UInt16($0) : nil }
        let time = now()
        prune(at: time)
        let event = FailureAudit.Event(
            platform: platform, operation: submission.operation, kind: submission.kind,
            outcome: submission.outcome, correlation: UUID().uuidString.lowercased(), release: release,
            route: submission.route, status: status, generation: submission.generation,
            attempt: submission.attempt, errorClass: submission.errorClass, module: submission.module,
            frame: nil, uncaught: submission.uncaught == true ? true : nil,
            durationBucket: submission.durationBucket, priorList: submission.priorList
        )
        let fingerprint = Fingerprint(event: event)
        if let seen = fingerprints[fingerprint], time.timeIntervalSince(seen) < Self.dedupeWindow { return }
        fingerprints[fingerprint] = time
        guard let body = try? JSONEncoder().encode(event), body.count <= Self.maxBodyBytes else { return }
        if pending.count == Self.maxPending {
            // Keep the retrying/in-flight head stable and retire the next oldest item. Removing the blocked head
            // on each new report would turn an offline burst into one immediate request per report.
            pending.remove(at: 1)
        }
        pending.append(Pending(event: event, createdAt: time, attempt: 0, nextAttemptAt: time))
        guard started else { return }
        persist()
        await drain()
    }

    func resume() async {
        guard active else { return }
        retryTask?.cancel()
        retryTask = nil
        if !pending.isEmpty { pending[0].nextAttemptAt = now() }
        await drain()
    }

    // The branches are the bounded delivery state machine: success, permanent refusal, retryable response,
    // cancellation and transport failure must stay distinct.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func drain() async {
        guard active, !draining else { return }
        draining = true
        defer { draining = false }
        while active {
            let time = now()
            prune(at: time)
            guard !pending.isEmpty else { persist(); return }
            guard pending[0].nextAttemptAt <= time else {
                armRetry(after: pending[0].nextAttemptAt.timeIntervalSince(time))
                return
            }
            sentAt.removeAll { time.timeIntervalSince($0) >= 60 }
            guard sentAt.count < Self.maxPerMinute else {
                armRetry(after: max(0.1, 60 - time.timeIntervalSince(sentAt[0])))
                return
            }
            guard let body = try? JSONEncoder().encode(pending[0].event), body.count <= Self.maxBodyBytes else {
                pending.removeFirst()
                persist()
                continue
            }
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.timeoutInterval = 5
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let session = session ?? Self.privateSession()
            self.session = session
            let task = Task { try await session.data(for: request) }
            requestTask = task
            let result = await task.result
            requestTask = nil
            guard active else { return }
            sentAt.append(time)
            switch result {
            case .success((_, let response)) where (200..<300).contains(response.statusCode):
                pending.removeFirst()
            case .success((_, let response)) where (400..<500).contains(response.statusCode)
                    && response.statusCode != 408 && response.statusCode != 429:
                // A schema/auth refusal cannot succeed unchanged; do not create a retry storm.
                pending.removeFirst()
            case .success((_, let response)):
                failed(retryAfter: retryAfter(response))
                persist()
                return
            case .failure(let error):
                if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                failed(retryAfter: nil)
                persist()
                return
            }
            persist()
        }
    }

    private func failed(retryAfter: TimeInterval?) {
        guard !pending.isEmpty else { return }
        pending[0].attempt &+= 1
        if pending[0].attempt >= Self.maxAttempts {
            pending.removeFirst()
            return
        }
        // One retry within the five-minute retention window. Respect a shorter server delay, but never retain
        // beyond the agreed TTL; an offline foreground/resume may bring this attempt forward.
        let delay = min(max(2, retryAfter ?? 15), Self.retention)
        pending[0].nextAttemptAt = now().addingTimeInterval(delay)
        armRetry(after: delay)
    }

    private func prune(at time: Date) {
        pending.removeAll { time.timeIntervalSince($0.createdAt) >= Self.retention }
        fingerprints = fingerprints.filter { time.timeIntervalSince($0.value) < Self.dedupeWindow }
        sentAt.removeAll { time.timeIntervalSince($0) >= 60 }
    }

    private func armRetry(after seconds: TimeInterval) {
        guard retryTask == nil, active else { return }
        let sleep = self.sleep
        retryTask = Task { [weak self] in
            try? await sleep(.seconds(max(0.1, seconds)))
            guard !Task.isCancelled, let self else { return }
            await self.retryWoke()
        }
    }

    private func retryWoke() async {
        retryTask = nil
        await drain()
    }

    private func persist() {
        if pending.isEmpty {
            try? FileManager.default.removeItem(at: queueURL)
            return
        }
        let stored = StoredQueue(destination: destinationID, pending: pending)
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? FileManager.default.createDirectory(at: queueURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: queueURL, options: .atomic)
    }

    private func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After"),
              let seconds = TimeInterval(raw) else { return nil }
        return max(0, seconds)
    }

    private static func fingerprint(_ url: URL) -> String {
        // This is a local queue-partition key, not an authentication primitive. A stable bounded hash avoids
        // retaining the URL itself without pulling a cryptography image into every binary that links DenKit.
        var value: UInt64 = 14_695_981_039_346_656_037
        for byte in url.absoluteString.utf8 {
            value ^= UInt64(byte)
            value &*= 1_099_511_628_211
        }
        return String(format: "%016llx", value)
    }

    private static func privateSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }
}
