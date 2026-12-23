import Foundation
import Testing
@testable import DenKit

/// "Let it buffer": after an underrun on a link a little short of the release, the
/// picture is held until the lead covers the shortfall, instead of resuming on a few seconds and stalling again.
/// The first pick follows the same measured rate.
@Suite("Playback session: holding to buffer, and the first pick")
struct PlaybackSessionHoldTests {
    private static let runtime: TimeInterval = 58 * 60
    /// 10.2 GiB over 58 minutes: ~25 Mbps, the Dexter evening's 2160p release.
    private static let heavy = PlaybackSession.Candidate(isReady: true, sizeBytes: 10_459 * 1_048_576)
    /// 3.6 GiB: ~9 Mbps.
    private static let light = PlaybackSession.Candidate(isReady: true, sizeBytes: 3_706 * 1_048_576)

    private static func session(_ candidates: [PlaybackSession.Candidate] = [heavy]) -> PlaybackSession {
        PlaybackSession(candidates: candidates, runtime: runtime)
    }

    /// Ten seconds of origin bytes at `mbps`, ending at `end`.
    private static func feed(_ session: inout PlaybackSession, mbps: Double, until end: Int) {
        for t in (end - 10)...end {
            session.sample(originBytes: Int64(mbps * Double(t) * 125_000), bufferSeconds: nil, at: TimeInterval(t))
        }
    }

    private static func tick(_ session: inout PlaybackSession, buffer: Double?, paused: Bool, at now: Int,
                             started: Bool = true, softwareDecode: Bool = false) -> PlaybackSession.HoldStep {
        session.holdToBuffer(bufferSeconds: buffer, enginePaused: paused, started: started,
                             softwareDecode: softwareDecode, duration: runtime, position: 600,
                             at: TimeInterval(now))
    }

    @Test("a dry picture on a link just short holds until the lead plays on, then releases once")
    func holdsThenReleases() {
        var session = Self.session()
        Self.feed(&session, mbps: 22, until: 20)
        guard case .begin(let target) = Self.tick(&session, buffer: 0.2, paused: false, at: 20) else {
            Issue.record("a dry picture at 22 of 25 Mbps should hold")
            return
        }
        // At 22/25 the rest needs ~6 min of lead; one hold waits at most a minute, which buys ~53 s.
        #expect(abs(target - 52.4) < 0.5)
        #expect(session.isHolding)
        #expect(Self.tick(&session, buffer: 30, paused: true, at: 50) == .none, "not there yet")
        #expect(Self.tick(&session, buffer: 53, paused: true, at: 80) == .release)
        #expect(!session.isHolding)
        #expect(Self.tick(&session, buffer: 53, paused: false, at: 81) == .none, "a full lead is not an underrun")
    }

