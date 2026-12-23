import Darwin
import Foundation
import os

/// Privacy-safe, cross-device performance facts sent to den-edge. Every string is a closed enum or a validated
/// application release; there is deliberately no title, URL, query, profile, library or device identifier.
public enum PerformanceAudit {
    /// Client-side copies of den-edge's fixed-cardinality wire caps. Clamping before encoding keeps an old or
    /// delayed collector from receiving values outside the contract; the collector applies the same caps again.
    public enum WireBound {
        public static let durationMs: UInt32 = 600_000
        public static let networkDurationMs: UInt32 = 36_000_000
        public static let eventCounter: UInt32 = 10_000
        public static let droppedFrames: UInt32 = 1_000_000
        public static let appPlaybackInstances: UInt32 = 1_000
    }

    public enum Platform: String, Codable, Sendable { case appleTv = "apple_tv", ios, ipados }
    public enum Journey: String, Codable, Sendable { case launch, navigation, playback, memory }
    public enum Stage: String, Codable, Sendable {
        case appInit = "app_init", shell, content, settled, firstFrame = "first_frame", ended, background
        case continuationWarm = "continuation_warm", nextEpisodeSkip = "next_episode_skip"
        case warning
        /// Main-thread stalls while one screen was showing, sent as the viewer leaves it.
        case stalls
    }
    public enum Route: String, Codable, Sendable {
        case home, movies, series, watchlist, title, search, settings, player, person, other
    }
    public enum Outcome: String, Codable, Sendable {
        case clean, throughputLimited = "throughput_limited", reconnectProne = "reconnect_prone", error
        /// Left before a single frame, with no failure on screen: the viewer gave up waiting.
        case abandoned
    }
    /// Why a playback session ended on an error, from the player's own closed set of reasons.
    public enum Failure: String, Codable, Sendable {
        case noSource = "no_source", sourceUnreachable = "source_unreachable", nothingQueued = "nothing_queued"
        case listExpired = "list_expired", rateLimited = "rate_limited", serviceRefused = "service_refused"
        case engineUnavailable = "engine_unavailable", other
    }
    public enum Decode: String, Codable, Sendable { case hardware, software }
    public enum ContinuationWarmOutcome: String, Codable, Sendable {
        case ready, queued, reservedForPlay = "reserved_for_play", unavailable, failed
    }
    /// The same bounded alignment vocabulary as `SkipSegmentDiagnostics`. `unknown` deliberately covers both an
    /// empty answer and an unavailable lookup: the current SkipDB API cannot authoritatively distinguish them.
    public enum NextSkipReadiness: String, Codable, Sendable {
        case autoEligible = "auto_eligible", manualOnly = "manual_only", mixed, unknown
    }

    /// What a playback event knows. Every field is optional: the first frame fills the start breakdown, the end of
    /// a session its health. Durations in milliseconds; `seeks` is `[count, total ms, longest ms]`.
    public struct Playback: Codable, Equatable, Sendable {
        public var outcome: Outcome?
        public var failure: Failure?
        public var decode: Decode?
        public var cached: Bool?
        /// Sources opened this session, fallbacks included.
        public var attempts: UInt32?
        /// Waiting for the debrid to have the release. Finding the sources is timed by den-scout itself, per request.
        public var waitMs: UInt32?
        /// From the engine opening the playing source to its first frame.
        public var openMs: UInt32?
        public var underruns: UInt32?
        public var reconnects: UInt32?
        public var seconds: UInt32?
        /// Time spent with the buffer run dry.
        public var rebufferMs: UInt32?
        public var minBufferMs: UInt32?
        public var minThroughputMbps: UInt32?
        public var droppedFrames: UInt32?
        public var maxDriftMs: UInt32?
        public var seeks: [UInt32]?
        public var continuationWarmOutcome: ContinuationWarmOutcome?
        public var continuationWarmMs: UInt32?
        public var nextSkipReadiness: NextSkipReadiness?
        /// Lowest point among the app's bounded health snapshots. This is deliberately not named `minBufferMs`:
        /// neither AVPlayer nor Aether publishes a continuous session minimum to the mobile host.
        public var sampledMinBufferMs: UInt32?
        /// App-owned playback backends alive at the snapshot. This is not a hardware-decoder count.
        public var appPlaybackInstances: UInt32?

        public init() {}
    }

