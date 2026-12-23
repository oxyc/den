import DenKit
import Foundation

/// What a whole playback session tells the performance report (`PerformanceAudit`). Unlike the telemetry logger's
/// own counters, which start over with every source, this spans the session: fallbacks, debrid waits and seeks.
struct PlaybackPerformanceSession {
    var attempts = 0
    var waitSeconds: TimeInterval = 0
    var playedAFrame = false
    /// The seek (`lastSeekAt`) already timed, or dropped because a pause made its time meaningless.
    var seekTimed = Date.distantPast
    var seekCount = 0
    var seekTotalMs = 0
    var seekLongestMs = 0
    /// Den's marks for the start-phases line; the engine's come from the backend at the first frame. Kept for
    /// the session, like the rest: the `den` phase covers every source tried before the one that played.
    var startPhases = PlaybackStartPhases()
}

/// The performance report's view of a playback session — split from `PlayerModel` so that file stays about
/// driving the engine. One first-frame event with where the start went, and one end event per session.
extension PlayerModel {
    /// A seek is done when the picture moves on from where it was aimed, after the optimistic hold. A pause
    /// before that drops it: its time would be the pause.
    func noteSeekPerformance(paused: Bool) {
        guard lastSeekAt > telemetryLogger.session.seekTimed else { return }
        if paused {
            telemetryLogger.session.seekTimed = lastSeekAt
            return
        }
        guard Date() >= holdProgressUntil, let target = lastSeekTarget, progress.time > target + 0.25 else { return }
        telemetryLogger.session.seekTimed = lastSeekAt
        let milliseconds = Perf.milliseconds(Duration.seconds(Date().timeIntervalSince(lastSeekAt)))
        telemetryLogger.session.seekCount += 1
        telemetryLogger.session.seekTotalMs += milliseconds
        telemetryLogger.session.seekLongestMs = max(telemetryLogger.session.seekLongestMs, milliseconds)
    }

    /// The first frame, with where the time went: waiting for the debrid, and the engine opening the source that
    /// played. The rest of `totalMs` is earlier sources that failed.
    func reportFirstFrame(totalMs: Int) {
        telemetryLogger.session.playedAFrame = true
        var facts = sessionFacts()
        facts.waitMs = UInt32(clamping: Int(telemetryLogger.session.waitSeconds * 1000))
        facts.openMs = UInt32(clamping: Perf.milliseconds(Duration.seconds(Date().timeIntervalSince(loadStartedAt))))
        PerformanceAudit.report(journey: .playback, stage: .firstFrame, route: .player, durationMs: totalMs,
                                playback: facts)
    }

    /// `perf: play: start phases` — the first frame's time split into Den, the engine's open, the display
    /// switch and the first segment (`PlaybackStartPhases`), from Den's marks and the engine's checkpoints.
    func logStartPhases(started: ContinuousClock.Instant, firstFrame: ContinuousClock.Instant) {
        var phases = telemetryLogger.session.startPhases
        if let aether = backend as? AetherBackend {
            phases.probed = aether.reached(.streamsProbed)
            phases.sessionBuilt = aether.reached(.sessionConstructed)
        }
        let waited = telemetryLogger.session.waitSeconds
        if waited > 0 { phases.waitMs = Int(waited * 1000) }
        log.info(.perf, phases.line(started: started, firstFrame: firstFrame))
    }

    /// One event as the session ends, whether it played, failed, or was left while still waiting. `health` is
    /// the telemetry logger's summary of the last source, nil when none ever started.
    @discardableResult
    func reportPerformance(_ health: PerformanceAudit.Playback?) -> PerformanceAudit.Playback? {
        let session = telemetryLogger.session
        // `start()` arms the first-frame timing and metric-worthy evidence clears it, so neither means no session ran.
        guard firstFrameTiming != nil || session.playedAFrame else { return nil }
        firstFrameTiming = nil
        var facts = health ?? PerformanceAudit.Playback()
        let merged = sessionFacts()
        facts.attempts = merged.attempts
        facts.decode = merged.decode
        facts.cached = merged.cached
        if session.seekCount > 0 {
            facts.seeks = [session.seekCount, session.seekTotalMs, session.seekLongestMs].map { UInt32(clamping: $0) }
        }
        if case .failed(let reason) = state {
            facts.outcome = .error
            facts.failure = Self.failure(reason)
            FailureAudit.report(operation: .playback, kind: .other,
                                generation: UInt32(clamping: generation),
                                errorClass: .mediaError, module: .player)
        } else if !session.playedAFrame {
            facts.outcome = .abandoned
        }
        PerformanceAudit.report(journey: .playback, stage: .ended, route: .player, playback: facts)
        telemetryLogger.session = PlaybackPerformanceSession()
        return facts
    }

    private func sessionFacts() -> PerformanceAudit.Playback {
        var facts = PerformanceAudit.Playback()
        facts.attempts = UInt32(clamping: telemetryLogger.session.attempts)
        facts.decode = lastTelemetry?.softwareDecode.map { $0 ? .software : .hardware }
        if candidates.indices.contains(index) {
            facts.cached = !measurementNeedsPreparation.contains(candidates[index])
        }
        return facts
    }

    /// The player's failure reasons (`PlaybackSession.EndReason.logName`) as the report's closed set.
    static func failure(_ reason: String) -> PerformanceAudit.Failure {
        switch reason {
        case "no playable source", "did not start", "release unavailable": .noSource
        case "source service unreachable": .sourceUnreachable
        case "source rate-limited": .rateLimited
        case "player engine unavailable": .engineUnavailable
        default: .other
        }
    }
}
