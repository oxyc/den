import DenKit
import Foundation

/// Logs a playback session's health to OSLog (`make logs` live; the in-app log ring / `log show` after
/// the fact) so a hitch is diagnosable later. **Quiet when healthy** — beyond a one-line start and a
/// one-line end summary, it logs ONLY anomalies (a buffer underrun, a reconnect, or A/V drift crossing a
/// threshold). The end summary carries the worst-case numbers, so "was it fine?" is answerable at a glance
/// (`0 underrun(s)` = yes) without a per-tick stream of healthy lines. Fed snapshots from PlayerModel's pump.
@MainActor
final class PlaybackTelemetryLogger {
    private let log: DenLog

    init(log: DenLog = .shared) { self.log = log }
    private static let driftThresholdMs: Double = 100   // ~lip-sync-noticeable (audio-lead annoyance)

    private var startedAt: Date?
    private var baselineRestarts: Int?
    private var lastRestarts = 0
    private var starved = false                          // buffer-underrun rising-edge tracker
    private var drifting = false                         // A/V-drift edge tracker (with hysteresis)
    private var underruns = 0
    private var reconnects = 0
    private var lowestBuffer: Double?
    private var worstThroughput: Double?
    private var maxDrift: Double?
    private var mostDroppedFrames: Int?
    /// When the buffer last ran dry, and the time spent dry before that: how long the viewer looked at a spinner,
    /// which the underrun count alone can't say (one 30 s stall and one 1 s stall count the same).
    private var starvedSince: Date?
    private var starvedSeconds: TimeInterval = 0
    /// The whole session for the performance report (`PlayerModel+Performance`); `begin` leaves it alone.
    var session = PlaybackPerformanceSession()
    /// Which attempt this is (candidate index + load generation), repeated on every anomaly: with several
    /// sources tried in a session, a bare "underrun" line can't say which attempt stalled or how far in it got.
    /// Never a release name or host.
    private var label = ""
    /// The source's ORIGIN (scheme + host + port), never the media URL — a debrid link refuses a second
    /// connection, so probing the file itself would break the very playback being diagnosed.
    private var origin: URL?
    private var lastProbe: Date?
    private var lastHeartbeat: Date?
    /// A throughput profile, not just failure edges. Logging only anomalies answered "did it break?" but
    /// never "was the link ever fast enough?" — and those need different fixes: a steady deficit means the
    /// release is too heavy for the link (pick a lighter one), while a fast link punctuated by dropouts
    /// means a deeper buffer would have ridden them out. At `.debug`, so it appears only when a collector
    /// is attached and stays silent in a normal install.
    private static let heartbeatInterval: TimeInterval = 15
    /// Long enough that a minutes-long stall logs a few probes, not hundreds.
    private static let probeInterval: TimeInterval = 30

    /// Start a session. `label` is a fixed-cardinality attempt identifier, never derived from the URL.
    func begin(label: String, engine: String, origin: URL? = nil) {
        self.label = label
        self.origin = origin.flatMap(Self.originRoot)
        lastProbe = nil
        lastHeartbeat = nil
        startedAt = Date()
        baselineRestarts = nil; lastRestarts = 0
        starved = false; drifting = false
        underruns = 0; reconnects = 0
        lowestBuffer = nil; worstThroughput = nil; maxDrift = nil; mostDroppedFrames = nil
        starvedSince = nil; starvedSeconds = 0
        log.info(.player, "▶︎ playback [\(engine)] \(label)")
    }

