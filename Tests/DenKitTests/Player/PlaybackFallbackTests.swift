import Foundation
import Testing
@testable import DenKit

@Suite("Playback fallback (CC-06)")
struct PlaybackFallbackTests {
    @Test("advances to the next source until exhausted")
    func test_next() {
        // Everything ready → plain next-in-rank, exhausting at the end of the list.
        let allReady: (Int) -> Bool = { _ in true }
        #expect(PlaybackFallback.nextReadyIndex(after: 0, isReady: allReady, count: 3) == 1)
        #expect(PlaybackFallback.nextReadyIndex(after: 1, isReady: allReady, count: 3) == 2)
        #expect(PlaybackFallback.nextReadyIndex(after: 2, isReady: allReady, count: 3) == nil)   // exhausted
        #expect(PlaybackFallback.nextReadyIndex(after: 0, isReady: allReady, count: 1) == nil)
    }

    @Test("only .failed triggers a fallback")
    func test_shouldFallback() {
        #expect(PlaybackFallback.shouldFallback(on: .failed("x")))
        #expect(PlaybackFallback.shouldFallback(on: .playing) == false)
        #expect(PlaybackFallback.shouldFallback(on: .buffering) == false)
        #expect(PlaybackFallback.shouldFallback(on: .ended) == false)
    }

    @Test("wrong length: only when playing + short, never while buffering")
    func test_isWrongLength_floor() {
        #expect(PlaybackFallback.isWrongLength(duration: 45, state: .playing))          // takedown clip
        #expect(PlaybackFallback.isWrongLength(duration: 89, state: .playing))
        #expect(PlaybackFallback.isWrongLength(duration: 90, state: .playing) == false)  // boundary
        #expect(PlaybackFallback.isWrongLength(duration: 7200, state: .playing) == false) // a real film
        #expect(PlaybackFallback.isWrongLength(duration: 0, state: .playing) == false)   // unknown
        #expect(PlaybackFallback.isWrongLength(duration: 45, state: .buffering) == false) // not playing yet
        #expect(PlaybackFallback.isWrongLength(duration: 45, state: .loading) == false)
    }