    /// Process memory in whole megabytes. The wire spells the unit `Mb`, as the browser's `jsHeapUsedMb` does.
    public struct Memory: Codable, Equatable, Sendable {
        public let residentMb: UInt64?
        public let footprintMb: UInt64?
        public let peakResidentMb: UInt64?
        public let availableMb: UInt64?
        public let warnings: UInt32

        public init(residentMb: UInt64? = nil, footprintMb: UInt64? = nil,
                    peakResidentMb: UInt64? = nil, availableMb: UInt64? = nil, warnings: UInt32 = 0) {
            self.residentMb = residentMb
            self.footprintMb = footprintMb
            self.peakResidentMb = peakResidentMb
            self.availableMb = availableMb
            self.warnings = warnings
        }

        public static func current(warnings: UInt32 = 0) -> Self {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            var usage = rusage()
            let hasUsage = getrusage(RUSAGE_SELF, &usage) == 0
            let mb: (UInt64) -> UInt64 = { ($0 + 524_288) / 1_048_576 }
            #if os(iOS) || os(tvOS) || os(watchOS)
            let available = mb(UInt64(os_proc_available_memory()))
            #else
            let available: UInt64? = nil
            #endif
            return Self(
                residentMb: status == KERN_SUCCESS ? mb(info.resident_size) : nil,
                footprintMb: status == KERN_SUCCESS ? mb(info.phys_footprint) : nil,
                peakResidentMb: hasUsage ? mb(UInt64(max(0, usage.ru_maxrss))) : nil,
                availableMb: available,
                warnings: warnings
            )
        }
    }

    /// How smoothly one screen drew, from the display's frame callbacks while it showed. A frame that arrives more
    /// than one budget late is a hitch; `hitchMs` is the time past the budget, summed — Apple's hitch time.
    public struct Frames: Codable, Equatable, Sendable {
        /// Frames the display delivered to the app.
        public var delivered: UInt32 = 0
        /// Frames that should have been drawn but weren't: one arriving three budgets after the last missed two.
        public var missed: UInt32 = 0
        public var hitchMs: UInt32 = 0
        public var longestMs: UInt32 = 0
        /// Time measured on screen, the hitch ratio's denominator.
        public var visibleMs: UInt32 = 0

        public init(delivered: UInt32 = 0, missed: UInt32 = 0, hitchMs: UInt32 = 0, longestMs: UInt32 = 0,
                    visibleMs: UInt32 = 0) {
            self.delivered = delivered
            self.missed = missed
            self.hitchMs = hitchMs
            self.longestMs = longestMs
            self.visibleMs = visibleMs
        }

        /// Hitch milliseconds per second on screen: under 5 reads as smooth, over 10 as visibly janky.
        public var hitchRatio: Double { visibleMs == 0 ? 0 : Double(hitchMs) * 1000 / Double(visibleMs) }

        mutating func add(_ other: Self) {
            delivered = delivered.saturatingAdd(other.delivered)
            missed = missed.saturatingAdd(other.missed)
            hitchMs = hitchMs.saturatingAdd(other.hitchMs)
            longestMs = max(longestMs, other.longestMs)
            visibleMs = visibleMs.saturatingAdd(other.visibleMs)
        }
    }

    /// Frame timestamps into `Frames`, fed one display-link callback at a time. Kept in seconds until drained, so a
    /// screen's many sub-millisecond overruns aren't rounded away one by one. The caller owns it on one thread.
    public struct FrameMeter: Sendable {
        private var last: Double?
        private var delivered: UInt32 = 0
        private var missed: UInt32 = 0
        private var hitch: Double = 0
        private var longest: Double = 0
        private var visible: Double = 0

        public init() {}

        /// A frame was shown at `timestamp` (seconds) on a display drawing one every `budget` seconds.
        public mutating func frame(at timestamp: Double, budget: Double) {
            defer { last = timestamp }
            guard let last, budget > 0 else { return }
            let interval = timestamp - last
            guard interval > 0 else { return }
            delivered = delivered.saturatingAdd(1)
            visible += interval
            longest = max(longest, interval)
            // Half a budget of slack, so display-link jitter isn't counted as a missed frame.
            guard interval > budget * 1.5 else { return }
            hitch += interval - budget
            missed = missed.saturatingAdd(UInt32(clamping: Int((interval / budget).rounded()) - 1))
        }

