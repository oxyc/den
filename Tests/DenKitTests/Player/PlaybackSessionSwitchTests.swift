import Foundation
import Testing
@testable import DenKit

/// "Don't switch streams like crazy": one switch for slowness per session, only onto a release that
/// fits the measured rate, never back to a release already loaded, and patience for a source that is filling.
@Suite("Playback session: fewer switches")
struct PlaybackSessionSwitchTests {
    private static let mib = 1_048_576
    private static let runtime: TimeInterval = 58 * 60

    /// Twenty cached releases, 587–10 864 MiB, best-ranked first, as on the Dexter evening.
    private static func dexter() -> PlaybackSession {
        let sizes = [10_459, 10_864, 6_502, 9_800, 10_100, 8_400, 3_706, 2_900, 2_400, 2_100,
                     1_900, 1_800, 1_700, 1_500, 1_400, 1_300, 1_200, 1_000, 800, 587]
        return PlaybackSession(candidates: sizes.map { .init(isReady: true, sizeBytes: $0 * mib) }, runtime: runtime)
    }

    /// Replays the evening against a link that delivers ~9 Mbps: a picture after at most two loads, never on a
    /// release the rate can't carry, never on one loaded before.
    @Test("a 9 Mbps link reaches a playing picture in two loads")
    func dexterReplay() {
        var session = Self.dexter()
        var loads = [session.index]
        session.opened(originBytes: 0, at: 0)
        let measured = session.originDelivered(bytes: 22_500_000, at: 20, duration: Self.runtime)
        #expect(measured == 9)
        let next = session.shortfallSwitch(measured: 9, duration: Self.runtime)
        #expect(next == 7, "the best-ranked release under ~3.3 GB: the 2.9 GB 1080p")
        if let next { session.move(to: next); loads.append(next) }

        // Whatever happens on the second release, no further move for slowness: the viewer has the list.
        #expect(session.speedTarget() == nil)
        #expect(session.switchForSpeed() == nil)
        #expect(session.shortfallSwitch(measured: 1, duration: Self.runtime) == nil)
        #expect(loads.count == 2)
    }

    /// Pausing must not count as a stall. A paused engine may stop reading
    /// (the software path parks its demuxer), so a startup window that held a pause would measure the pause.
    @Test("a pause in the first seconds is not a slow link: the startup judgement waits it out")
    func pauseIsNotAShortfall() {
        var session = Self.dexter()
        session.opened(originBytes: 0, at: 0)
        // 5 s at a full 32 Mbps, then paused for a minute with nothing read.
        #expect(session.originDelivered(bytes: 20_000_000, at: 5, duration: Self.runtime) == nil)
        #expect(session.originDelivered(bytes: 20_000_000, at: 30, duration: Self.runtime, paused: true) == nil)
        #expect(session.originDelivered(bytes: 20_000_000, at: 65, duration: Self.runtime, paused: true) == nil)
        // Resumed: unjudged inside the new window, and judged on what arrived since the pause (32 Mbps: no shortfall).
        #expect(session.originDelivered(bytes: 40_000_000, at: 70, duration: Self.runtime) == nil)
        #expect(session.originDelivered(bytes: 100_000_000, at: 85, duration: Self.runtime) == nil)
        #expect(session.planningMbps == nil, "no shortfall recorded")
        #expect(session.maySwitchForSpeed, "nothing was spent")

        // Without the pause flag the same bytes read as ~2 Mbps over 65 s.
        var unpaused = Self.dexter()
        unpaused.opened(originBytes: 0, at: 0)
        #expect(unpaused.originDelivered(bytes: 20_000_000, at: 65, duration: Self.runtime) != nil)
    }

    @Test("a shortfall close to what the release needs is buffered, not switched")
    func closeShortfallIsBuffered() {
        var session = Self.dexter()
        // ~25 Mbps needed; 22 is within the buffered share.
        #expect(session.shortfallSwitch(measured: 22, duration: Self.runtime) == nil)
        #expect(session.maySwitchForSpeed, "nothing was spent")
    }