    /// Feed a snapshot (called a few times a second from the pump). Silently tracks worst-case for the
    /// summary; logs only on an anomaly edge. Most calls do nothing but update accumulators.
    func sample(_ t: PlaybackTelemetry) {
        trackWorstCase(t)
        heartbeat(t)
        // Reconnect edge — the producer restarted (a CDN stutter / seam stall).
        if let r = t.producerRestarts {
            if baselineRestarts == nil { baselineRestarts = r; lastRestarts = r }
            if r > lastRestarts {
                reconnects += r - lastRestarts
                lastRestarts = r
                log.warning(.player, "⚠︎ reconnect — \(format(t))\(context())")
                probeOrigin()
            }
        }
        // Buffer-underrun edge — the forward buffer ran dry (the likely moment of a hitch).
        let dry = (t.bufferSeconds ?? .greatestFiniteMagnitude) < 0.5
        if dry, !starved {
            starved = true; underruns += 1
            starvedSince = Date()
            log.warning(.player, "⚠︎ buffer underrun — \(format(t))\(context())")
            probeOrigin()
        } else if !dry {
            starved = false
            if let since = starvedSince { starvedSeconds += Date().timeIntervalSince(since) }
            starvedSince = nil
        }
        // A/V-drift edge — crossed the notable threshold; hysteresis so it logs the rising edge only, not
        // every tick it stays high.
        let drift = abs(t.avSyncGapMs ?? 0)
        if drift > Self.driftThresholdMs, !drifting {
            drifting = true
            log.warning(.player, "⚠︎ A/V drift \(f0(t.avSyncGapMs)) ms — \(format(t))")
        } else if drift < Self.driftThresholdMs / 2 {
            drifting = false
        }
    }

    /// One-line summary — the at-a-glance verdict for the session (this is where a healthy watch shows up:
    /// `0 underrun(s)`). Returns the same facts for the performance report; nil when no source ever started.
    @discardableResult
    func end() -> PerformanceAudit.Playback? {
        guard let startedAt else { return nil }
        let secs = Int(Date().timeIntervalSince(startedAt))
        if let since = starvedSince { starvedSeconds += Date().timeIntervalSince(since) }
        starvedSince = nil
        // A one-word verdict so the log reads the conclusion, not just numbers.
        let verdict: String
        if underruns == 0, reconnects == 0 { verdict = "clean" } else if underruns >= reconnects {
            verdict = "throughput-limited"
        } else {
            verdict = "reconnect-prone"
        }
        log.info(.player,
            "■ playback end: \(verdict) · \(secs)s · \(underruns) underrun(s) · \(reconnects) reconnect(s) · "
            + "min buffer \(f1(lowestBuffer))s · min net \(f1(worstThroughput)) Mbps · max A/V drift \(f0(maxDrift)) ms")
        self.startedAt = nil
        var facts = PerformanceAudit.Playback()
        facts.outcome = if underruns == 0, reconnects == 0 {
            .clean
        } else if underruns >= reconnects {
            .throughputLimited
        } else {
            .reconnectProne
        }
        facts.underruns = UInt32(clamping: underruns)
        facts.reconnects = UInt32(clamping: reconnects)
        facts.seconds = UInt32(clamping: secs)
        facts.rebufferMs = Self.whole(starvedSeconds * 1000)
        facts.minBufferMs = lowestBuffer.flatMap { Self.whole($0 * 1000) }
        facts.minThroughputMbps = worstThroughput.flatMap { Self.whole($0) }
        facts.droppedFrames = mostDroppedFrames.map { UInt32(clamping: $0) }
        facts.maxDriftMs = maxDrift.flatMap { Self.whole($0) }
        return facts
    }

    /// A reading as a whole number, clamped while still a `Double`, or nil for one the engine reported as infinite
    /// or NaN: an integer conversion traps on those, and on a finite value past its range.
    private static func whole(_ value: Double) -> UInt32? {
        value.isFinite ? UInt32(max(0, min(value.rounded(), Double(UInt32.max)))) : nil
    }

