import Foundation
import Testing
@testable import DenKit

/// A shortfall is a fact about the link only when the engine's reader was starving. Seen on the Apple TV: a release
/// playing perfectly, its forward buffer steady at 6.5 s with no underrun for minutes, was told "plays through
/// without stopping in 235 min · Downloading at 24 Mbps — release needs 112 Mbps". The reader had parked on a full
/// window, so the origin's 11.9 Mbps over the first 20 s was the playback rate, and the 112 Mbps came from a listed
/// size that was a season pack's total (44 711 MiB) for a 6.58 GB file the engine measured at 15.7 Mbps.
@Suite("Playback session: a shortfall needs a starving reader")
struct PlaybackSessionStarvationTests {
    private static let mib = 1_048_576
    /// The episode's runtime: 6 582 239 549 bytes at the engine's 15.67 Mbps.
    private static let duration: TimeInterval = 3_361
    private static let enginePlayed = 15.67

    /// The listed 44 711 MiB (~112 Mbps over the runtime), then a 3 GB ready release that fits a 9 Mbps link.
    private static func observed() -> PlaybackSession {
        PlaybackSession(candidates: [.init(isReady: true, sizeBytes: 44_711 * mib),
                                     .init(isReady: true, sizeBytes: 3_000 * mib)], runtime: duration)
    }

    /// One telemetry tick a second from `start` through `end`, in the apps' order (`sample`, then
    /// `originDelivered`), with the origin delivering `mbps` since 0. Returns the rate the judgement reported.
    private static func run(_ session: inout PlaybackSession, from start: Int = 0, through end: Int, mbps: Double,
                            played: Double? = nil, buffer: (Int) -> Double?) -> Double? {
        var judged: Double?
        for t in start...end {
            let bytes = Int64(mbps * Double(t) * 125_000)
            session.sample(originBytes: bytes, bufferSeconds: buffer(t), playedMbps: played, at: TimeInterval(t))
            if let rate = session.originDelivered(bytes: bytes, at: TimeInterval(t), duration: duration) {
                judged = judged ?? rate
            }
        }
        return judged
    }

    @Test("a steady full buffer with no underrun is a link that keeps up, whatever the origin's mean or listed size",
          arguments: [nil, enginePlayed])
    func steadyBufferProvesNoShortfall(played: Double?) {
        var session = Self.observed()
        session.opened(originBytes: 0, at: 0)
        let judged = Self.run(&session, through: 600, mbps: 11.9, played: played) { t in t < 3 ? Double(t) * 2 : 6.5 }

        #expect(judged == nil, "ten minutes of a held buffer conclude no shortfall")
        #expect(!session.loadIsShort)
        #expect(session.measuredRates == .init(), "nothing for the caller to store, so later picks are untouched")
        #expect(session.firstPick() == 0 && session.speedTarget() != nil, "the speed budget is unspent")
        #expect(session.bufferStatus(bufferSeconds: 6.5, waiting: false, softwareDecode: false,
                                     duration: Self.duration, position: 600, at: 600) == nil,
                "no rate line and no plays-through wait over a picture that plays")
    }

    @Test("a buffer that runs dry is a starving reader: the shortfall is judged and the session switches once")
    func drainedBufferIsAShortfall() {
        var session = Self.observed()
        session.opened(originBytes: 0, at: 0)
        // Fills to 1.8 s, starts playing at 10 s and drains to dry by 16 s.
        let judged = Self.run(&session, through: 20, mbps: 9, played: Self.enginePlayed) { t in
            t < 10 ? Double(t) * 0.2 : max(0, 1.8 - Double(t - 10) * 0.3)
        }
        #expect(judged == 9)
        #expect(session.loadIsShort)
        #expect(session.measuredRates.ready == 9)
        #expect(session.shortfallSwitch(measured: 9, duration: Self.duration) == 1,
                "9 Mbps is far short of the 15.7 the engine measured: one move, to the release that fits")
    }

    @Test("a buffer that never fills is judged at the end of the startup window")
    func neverFilledIsAShortfall() {
        var session = Self.observed()
        session.opened(originBytes: 0, at: 0)
        #expect(Self.run(&session, through: 20, mbps: 4) { _ in 0.2 } == 4)
    }

    @Test("a held window restarts the judgement, so a link that falls behind later is still caught")
    func heldWindowThenStarving() {
        var session = Self.observed()
        session.opened(originBytes: 0, at: 0)
        let judged = Self.run(&session, through: 40, mbps: 9, played: Self.enginePlayed) { t in
            t < 30 ? 6.5 : max(0, 6.5 - Double(t - 30))
        }
        #expect(judged == 9, "measured over the window that ran dry (20–40 s), not the one that held")
    }

    @Test("the needed rate follows the engine's measured bitrate once it has played some")
    func neededFollowsTheEngine() throws {
        var session = Self.observed()
        let listed = try #require(session.requiredMbps(duration: Self.duration))
        #expect(abs(listed - 111.6) < 0.1, "before anything played, the listed size is all there is")

        session.sample(originBytes: 0, bufferSeconds: 0, playedMbps: nil, at: 0)
        #expect(session.requiredMbps(duration: Self.duration) == listed)
        session.sample(originBytes: 1_000_000, bufferSeconds: 2, playedMbps: Self.enginePlayed, at: 1)
        #expect(session.requiredMbps(duration: Self.duration) == Self.enginePlayed)
        session.sample(originBytes: 2_000_000, bufferSeconds: 3, playedMbps: nil, at: 2)
        #expect(session.requiredMbps(duration: Self.duration) == Self.enginePlayed,
                "a tick that reports no bitrate never replaces a known one")

        session.move(to: 1)
        let next = try #require(session.requiredMbps(duration: Self.duration))
        #expect(abs(next - 7.49) < 0.01, "a new load starts from its own listed size")
    }

    @Test("while waiting, the shortfall shown is against what the engine measured")
    func waitingShowsTheMeasuredNeed() {
        var session = Self.observed()
        for t in 0...10 {
            session.sample(originBytes: Int64(11.9 * Double(t) * 125_000), bufferSeconds: 0.2,
                           playedMbps: Self.enginePlayed, at: TimeInterval(t))
        }
        #expect(session.bufferStatus(bufferSeconds: 0.2, waiting: true, softwareDecode: false,
                                     duration: Self.duration, at: 10)?.shortfall
                == .init(arrivingMbps: 12, neededMbps: 16))
    }
}
