import Foundation
import os

/// Journey timings — launch, a screen's first content, a search, a play — as one `perf:` line each in the
/// device log, and as a Points of Interest signpost interval so Instruments' standard Time Profiler template shows
/// the same journeys on a device. The line carries the duration and counts, never a title or a query.
public enum Perf {
    // Time Profiler records PointsOfInterest without requiring a custom Instruments template. A private `perf`
    // category looked correct in Console but was silently absent from exported physical-device traces.
    public static let signposter = OSSignposter(subsystem: OSLogSink.defaultSubsystem, category: .pointsOfInterest)

    /// One journey in flight: its start, and the signpost interval it holds open.
    public struct Span: @unchecked Sendable {
        let name: StaticString
        public let started: ContinuousClock.Instant
        let state: OSSignpostIntervalState

        /// Milliseconds since the journey began, for a step inside it.
        public var elapsed: Int { Perf.milliseconds(started.duration(to: .now)) }
    }

    public static func begin(_ name: StaticString) -> Span {
        Span(name: name, started: .now, state: signposter.beginInterval(name, id: signposter.makeSignpostID()))
    }

    /// Close the interval without a log line: a journey that was superseded rather than finished.
    public static func discard(_ span: Span) {
        signposter.endInterval(span.name, span.state)
    }

    /// Close the interval and log `perf: <name> <ms>ms · <detail>`. `finished` is when the journey was over,
    /// for one measured after the fact; it defaults to now.
    @discardableResult
    public static func end(_ span: Span, at finished: ContinuousClock.Instant = .now, _ detail: String = "") -> Int {
        signposter.endInterval(span.name, span.state)
        let ms = milliseconds(span.started.duration(to: finished))
        DenLog.shared.info(.perf, "\(span.name) \(ms)ms" + (detail.isEmpty ? "" : " · \(detail)"))
        return ms
    }

    /// Milliseconds since the kernel created this process, so pre-main work (dyld, static initialisers) counts
    /// toward launch. nil when the start time can't be read.
    public static var sinceProcessStart: Int? {
        processStart.map { Int(Date().timeIntervalSince($0) * 1000) }
    }

    /// `1234ms since process start`, for a launch line.
    public static var sinceProcessStartText: String {
        "\(sinceProcessStart.map { "\($0)ms" } ?? "?") since process start"
    }

    private static let processStart: Date? = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
    }()

    /// Named steps of one synchronous stretch, reported together: `perf: <name> 1720ms — stores 110, sync 30`.
    /// For work that can't be split into separate journeys, such as the app model's launch wiring.
    public struct Laps {
        private let name: StaticString
        private let started: ContinuousClock.Instant
        private var last: ContinuousClock.Instant
        private var parts: [String] = []

        public init(_ name: StaticString) {
            self.name = name
            started = .now
            last = started
        }

        public mutating func lap(_ step: String) {
            let now = ContinuousClock.now
            parts.append("\(step) \(Perf.milliseconds(last.duration(to: now)))")
            last = now
        }

        public func finish() {
            let total = Perf.milliseconds(started.duration(to: .now))
            DenLog.shared.info(.perf, "\(name) \(total)ms — " + parts.joined(separator: ", "))
        }
    }

    public static func since(_ start: ContinuousClock.Instant) -> Int { milliseconds(start.duration(to: .now)) }

    public static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }
}

/// Logs each time the main queue could not run a block for `threshold` or longer: `perf: main thread stalled
/// 312ms`. A ping goes to the main queue every `interval`; the delay before it runs is how long the main thread
/// was busy. One ping in flight at a time, so a long stall is one line, not a burst. Also a signpost event.
public final class MainThreadWatchdog: Sendable {
    private let timer: any DispatchSourceTimer

    public init(threshold: Duration = .milliseconds(50), interval: Duration = .milliseconds(50),
                monitoredQueue: DispatchQueue = .main,
                report: @escaping @Sendable (Int) -> Void = MainThreadWatchdog.log) {
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "fi.oxy.den.watchdog", qos: .utility))
        let pending = OSAllocatedUnfairLock(initialState: false)
        let limit = Perf.milliseconds(threshold)
        timer.setEventHandler {
            guard pending.withLock({ busy in defer { busy = true }; return !busy }) else { return }
            let sent = ContinuousClock.now
            monitoredQueue.async {
                pending.withLock { $0 = false }
                let waited = Perf.milliseconds(sent.duration(to: .now))
                if waited >= limit { report(waited) }
            }
        }
        let step = Perf.milliseconds(interval)
        timer.schedule(deadline: .now(), repeating: .milliseconds(step), leeway: .milliseconds(step / 5))
        timer.resume()
    }

    deinit { timer.cancel() }

    public static let log: @Sendable (Int) -> Void = { ms in
        Perf.signposter.emitEvent("main thread stall")
        DenLog.shared.debug(.perf, "main thread stalled \(ms)ms")
    }
}