    @Test("with a measured rate, a move for slowness only lands on a release that fits it")
    func onlyOntoAFit() {
        var session = PlaybackSession(candidates: [.init(isReady: true, sizeBytes: 10_000 * Self.mib),
                                                   .init(isReady: true, sizeBytes: 9_000 * Self.mib)],
                                      runtime: Self.runtime, storedRates: .init(ready: 9))
        #expect(session.speedTarget() == nil, "the 9 GB release stalls at 9 Mbps too")
        #expect(session.switchForSpeed() == nil)
        #expect(session.maySwitchForSpeed, "nothing spent when there was nowhere to go")
        #expect(session.nextReady() == 1, "a hard failure still moves on: that release never played")
    }

    @Test("no automatic move returns to a release already loaded this session")
    func neverRevisits() {
        var session = PlaybackSession(candidates: Array(repeating: .init(isReady: true), count: 5))
        session.move(to: 3)     // the viewer picked the fourth
        session.move(to: 1)     // then went back to the second
        #expect(session.nextReady() == 2, "the third was never loaded")
        session.move(to: 2)
        #expect(session.nextReady() == 4, "the fourth already failed this session")
        #expect(session.readyAlternatives == 1)
    }

    @Test("a hard failure does not spend the budget")
    func failuresAreNotSwitches() {
        var session = PlaybackSession(candidates: Array(repeating: .init(isReady: true), count: 3))
        #expect(session.failed(nil) == .init(.next(1), condemnsCurrent: true))
        #expect(session.speedSwitches == 0)
    }

    @Test("a proving run gives the budget back")
    func provingRunForgives() {
        var session = PlaybackSession(candidates: Array(repeating: .init(isReady: true), count: 4))
        #expect(session.switchForSpeed() == 1)
        session.move(to: 1)
        #expect(!session.maySwitchForSpeed)
        session.provedItself()
        #expect(session.switchForSpeed() == 2)
    }

    @Test("a source filling its buffer earns a longer start and first-frame deadline")
    func fillingEarnsPatience() {
        var session = PlaybackSession(candidates: Array(repeating: .init(isReady: true), count: 3))
        #expect(session.hasNoFrame(elapsed: 26))
        #expect(session.hasTimedOutStarting(state: .playing, started: false, elapsed: 30))

        session.sample(originBytes: 1_000_000, bufferSeconds: 2, at: 0)
        session.sample(originBytes: 1_500_000, bufferSeconds: 2.5, at: 2)   // under the interval: not judged
        #expect(!session.isFilling)
        session.sample(originBytes: 4_000_000, bufferSeconds: 6, at: 5)
        #expect(session.isFilling)
        #expect(!session.hasNoFrame(elapsed: 26), "bytes arriving into a growing buffer is a slow start")
        #expect(!session.hasTimedOutStarting(state: .playing, started: false, elapsed: 30))
        #expect(session.hasNoFrame(elapsed: PlaybackSession.fillingDeadline + 1), "but not forever")
        #expect(session.hasTimedOutStarting(state: .playing, started: false,
                                            elapsed: PlaybackSession.fillingDeadline))

        // A buffer that stops growing — the Dexter evening's frozen `buf=8.8s` — is not filling.
        session.sample(originBytes: 4_100_000, bufferSeconds: 6, at: 10)
        #expect(!session.isFilling)
        // Unknown telemetry is never filling.
        session.sample(originBytes: nil, bufferSeconds: 9, at: 15)
        #expect(!session.isFilling)
    }

    @Test("a new load forgets the last source's filling")
    func moveResetsFilling() {
        var session = PlaybackSession(candidates: Array(repeating: .init(isReady: true), count: 2))
        session.sample(originBytes: 0, bufferSeconds: 0, at: 0)
        session.sample(originBytes: 10, bufferSeconds: 1, at: 5)
        #expect(session.isFilling)
        session.move(to: 1)
        #expect(!session.isFilling)
    }
}