        /// The display stopped calling back (the app left the foreground): the gap until it resumes isn't a frame.
        public mutating func pause() { last = nil }

        /// What was drawn since the last drain, or nil when nothing was; counting carries on from the last frame.
        public mutating func drain() -> Frames? {
            guard delivered > 0 else { return nil }
            let ms: (Double) -> UInt32 = { UInt32(clamping: Int(($0 * 1000).rounded())) }
            defer { delivered = 0; missed = 0; hitch = 0; longest = 0; visible = 0 }
            return Frames(delivered: delivered, missed: missed, hitchMs: ms(hitch), longestMs: ms(longest),
                          visibleMs: ms(visible))
        }
    }

    public struct Event: Codable, Equatable, Sendable {
        public let platform: Platform
        public let release: String?
        public let journey: Journey
        public let stage: Stage
        public let route: Route?
        public let durationMs: UInt32?
        /// `[count, total ms, longest ms]`, only on a `stalls` event: the screen in `route` while they happened.
        public let stalls: [UInt32]?
        /// Only on a `stalls` event: how the screen in `route` drew while it showed.
        public let frames: Frames?
        public let memory: Memory
        public let playback: Playback?

        public init(platform: Platform, release: String?, journey: Journey, stage: Stage, route: Route? = nil,
                    durationMs: UInt32? = nil, stalls: [UInt32]? = nil, frames: Frames? = nil, memory: Memory,
                    playback: Playback? = nil) {
            self.platform = platform
            self.release = release
            self.journey = journey
            self.stage = stage
            self.route = route
            self.durationMs = durationMs
            self.stalls = stalls
            self.frames = frames
            self.memory = memory
            self.playback = playback
        }
    }

    private struct Configuration: Sendable {
        let baseURL: URL
        let platform: Platform
        let release: String?
        let session: URLSession
    }
    /// Main-thread stalls and missed frames by the screen showing while they happened. A value type, so what is
    /// counted against which screen is testable without sending anything.
    struct StallLedger: Sendable {
        /// What one screen saw: stalls as `[count, total ms, longest ms]` (nil when none), and how it drew.
        struct Flushed: Equatable, Sendable {
            let route: Route?
            let stalls: [UInt32]?
            let frames: Frames?
        }

        private(set) var route: Route?
        /// The screen before the current one, which `leave` returns to: the player covers a screen without the
        /// screen underneath appearing again when it closes.
        private var previousRoute: Route?
        private var stalls: UInt32 = 0
        private var totalMs: UInt32 = 0
        private var longestMs: UInt32 = 0
        private var frames = Frames()

        mutating func record(_ milliseconds: UInt32) {
            stalls = stalls.saturatingAdd(1)
            totalMs = totalMs.saturatingAdd(milliseconds)
            longestMs = max(longestMs, milliseconds)
        }

        mutating func record(_ drawn: Frames) { frames.add(drawn) }

        /// A new screen: what the last one stalled, if anything, to be sent against it.
        mutating func enter(_ next: Route) -> Flushed? {
            guard next != route else { return nil }
            let flushed = flush()
            previousRoute = route
            route = next
            return flushed
        }

        /// A covering screen closed: back to the one before it.
        mutating func leave(_ covering: Route) -> Flushed? {
            guard route == covering else { return nil }
            return enter(previousRoute ?? .other)
        }

        /// What the current screen has stalled and drawn so far, leaving it current. A screen that neither stalled
        /// nor missed a frame sends nothing: one event per troubled screen keeps inside the report rate limit.
        mutating func flush() -> Flushed? {
            defer { stalls = 0; totalMs = 0; longestMs = 0; frames = Frames() }
            guard stalls > 0 || frames.missed > 0 else { return nil }
            return Flushed(route: route, stalls: stalls > 0 ? [stalls, totalMs, longestMs] : nil,
                           frames: frames.delivered > 0 ? frames : nil)
        }
    }

