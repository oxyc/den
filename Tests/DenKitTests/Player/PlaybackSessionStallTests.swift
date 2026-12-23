import Foundation
import Testing
@testable import DenKit

/// The mid-playback stall ladder both players perform (`PlaybackSession.stalled`): wait, wait out a full buffer,
/// reload in place, move once to a release that fits, or give up.
@Suite("Playback session: mid-playback stalls")
struct PlaybackSessionStallTests {
    private static let mib = 1_048_576
    private static let runtime: TimeInterval = 58 * 60

    private static func frozen(_ seconds: TimeInterval, reported: PlaybackStall? = nil, arriving: Bool? = false,
                               software: Bool = false, buffer: Double? = nil, rendered: Bool = true,
                               playhead: TimeInterval = 600, startedAt: TimeInterval = 0)
        -> PlaybackSession.StallObservation {
        .init(frozenFor: seconds, reported: reported, arriving: arriving, softwareDecode: software,
              bufferSeconds: buffer, everRenderedAFrame: rendered, playhead: playhead, startedAt: startedAt)
    }

    private static func ready(_ count: Int) -> PlaybackSession {
        PlaybackSession(candidates: Array(repeating: .init(isReady: true), count: count))
    }

    @Test("a freeze shorter than its patience is watched, and the patience grows as the list runs out")
    func patienceScalesWithWhatIsLeft() {
        var deep = Self.ready(3)
        #expect(deep.stallPatience(Self.frozen(0)) == 8, "a dry pipe with two releases behind it")
        #expect(deep.stalled(Self.frozen(7.9)).step == .watch)
        #expect(deep.stallPatience(Self.frozen(0, arriving: true)) == 30, "bytes still arriving: a slow rebuffer")
        #expect(deep.stallPatience(Self.frozen(0, reported: .rebuffering)) == 90, "a confirmed rebuffer waits longest")
        let alone = Self.ready(1)
        #expect(alone.stallPatience(Self.frozen(0)) == 32, "the stream in hand is the only one there is")
    }

    @Test("a freeze over a full buffer is waited out, announced once, and only for a minute")
    func fullBufferIsWaitedOut() {
        var session = Self.ready(3)
        #expect(session.stalled(Self.frozen(20, buffer: 240)).step == .waitOutBufferedFreeze(first: true))
        #expect(session.stalled(Self.frozen(30, buffer: 240)).step == .waitOutBufferedFreeze(first: false))
        #expect(session.stalled(Self.frozen(61, buffer: 240)).step == .reload(attempt: 1),
                "past the bound it is a stall like any other")
    }

    @Test("reloads in place twice, then moves once to the next release; past the budget the stream is nursed")
    func reloadsThenOneSwitch() {
        var session = Self.ready(3)
        #expect(session.stalled(Self.frozen(9)).step == .reload(attempt: 1))
        #expect(session.stalled(Self.frozen(9)).step == .reload(attempt: 2))
        let moved = session.stalled(Self.frozen(9))
        #expect(moved == .init(.next(1)), "a release that played is not remembered as stalled")
        #expect(session.speedSwitches == 1)

        // The next release stalls too: the one switch is spent, so it is nursed in place like a lone source.
        session.move(to: 1)
        for attempt in 1...6 {
            #expect(session.stalled(Self.frozen(60)).step == .reload(attempt: attempt))
        }
        #expect(session.stalled(Self.frozen(60)).step == .end(.stalled))
        #expect(session.index == 1, "no second switch for slowness")
    }

    @Test("a moving playhead gives the reload budget back, and so does a new load")
    func recoveryResetsTheBudget() {
        var session = Self.ready(2)
        #expect(session.stalled(Self.frozen(17)).step == .reload(attempt: 1))
        #expect(session.stalled(Self.frozen(17)).step == .reload(attempt: 2))
        session.playheadMoved()
        #expect(session.stalled(Self.frozen(17)).step == .reload(attempt: 1))
        session.move(to: 0)
        #expect(session.stalled(Self.frozen(17)).step == .reload(attempt: 1))
    }

    @Test("a confirmed rebuffer with somewhere to go moves on instead of reloading a healthy connection")
    func rebufferSkipsReloads() {
        var session = Self.ready(2)
        #expect(session.stalled(Self.frozen(181, reported: .rebuffering)) == .init(.next(1)))
        var alone = Self.ready(1)
        #expect(alone.stalled(Self.frozen(481, reported: .rebuffering)).step
            == .reload(attempt: 1), "with nowhere to go the reload is the only patience left")
    }

    @Test("a decoder that can't keep up is never reloaded: it moves on, or says so")
    func decodeBoundSkipsReloads() {
        let starved = Self.frozen(31, reported: PlaybackStall.none, arriving: true, software: true)
        var session = Self.ready(2)
        #expect(session.stalled(starved) == .init(.next(1), decodeBound: true))
        var alone = Self.ready(1)
        #expect(alone.stalled(starved) == .init(.end(.decodeTooSlow), decodeBound: true))
    }

    @Test("with a measured rate, the move only lands on a release that fits it; otherwise the stream is nursed")
    func onlyOntoAFit() {
        var heavy = PlaybackSession(candidates: [.init(isReady: true, sizeBytes: 10_000 * Self.mib),
                                                .init(isReady: true, sizeBytes: 9_000 * Self.mib)],
                                    runtime: Self.runtime, storedRates: .init(ready: 9))
        for attempt in 1...6 {
            #expect(heavy.stalled(Self.frozen(33)).step == .reload(attempt: attempt),
                    "the 9 GB release stalls at 9 Mbps too")
        }
        #expect(heavy.stalled(Self.frozen(33)).step == .end(.stalled))
        #expect(heavy.speedSwitches == 0)

        var fits = PlaybackSession(candidates: [.init(isReady: true, sizeBytes: 10_000 * Self.mib),
                                                .init(isReady: true, sizeBytes: 9_000 * Self.mib),
                                                .init(isReady: true, sizeBytes: 2_900 * Self.mib)],
                                   runtime: Self.runtime, storedRates: .init(ready: 9))
        _ = fits.stalled(Self.frozen(9))
        _ = fits.stalled(Self.frozen(9))
        #expect(fits.stalled(Self.frozen(9)).step == .next(2))
    }

    @Test("a release left without ever drawing a frame or getting anywhere is remembered as stalled")
    func neverPlayedIsMarked() {
        var session = Self.ready(2)
        #expect(session.stalled(Self.frozen(181, reported: .rebuffering, rendered: false, playhead: 1_210,
                                            startedAt: 1_200))
            == .init(.next(1), marksStalled: true))
        var played = Self.ready(2)
        #expect(played.stalled(Self.frozen(181, reported: .rebuffering, rendered: false, playhead: 1_260,
                                           startedAt: 1_200))
            == .init(.next(1)), "a minute of playhead is a release that played")
    }
}