    @Test("a pause is the viewer's: it never starts a hold, and it ends one")
    func pauseIsTheViewers() {
        var session = Self.session()
        Self.feed(&session, mbps: 22, until: 20)
        #expect(Self.tick(&session, buffer: 0.2, paused: true, at: 20) == .none, "paused by the viewer")
        _ = Self.tick(&session, buffer: 0.2, paused: false, at: 21)
        #expect(session.isHolding)
        let ended = session.endHold()
        #expect(ended)
        #expect(Self.tick(&session, buffer: 60, paused: true, at: 40) == .none,
                "a viewer's pause is never resumed for them")
        let endedAgain = session.endHold()
        #expect(!endedAgain, "nothing left to end")
    }

    @Test("an engine played by someone else drops the hold, once its state has had time to follow the pause")
    func resumedElsewhere() {
        var session = Self.session()
        Self.feed(&session, mbps: 22, until: 20)
        _ = Self.tick(&session, buffer: 0.2, paused: false, at: 20)
        #expect(Self.tick(&session, buffer: 0.4, paused: false, at: 21) == .none)
        #expect(session.isHolding, "a state a second behind the pause is lag, not a viewer")
        #expect(Self.tick(&session, buffer: 2, paused: false, at: 24) == .none)
        #expect(!session.isHolding)
    }

    @Test("far short with a fitting release left, the ladder's one switch decides, not a hold")
    func ladderKeepsItsSwitch() {
        var session = Self.session([Self.heavy, Self.light])
        Self.feed(&session, mbps: 9, until: 20)
        #expect(Self.tick(&session, buffer: 0.2, paused: false, at: 20) == .none)

        // With nothing to switch to, holding is the only thing that keeps the picture from stopping every few
        // seconds: a minute at 9 of 25 Mbps buys ~22 s.
        var alone = Self.session()
        Self.feed(&alone, mbps: 9, until: 20)
        guard case .begin(let target) = Self.tick(&alone, buffer: 0.2, paused: false, at: 20) else {
            Issue.record("nothing to switch to: hold")
            return
        }
        #expect(abs(target - 21.4) < 0.5)
    }

    @Test("no hold without a measured shortfall, before a picture, or on the software path")
    func noHoldWithoutEvidence() {
        var unknown = Self.session()
        #expect(Self.tick(&unknown, buffer: 0.2, paused: false, at: 20) == .none, "no rate is unknown, never zero")

        var fast = Self.session()
        Self.feed(&fast, mbps: 40, until: 20)
        #expect(Self.tick(&fast, buffer: 0.2, paused: false, at: 20) == .none, "the link carries it")

        var slow = Self.session()
        Self.feed(&slow, mbps: 22, until: 20)
        #expect(Self.tick(&slow, buffer: 0.2, paused: false, at: 20, started: false) == .none,
                "before a picture the start deadline is the judge")
        #expect(Self.tick(&slow, buffer: 0.2, paused: false, at: 20, softwareDecode: true) == .none,
                "a decoded-frame cushion is not media held ahead")
        #expect(Self.tick(&slow, buffer: 4, paused: false, at: 20) == .none, "still playing from its lead")
    }

    @Test("a hold whose buffer doesn't grow lets go, and this load holds no more; the next load may")
    func escape() {
        var session = Self.session()
        Self.feed(&session, mbps: 22, until: 20)
        _ = Self.tick(&session, buffer: 0.2, paused: false, at: 20)
        #expect(Self.tick(&session, buffer: 1, paused: true, at: 139) == .none)
        #expect(Self.tick(&session, buffer: 1, paused: true, at: 140) == .release)
        Self.feed(&session, mbps: 22, until: 150)
        #expect(Self.tick(&session, buffer: 0.2, paused: false, at: 150) == .none, "holding again stops it for nothing")

        session.move(to: 0)
        Self.feed(&session, mbps: 22, until: 170)
        #expect(Self.tick(&session, buffer: 0.2, paused: false, at: 170) != .none)
    }

    @Test("a hold that loses its buffer reading or turns out to be software decode lets go at once")
    func unknownReleases() {
        var session = Self.session()
        Self.feed(&session, mbps: 22, until: 20)
        _ = Self.tick(&session, buffer: 0.2, paused: false, at: 20)
        #expect(Self.tick(&session, buffer: nil, paused: true, at: 25) == .release)

        _ = Self.tick(&session, buffer: 0.2, paused: false, at: 26)
        #expect(Self.tick(&session, buffer: 10, paused: true, at: 27, softwareDecode: true) == .release)
    }

    @Test("while holding, the notice shows the seconds ready and says it is buffering, though the engine is paused")
    func holdingNotice() {
        var session = Self.session()
        Self.feed(&session, mbps: 22, until: 20)
        _ = Self.tick(&session, buffer: 0.2, paused: false, at: 20)
        let status = session.bufferStatus(bufferSeconds: 12.4, waiting: false, paused: true, softwareDecode: false,
                                          duration: Self.runtime, position: 600, at: 21)
        #expect(status?.holding == true)
        #expect(status?.readySeconds == 12)
        #expect(status?.shortfall == .init(arrivingMbps: 22, neededMbps: 25))
        #expect(session.holdTargetSeconds == 53)
    }

    @Test("the first pick is the best ready release the planned rate carries, else the top")
    func firstPick() {
        var session = PlaybackSession(candidates: [Self.heavy, .init(isReady: false, sizeBytes: 2_000_000_000),
                                                   Self.light],
                                      runtime: Self.runtime, storedRates: .init(ready: 11))
        #expect(session.firstPick() == 2, "the 10 GB release can't play through at 11 Mbps; an unready one isn't a pick")
        session.storedRates = .init(ready: 40)
        #expect(session.firstPick() == 0, "the top fits")
        session.storedRates = .init()
        #expect(session.firstPick() == 0, "no rate constrains nothing")
        session = PlaybackSession(candidates: [Self.heavy, Self.light], storedRates: .init(ready: 11))
        #expect(session.firstPick() == 0, "no runtime constrains nothing")
    }
}