    private struct State: Sendable {
        var configuration: Configuration?
        var ledger = StallLedger()
        var warnings: UInt32 = 0
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    public static func configure(baseURL: URL, platform: Platform, session: URLSession? = nil,
                                 bundle: Bundle = .main) {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let raw = [version, build].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: "+")
        let release = raw.isEmpty || !raw.utf8.allSatisfy({ byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 122) || byte == 46 || byte == 45 || byte == 43
        })
            ? nil : String(raw.prefix(64))
        let transport: URLSession
        if let session {
            transport = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpCookieStorage = nil
            configuration.urlCache = nil
            transport = URLSession(configuration: configuration)
        }
        state.withLock { $0.configuration = Configuration(baseURL: baseURL, platform: platform,
                                                           release: release, session: transport) }
    }

    public static func recordStall(_ milliseconds: Int) {
        guard milliseconds > 0 else { return }
        state.withLock { $0.ledger.record(UInt32(clamping: milliseconds)) }
    }

    /// The screen now showing. Stalls since the last screen are sent against that screen, once, as it is left —
    /// one event per screen that stalled rather than one per stall, which a 20-a-minute report limit could not carry.
    /// `drawn` is how the screen being left drew since the last call, from the app's frame monitor. Returns that
    /// screen's stalls as `[count, total ms, longest ms]`, nil when it had none, for the app's own screen line.
    @discardableResult
    public static func enter(_ route: Route, drawn: Frames? = nil) -> [UInt32]? {
        sent(state.withLock { value in
            if let drawn { value.ledger.record(drawn) }
            return value.ledger.enter(route)
        })
    }

    /// Leave a screen that covers another (the player), returning to what was showing before it.
    @discardableResult
    public static func leave(_ route: Route, drawn: Frames? = nil) -> [UInt32]? {
        sent(state.withLock { value in
            if let drawn { value.ledger.record(drawn) }
            return value.ledger.leave(route)
        })
    }

    /// The app is going to the background: what the current screen stalled so far is sent now, since the process
    /// may never come back to leave it.
    @discardableResult
    public static func flushStalls(drawn: Frames? = nil) -> [UInt32]? {
        sent(state.withLock { value in
            if let drawn { value.ledger.record(drawn) }
            return value.ledger.flush()
        })
    }

    private static func sent(_ flushed: StallLedger.Flushed?) -> [UInt32]? {
        guard let flushed else { return nil }
        send(stallsOf: flushed)
        return flushed.stalls
    }

    public static func memoryWarning() {
        state.withLock { $0.warnings = $0.warnings.saturatingAdd(1) }
        report(journey: .memory, stage: .warning)
    }

    public static func report(journey: Journey, stage: Stage, route: Route? = nil, durationMs: Int? = nil,
                              playback: Playback? = nil) {
        send {
            Event(platform: $0, release: $1, journey: journey, stage: stage, route: route,
                  durationMs: durationMs.map(UInt32.init(clamping:)), memory: $2, playback: playback)
        }
    }

    private static func send(stallsOf flushed: StallLedger.Flushed) {
        send {
            Event(platform: $0, release: $1, journey: .navigation, stage: .stalls, route: flushed.route,
                  stalls: flushed.stalls, frames: flushed.frames, memory: $2)
        }
    }

    /// Fire-and-forget: a report never delays the journey it measures. A refused or failed one is logged, since a
    /// silent refusal would read as "no data" rather than as a broken reporter. `make` is given what every event
    /// carries: the platform, the release and the memory now.
    private static func send(_ make: (Platform, String?, Memory) -> Event) {
        let captured: (Configuration, UInt32)? = state.withLock { value in
            value.configuration.map { ($0, value.warnings) }
        }
        guard let (configuration, warnings) = captured else { return }
        let event = make(configuration.platform, configuration.release, .current(warnings: warnings))
        let journey = event.journey
        let stage = event.stage
        guard let body = try? JSONEncoder().encode(event) else { return }
        var request = URLRequest(url: configuration.baseURL.appending(path: "performance/event"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let session = configuration.session
        Task.detached(priority: .utility) {
            do {
                let (_, response) = try await session.data(for: request)
                if response.statusCode >= 300 {
                    DenLog.shared.debug(.perf, "performance report \(journey.rawValue)/\(stage.rawValue) refused: "
                                        + "HTTP \(response.statusCode)")
                }
            } catch {
                DenLog.shared.debug(.perf, "performance report \(journey.rawValue)/\(stage.rawValue) failed: \(DenLog.errorClass(error))")
            }
        }
    }
}

private extension UInt32 {
    func saturatingAdd(_ other: UInt32) -> UInt32 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? .max : sum
    }
}
