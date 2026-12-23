import DenKit
import Foundation

/// Seeking and skipping — the transport actions the player chrome calls, split out of `PlayerModel` so
/// that file stays about source selection and playback state. Each one moves the playhead optimistically
/// and holds it briefly, so the progress pump can't snap it back while the seek is still landing.
extension PlayerModel {
    /// Absolute seek used by system media controls. It deliberately shares Den's optimistic progress and
    /// stall-recovery bookkeeping with the in-app controls.
    func seek(toSeconds seconds: TimeInterval) {
        guard let backend else { return }
        let target = progress.duration > 0 ? min(max(0, seconds), progress.duration) : max(0, seconds)
        noteSeek(to: target)
        Task { await backend.seek(to: target) }
    }

    /// A seek performed by the UIKit transport. Publish its target immediately so the model, persistence,
    /// scrobbling and the decoder all describe the same playhead while the actual seek is still landing.
    func noteSeek(to target: Double) {
        let clamped = progress.duration > 0 ? min(max(0, target), progress.duration) : max(0, target)
        progress = PlaybackProgress(time: clamped, duration: progress.duration)
        lastSeekTarget = clamped
        lastSeekAt = Date()
        lastAdvanceAt = Date()
        holdProgressUntil = Date().addingTimeInterval(0.8)
    }

    /// Seek forward (+) or back (−) by `seconds`. Clamps to the end only when the duration
    /// is known — many streams (Cobalt trailer tunnels) don't report one, but still seek.
    func skip(by seconds: Double) {
        guard let backend else { return }
        var target = max(0, progress.time + seconds)
        if progress.duration > 0 { target = min(target, progress.duration) }
        progress = PlaybackProgress(time: target, duration: progress.duration)
        holdProgressUntil = Date().addingTimeInterval(0.8)   // don't let the pump snap it back mid-seek
        lastSeekAt = Date()
        lastSeekTarget = target
        Task { await backend.seek(to: target) }
    }

    func seek(toFraction fraction: Double) {
        guard let backend, progress.duration > 0 else { return }
        let target = max(0, min(progress.duration, fraction * progress.duration))
        progress = PlaybackProgress(time: target, duration: progress.duration)
        holdProgressUntil = Date().addingTimeInterval(0.8)
        lastSeekAt = Date()
        lastSeekTarget = target
        Task { await backend.seek(to: target) }
    }

    /// Re-issue a seek whose refill has stopped growing: the range read under it is stuck, and waiting out
    /// the whole seek patience only delays the same outcome. Bounded, since every seek restarts the engine's
    /// producer. Driven from the stall watchdog while the engine reports `seeking`.
    func reissueSeekIfRefillStuck() {
        let buffered = lastTelemetry?.bufferSeconds ?? 0
        if buffered > seekRefillBuffer + 0.5 {
            seekRefillBuffer = buffered
            seekRefillGrewAt = Date()
        }
        // A seek the transport made (AVKit's scrub) carries no target here, and `progress.time` still holds the
        // position it started from: re-issuing to that snaps a long scrub back to where it began. Only a seek Den
        // itself issued knows where it was going.
        guard let target = lastSeekTarget,
              StallPolicy.shouldReissueSeek(refillStalledFor: Date().timeIntervalSince(seekRefillGrewAt),
                                            reissued: seekReissues),
              let backend else { return }
        seekReissues += 1
        seekRefillGrewAt = Date()
        log.warning(.player, "seek refill stopped growing at \(String(format: "%.1f", buffered))s buffered — "
                    + "re-issuing the seek (\(seekReissues)/2)")
        Task { await backend.seek(to: target) }
    }

    /// Recompute `activeSkip` from its inputs, writing it only when it changes — the screen observes it, and
    /// it changes a few times an episode while its inputs change on every progress tick.
    func refreshActiveSkip() {
        let segment = skipUnderPlayhead()
        if segment != activeSkip { activeSkip = segment }
    }

    /// The skip segment under the playhead, if any (`AutoSkipPolicy.active`).
    private func skipUnderPlayhead() -> SkipSegment? {
        let chapters = (backend as? AetherBackend)?.engine.mediaChapters
            .map { (name: $0.name, start: $0.startSeconds) } ?? []
        return AutoSkipPolicy.active(in: skipSegments, chapters: chapters, time: progress.time,
                                     duration: progress.duration, allowsEndSkip: allowsEndSkip)
    }

    /// Jump just past the active skip segment — the Skip button action.
    func skipActiveSegment() {
        guard backend != nil, let segment = activeSkip else { return }
        autoSkipPrompt = nil
        perform(autoSkipPolicy.skipped(segment, duration: progress.duration, now: .now), of: segment)
    }

    /// Carry out a skip, from the button or the countdown. Credits that run to the last frame finish the title: a
    /// seek there is never served (the engine defers it, playback rolls on through the credits, and the stall ladder
    /// spends a minute re-issuing it), so it takes the natural-end path, which marks it watched and hands over to
    /// the next episode.
    func perform(_ skip: AutoSkipPolicy.Skip, of segment: SkipSegment) {
        guard let backend else { return }
        switch skip {
        case .finish:
            log.info(.player, SkipSegmentDiagnostics.skipAction(kind: segment.kind, outcome: .finishAtEnd))
            finished = true
        case .seek(let target):
            progress = PlaybackProgress(time: target, duration: progress.duration)
            holdProgressUntil = Date().addingTimeInterval(0.8)
            lastSeekAt = Date()
            lastSeekTarget = target
            Task { await backend.seek(to: target) }
        }
    }

    /// Leave this segment playing after the auto-skip countdown was shown. The ordinary transport-bar Skip
    /// action remains available; cancelling only suppresses automation for this kind for the current play.
    func cancelAutoSkip() {
        guard let prompt = autoSkipPrompt else { return }
        autoSkipPolicy.cancel()
        autoSkipPrompt = nil
        log.info(.player, SkipSegmentDiagnostics.skipAction(kind: prompt.segment.kind, outcome: .autoCancelled))
    }
}
