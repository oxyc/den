import DenKit
import Foundation

/// A source that never starts: the resume read-ahead notice and the viewer's ways out of it — split from
/// `PlayerModel+Stall` so that file stays about a stream in progress that has stopped.
extension PlayerModel {
    /// Resuming into a source that can't serve byte ranges: the reader has to work through the file to
    /// reach the resume point, so bytes pour in at full speed while not one frame appears. Measured on
    /// device at 53.7 Mbps with the playhead parked at 1076s — about 1.2 GB, three minutes, of downloading
    /// before anything could be shown, behind a spinner that said none of it.
    ///
    /// Only claimed once a source has had time to start normally, and only while it has never started,
    /// so it can never cover a picture.
    var isReadingAheadToResume: Bool {
        // Keyed on the engine's own `seeking`, not on a missing first frame: the engine reports a frame as
        // ready (`frame=true`) while the picture never appears, so that term was never true and the notice
        // could never show. The real signature is a seek that stays open with the playhead parked at the
        // resume point — measured as `stall=seeking startAt=1366s` with the playhead at 1372s and 40+ Mbps
        // pouring in.
        // A source that hasn't started, whether or not it is resuming. Restricting this to resumes left a
        // bare spinner for the case that resumes at 0 — and the frame-based watchdog can't cover it either,
        // since the engine reports a first frame as ready while nothing is on screen.
        ResumePolicy.shouldOfferStuckPrompt(
            .init(dismissed: stuckNoticeDismissed, sourceEverPlayed: sourceEverPlayed,
                  isPaused: state == .paused, sinceLoad: Date().timeIntervalSince(loadStartedAt),
                  sincePlayheadMoved: Date().timeIntervalSince(playheadMovedAt)),
            limits: .init(afterLoad: Self.readAheadNoticeDelay, afterPlayheadMoved: Self.stuckPromptStillFor))
    }

    /// How long a source gets before Den suggests it isn't starting.
    ///
    /// 12s was tuned against a dead source and proved far too impatient for a healthy large one: a 5.5 GB
    /// 4K release took ~15s to produce its first frame, so the prompt appeared over a stream that was
    /// simply still opening, then withdrew itself once the picture arrived. Interrupting good playback is
    /// worse than a few more seconds of spinner.
    static var readAheadNoticeDelay: TimeInterval { 25 }

    /// Abandon the resume point and start the source from its beginning — which needs no read-through and
    /// begins immediately. The way out of a wait the viewer never chose.
    func playFromStart() async {
        log.info(.player, "starting source \(index) from the beginning instead of reading ahead to its resume point")
        await load(index: index, resumeAt: 0)
    }

    /// Raise or clear the resume read-ahead notice, and keep its elapsed counter ticking.
    func updateReadAheadNotice() {
        let readAhead = isReadingAheadToResume
        if readAhead != readingAheadToResume {
            setReadingAhead(readAhead)
            log.info(.player, "stuck-source prompt \(readAhead ? "shown" : "cleared") "
                     + "(this load \(effectiveStartAt > 0 ? "resumed" : "started from the beginning"))")
        }
        guard readAhead else { readAheadTickedAt = nil; return }
        setReadAheadSeconds(Int(Date().timeIntervalSince(loadStartedAt)))
        setReadAheadRemaining(estimateReadAheadRemaining())
    }

    /// How much longer the read-ahead has to run, from what has actually been measured.
    ///
    /// Everything needed is known: the release's SIZE, its RUNTIME, and the point being resumed to give
    /// the bytes that must be read; throughput integrated over the wait gives how many have arrived and
    /// how fast. So this is measured, not invented — the objection to a countdown was to guessing a rate,
    /// and nothing here guesses one. nil whenever a term is missing (an addon that reports no size, a
    /// duration not yet resolved), and the notice then shows elapsed alone.
    private func estimateReadAheadRemaining() -> String? {
        let now = Date()
        // The origin's rate, not the engine's `bitrateMbps` (media the playhead crossed, not bytes delivered).
        if let last = readAheadTickedAt, let mbps = playbackSession.arrivingMbps, mbps > 0 {
            readAheadBytes += mbps * 125_000 * now.timeIntervalSince(last)   // Mbit/s → bytes/s
        }
        readAheadTickedAt = now
        guard let size = sizes[candidates[index]], size > 0, progress.duration > 0 else { return nil }
        let needed = Double(size) * (effectiveStartAt / progress.duration)
        let elapsed = now.timeIntervalSince(loadStartedAt)
        guard elapsed > 5, readAheadBytes > 0 else { return nil }
        let rate = readAheadBytes / elapsed                                   // bytes/s, averaged
        let remaining = (needed - readAheadBytes) / rate
        // A stalled read makes the averaged rate collapse, and dividing by it produces a confident,
        // ridiculous figure — it read "25 min left" for a source that was receiving nothing at all. An
        // estimate that large is not an estimate, so say nothing and let the elapsed counter stand.
        guard remaining.isFinite, remaining > 0, remaining < 900 else { return nil }
        if remaining < 60 { return "Less than a minute left" }
        return "About \(Int((remaining / 60).rounded())) min left"
    }

    /// Give up on a source that never started and try the next one, at the viewer's request rather than
    /// after the ladder's own long patience.
    func trySourceAfterStall() async {
        guard let next = fallbackIndex() ?? lighterFallbackIndex() else {
            log.warning(.player, "no other source to try")
            return
        }
        log.info(.player, "viewer asked for another source after a stuck start")
        noteSourceNeverPlayed()
        await load(index: next)
    }

    /// Remember that this release never produced a picture, so it stops being offered first.
    ///
    /// Only when nothing was ever drawn AND the playhead never got anywhere: a source abandoned partway
    /// through a watch is a different thing entirely, and marking it would punish releases that work.
    func noteSourceNeverPlayed() {
        guard ResumePolicy.neverPlayed(everRenderedAFrame: everRenderedAFrame, playhead: progress.time,
                                       startedAt: effectiveStartAt) else { return }
        StalledSourceStore.remember(currentStreamIdentity)
    }
}