    /// The worst each reading has been this source, for the end summary.
    private func trackWorstCase(_ t: PlaybackTelemetry) {
        if let b = t.bufferSeconds { lowestBuffer = min(lowestBuffer ?? b, b) }
        if let tp = t.throughputMbps, tp > 0 { worstThroughput = min(worstThroughput ?? tp, tp) }
        if let d = t.avSyncGapMs { maxDrift = max(maxDrift ?? abs(d), abs(d)) }
        if let dropped = t.droppedFrames { mostDroppedFrames = max(mostDroppedFrames ?? dropped, dropped) }
    }

    /// A periodic health line, so the log carries a throughput PROFILE and not only its failures.
    private func heartbeat(_ t: PlaybackTelemetry) {
        guard lastHeartbeat.map({ Date().timeIntervalSince($0) >= Self.heartbeatInterval }) ?? true else { return }
        lastHeartbeat = Date()
        log.debug(.player, "· health — \(format(t))\(context()) · headroom \(Self.headroomMB())MB")
    }

    /// Memory left before tvOS kills the app. There is no swap here: crossing the line is an instant kill
    /// mid-playback, so any decision to buffer deeper has to be made against a measured figure rather than
    /// the device's advertised RAM.
    private static func headroomMB() -> Int { Int(os_proc_available_memory()) / 1_048_576 }

    /// Which release and how bad the session has been — appended to every anomaly line. Media position is
    /// deliberately absent: wall-clock session age preserves event ordering without publishing progress.
    private func context() -> String {
        let secs = startedAt.map { Int(Date().timeIntervalSince($0)) }
        return " · \(label) · \(secs.map(String.init) ?? "?")s in · \(underruns)u/\(reconnects)r"
    }

    /// On a stall, ask whether the SOURCE HOST is still answering at all. This is the fact the logs kept
    /// missing: an underrun reading `bitrate 0.0 Mbps · net 1362 Mbps` says the engine's own loopback was
    /// fast while no media arrived, which cannot distinguish an addon/debrid stall upstream from a problem
    /// on the device. A cheap HEAD against the origin root separates them — and deliberately not against
    /// the media URL, which would open a second connection the source may refuse.
    private func probeOrigin() {
        guard let origin, lastProbe.map({ Date().timeIntervalSince($0) > Self.probeInterval }) ?? true else { return }
        lastProbe = Date()
        let started = Date()
        let log = self.log
        Task {
            var request = URLRequest(url: origin)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 5
            let ms = { Int(Date().timeIntervalSince(started) * 1000) }
            do {
                let (_, response) = try await URLSession.uncached.data(for: request)
                let code = response.statusCode
                log.warning(.player, "⚠︎ stall probe: origin answered \(code) in \(ms()) ms")
            } catch {
                // The error's text carries the probed URL; its numeric URLError code is a bounded fact.
                let code = (error as? URLError).map { " (\($0.code.rawValue))" } ?? ""
                log.warning(.player, "⚠︎ stall probe: origin UNREACHABLE after \(ms()) ms\(code)")
            }
        }
    }

    /// scheme://host:port/ — everything identifying (path, query, token) dropped.
    private static func originRoot(_ url: URL) -> URL? {
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comps?.path = "/"
        comps?.query = nil
        comps?.fragment = nil
        return comps?.url
    }

    private func format(_ t: PlaybackTelemetry) -> String {
        var parts: [String] = []
        if let b = t.bitrateMbps { parts.append("bitrate \(f1(b)) Mbps") }
        if let tp = t.throughputMbps { parts.append("net \(f1(tp)) Mbps") }
        if let buf = t.bufferSeconds { parts.append("buf \(f1(buf))s") }
        if let df = t.droppedFrames, df > 0 { parts.append("dropped \(df)") }
        if let g = t.avSyncGapMs { parts.append("A/V \(f0(g)) ms") }
        if t.audioBridging == true { parts.append("audio-bridge") }
        return parts.isEmpty ? "(no telemetry yet)" : parts.joined(separator: " · ")
    }
    private func f1(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) } ?? "—" }
    private func f0(_ v: Double?) -> String { v.map { String(format: "%.0f", $0) } ?? "—" }
}