    @Test("wrong length: a file nowhere near the title's runtime is the wrong file")
    func test_isWrongLength_againstRuntime() {
        let episode: TimeInterval = 45 * 60
        // The reported case: an 8-minute file served for a 45-minute episode. Far past the 90s floor, so
        // only the runtime comparison catches it.
        #expect(PlaybackFallback.isWrongLength(duration: 8 * 60, state: .playing, expectedRuntime: episode))
        // A real episode, and the rounding/advert slack around it, must survive.
        #expect(PlaybackFallback.isWrongLength(duration: 42 * 60, state: .playing, expectedRuntime: episode) == false)
        #expect(PlaybackFallback.isWrongLength(duration: 23 * 60, state: .playing, expectedRuntime: episode) == false)
        // An extended cut is longer, never shorter — length only ever condemns downward.
        #expect(PlaybackFallback.isWrongLength(duration: 180 * 60, state: .playing,
                                               expectedRuntime: 120 * 60) == false)
        // No runtime known ⇒ the floor alone decides, exactly as before.
        #expect(PlaybackFallback.isWrongLength(duration: 8 * 60, state: .playing, expectedRuntime: nil) == false)
        #expect(PlaybackFallback.isWrongLength(duration: 8 * 60, state: .playing, expectedRuntime: 0) == false)
    }

    @Test("end of playback: .ended near the end of a known stream, not early or mid-fallback")
    func test_isEndOfPlayback() {
        #expect(PlaybackFallback.isEndOfPlayback(state: .ended, duration: 100, time: 99))   // finished
        #expect(PlaybackFallback.isEndOfPlayback(state: .ended, duration: 100, time: 90))   // boundary 0.9
        #expect(PlaybackFallback.isEndOfPlayback(state: .ended, duration: 100, time: 40) == false)  // stopped early
        #expect(PlaybackFallback.isEndOfPlayback(state: .ended, duration: 0, time: 0) == false)     // unknown duration
        #expect(PlaybackFallback.isEndOfPlayback(state: .playing, duration: 100, time: 99) == false) // still playing
    }

    /// A truncated link ends the moment the viewer seeks past what it holds; that is not finishing the film.
    @Test("an end right after a seek, well short of the duration, is not a natural finish")
    func test_isEndOfPlayback_afterSeek() {
        #expect(!PlaybackFallback.isEndOfPlayback(state: .ended, duration: 3000, time: 2760, sinceSeek: 4))
        #expect(PlaybackFallback.isEndOfPlayback(state: .ended, duration: 3000, time: 2995, sinceSeek: 4))
        #expect(PlaybackFallback.isEndOfPlayback(state: .ended, duration: 3000, time: 2760, sinceSeek: 300))
    }

    /// Observed on a 2627s episode: the producer reached EOF, the playhead stopped on the last frame and the
    /// state never left `.playing`, so nothing finished and the stall ladder tried to reload a finished stream.
    @Test("a playhead parked at the duration finishes even when no end is ever reported")
    func test_isEndOfPlayback_frozenAtTheDuration() {
        #expect(PlaybackFallback.isEndOfPlayback(state: .playing, duration: 2627, time: 2627, frozenFor: 5))
        #expect(PlaybackFallback.isEndOfPlayback(state: .buffering, duration: 2627, time: 2626, frozenFor: 5))
        // The shape the native route actually reports: AVPlayer pauses ITSELF at EOF, so the state the
        // watchdog sees at the last frame is `.paused`. An episode ended on this and did not hand over to
        // the next one, because the caller's freeze clock was re-anchored by that very pause — see the
        // `frozenFor` note above.
        #expect(PlaybackFallback.isEndOfPlayback(state: .paused, duration: 2627, time: 2627, frozenFor: 5))
        // A viewer's own pause, however long they leave it, is not an end anywhere but at the duration.
        #expect(!PlaybackFallback.isEndOfPlayback(state: .paused, duration: 2627, time: 1200, frozenFor: 600))
        // Still moving: the last second of a stream that is playing is not an end.
        #expect(!PlaybackFallback.isEndOfPlayback(state: .playing, duration: 2627, time: 2627, frozenFor: 1))
        // Frozen well short of the end is a stall, and stays one — the truncated link this must not swallow.
        #expect(!PlaybackFallback.isEndOfPlayback(state: .playing, duration: 2627, time: 2400, frozenFor: 30))
        #expect(!PlaybackFallback.isEndOfPlayback(state: .playing, duration: 0, time: 0, frozenFor: 30))
    }

    @Test("failure responses follow the engine's classification", arguments: [
        (PlaybackFailure(kind: "sourceRateLimited", code: 429), PlaybackFallback.FailureResponse.waitForService),
        (PlaybackFailure(kind: "sourceRefused", code: 401), .condemn),
        (PlaybackFailure(kind: "sourceRefused", code: 403), .condemn),
        (PlaybackFailure(kind: "sourceRefused", code: 404), .condemn),
        (PlaybackFailure(kind: "sourceRefused", code: 410), .condemn),
        (PlaybackFailure(kind: "sourceRefused", code: 502), .skip),
        (PlaybackFailure(kind: "sourceRefused", code: 503), .skip),
        (PlaybackFailure(kind: "sourceOpenFailed", code: NSURLErrorTimedOut, domain: NSURLErrorDomain), .skip),
        (PlaybackFailure(kind: "sourceOpenFailed", code: 1, domain: "FFmpeg"), .condemn),
        (PlaybackFailure(kind: "audioBridgeProducedNoOutput"), .skip),
        (PlaybackFailure(kind: "vodSourceFailed", code: 7), .condemn),
        (PlaybackFailure(kind: "somethingNew"), .condemn),
    ])
    func test_failureResponse(failure: PlaybackFailure, expected: PlaybackFallback.FailureResponse) {
        #expect(PlaybackFallback.response(to: failure) == expected)
    }

    @Test("an unclassified failure keeps condemning, as before")
    func test_failureResponse_unclassified() {
        #expect(PlaybackFallback.response(to: nil) == .condemn)
    }

    @Test("only underruns inside the window count")
    func test_recentUnderruns() {
        let now = Date(timeIntervalSince1970: 10_000)
        let times = [now - 3000, now - 900, now - 500, now - 10]
        #expect(PlaybackFallback.recentUnderruns(times, now: now, window: 600) == [now - 500, now - 10])
    }

    @Test("stall: loading/buffering past the timeout, not once playing/failed")
    func test_isStalled() {
        #expect(PlaybackFallback.isStalled(state: .buffering, elapsed: 30))
        #expect(PlaybackFallback.isStalled(state: .loading, elapsed: 45))
        #expect(PlaybackFallback.isStalled(state: .buffering, elapsed: 29) == false)  // not yet
        #expect(PlaybackFallback.isStalled(state: .playing, elapsed: 60) == false)    // progressed
        #expect(PlaybackFallback.isStalled(state: .failed("x"), elapsed: 60) == false) // handled elsewhere
    }

    @Test("post-confirm stall: frozen at/after the timeout")
    func test_isPostConfirmStall() {
        #expect(PlaybackFallback.isPostConfirmStall(playheadFrozenFor: 8))         // boundary
        #expect(PlaybackFallback.isPostConfirmStall(playheadFrozenFor: 20))
        #expect(PlaybackFallback.isPostConfirmStall(playheadFrozenFor: 7.9) == false)
        #expect(PlaybackFallback.isPostConfirmStall(playheadFrozenFor: 0) == false)
        #expect(PlaybackFallback.isPostConfirmStall(playheadFrozenFor: 3, timeout: 3))  // custom timeout
    }

    @Test("stall timeout: patient while data still arrives, tight once the pipe goes dry")
    func test_stallTimeout_networkGated() {
        // Pipe dry (dead link / decoder freeze) → the tight window, so a genuine stall recovers promptly.
        #expect(PlaybackFallback.stallTimeout(networkActive: false) == 8)
        // Data still flowing (a slow 4K remux (re)buffering) → the long window, so it isn't reconnected/skipped
        // out from under a source that's about to catch up.
        #expect(PlaybackFallback.stallTimeout(networkActive: true) == 30)
        // A stream frozen for 12s reads as a stall only when the pipe is dry, not while it's still fetching.
        #expect(PlaybackFallback.isPostConfirmStall(
            playheadFrozenFor: 12, timeout: PlaybackFallback.stallTimeout(networkActive: false)))
        #expect(PlaybackFallback.isPostConfirmStall(
            playheadFrozenFor: 12, timeout: PlaybackFallback.stallTimeout(networkActive: true)) == false)
    }

    @Test("stall ladder: reload up to the bound, then next source, then error (VX-07 AC4)")
    func test_stallRecovery_ladder() {
        var r = PlaybackFallback.StallRecovery(maxReloads: 2)
        #expect(r.nextAction(hasNextSource: true) == .reload)   // 1st
        #expect(r.reloadAttempts == 1)
        #expect(r.nextAction(hasNextSource: true) == .reload)   // 2nd
        #expect(r.reloadAttempts == 2)
        #expect(r.nextAction(hasNextSource: true) == .nextSource)   // budget spent → escalate
        #expect(r.nextAction(hasNextSource: true) == .nextSource)   // still escalates while sources remain
    }

    @Test("stall ladder: with nowhere to escalate, keep reloading well past the normal budget")
    func test_stallRecovery_aloneKeepsTrying() {
        var r = PlaybackFallback.StallRecovery(maxReloads: 2, maxReloadsAlone: 6)
        // The escalation the small budget exists to reach isn't available, so spending it and erroring
        // would end the film over a slow pipe. Nurse the only source instead.
        for _ in 0..<6 { #expect(r.nextAction(hasNextSource: false) == .reload) }
        #expect(r.nextAction(hasNextSource: false) == .error)   // genuinely dead → say so
    }

    @Test("stall ladder: reloads exhausted AND no source left → error")
    func test_stallRecovery_exhaustedNoSource() {
        var r = PlaybackFallback.StallRecovery(maxReloads: 1, maxReloadsAlone: 1)
        #expect(r.nextAction(hasNextSource: false) == .reload)  // still tries an in-place reload first
        #expect(r.nextAction(hasNextSource: false) == .error)   // nothing left
    }

    @Test("stall ladder: when a reload can't help, skip the in-place rungs entirely")
    func test_stallRecovery_reloadCannotHelp() {
        // Decode starvation: the bytes are arriving and the frames still aren't. Reloading re-fetches a
        // transport that was never the problem, so it must not cost the viewer a single "Reconnecting…".
        var r = PlaybackFallback.StallRecovery(maxReloads: 2, maxReloadsAlone: 6)
        #expect(r.nextAction(hasNextSource: true, reloadCanHelp: false) == .nextSource)
        #expect(r.reloadAttempts == 0)   // no budget spent on a rung that can't work
        // Nothing to switch to → say so rather than nurse a release this device can't decode.
        var alone = PlaybackFallback.StallRecovery()
        #expect(alone.nextAction(hasNextSource: false, reloadCanHelp: false) == .error)
    }

    @Test("patience: a skip only earns its cost when there is somewhere to skip to")
    func test_patience() {
        #expect(PlaybackFallback.patience(alternatives: 0) == 4)   // the only source — wait it out
        #expect(PlaybackFallback.patience(alternatives: 1) == 2)
        #expect(PlaybackFallback.patience(alternatives: 2) == 1)   // a deep list — move on promptly
        #expect(PlaybackFallback.patience(alternatives: 12) == 1)
    }

    @Test("stall ladder: recovery resets the reload budget")
    func test_stallRecovery_recovered() {
        var r = PlaybackFallback.StallRecovery(maxReloads: 2)
        _ = r.nextAction(hasNextSource: true)
        _ = r.nextAction(hasNextSource: true)
        #expect(r.reloadAttempts == 2)
        r.recovered()
        #expect(r.reloadAttempts == 0)
        #expect(r.nextAction(hasNextSource: true) == .reload)   // fresh budget after playing again
    }

    // MARK: - Health escape (buffer underruns)

    @Test("a drain during steady playback counts")
    func test_underrun_steadyPlayback() {
        #expect(PlaybackFallback.countsAsUnderrun(
            bufferSeconds: 0.1, alreadyStarved: false, sinceSeek: .infinity))
    }

    @Test("a drain just after a seek does NOT count — scrubbing always empties the buffer")
    func test_underrun_afterSeekIsExempt() {
        // The regression this guards: four ordinary scrubs used to retire a stream that was playing
        // perfectly, because each seek drained the buffer and each drain counted toward the escape.
        #expect(!PlaybackFallback.countsAsUnderrun(
            bufferSeconds: 0.1, alreadyStarved: false, sinceSeek: 1, seekGrace: 5))
        #expect(!PlaybackFallback.countsAsUnderrun(
            bufferSeconds: 0.1, alreadyStarved: false, sinceSeek: 4.9, seekGrace: 5))
    }

    @Test("once the seek has settled, a drain counts again")
    func test_underrun_afterGraceCounts() {
        #expect(PlaybackFallback.countsAsUnderrun(
            bufferSeconds: 0.1, alreadyStarved: false, sinceSeek: 5.1, seekGrace: 5))
    }

    @Test("one continuous starve is one underrun, not one per telemetry sample")
    func test_underrun_risingEdgeOnly() {
        #expect(!PlaybackFallback.countsAsUnderrun(
            bufferSeconds: 0.1, alreadyStarved: true, sinceSeek: .infinity))
    }

    @Test("a healthy buffer never counts", arguments: [0.5, 1.0, 30.0])
    func test_underrun_healthyBuffer(seconds: Double) {
        #expect(!PlaybackFallback.countsAsUnderrun(
            bufferSeconds: seconds, alreadyStarved: false, sinceSeek: .infinity))
    }

    @Test("unknown buffer telemetry never escalates")
    func test_underrun_nilBuffer() {
        // nil means "no reading", not "empty" — escalating on missing telemetry would drop sources
        // on any engine that doesn't report a buffer level.
        #expect(!PlaybackFallback.countsAsUnderrun(
            bufferSeconds: nil, alreadyStarved: false, sinceSeek: .infinity))
    }
}
