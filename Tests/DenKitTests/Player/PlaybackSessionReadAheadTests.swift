import Foundation
import Testing
@testable import DenKit

/// "Keep downloading ahead on the device while playing": a link close to or under the release's
/// bitrate reads the whole source ahead into the device's own storage, and the viewer is told when the rest plays
/// through without stopping.
@Suite("Playback session: read-ahead")
struct PlaybackSessionReadAheadTests {
    private static let runtime: TimeInterval = 58 * 60
    /// 10.8 GB over 58 minutes: ~25 Mbps.
    private static func session(stored: Double?) -> PlaybackSession {
        PlaybackSession(candidates: [.init(isReady: true, sizeBytes: 10_864 * 1_048_576)], runtime: runtime,
                        storedRates: .init(ready: stored))
    }

    @Test("a link under 1.2× the release's bitrate reads the whole source ahead; a fast one keeps ten minutes")
    func windowFollowsTheRate() {
        var slow = Self.session(stored: 10)
        #expect(slow.readAheadSegments(duration: nil) == PlaybackSession.wholeSourceReadAhead)
        #expect(slow.readsWholeSource)
        var close = Self.session(stored: 28)
        #expect(close.readAheadSegments(duration: nil) == PlaybackSession.wholeSourceReadAhead,
                "just above the bitrate still has no headroom for a peak")
        var fast = Self.session(stored: 120)
        #expect(fast.readAheadSegments(duration: nil) == PlaybackSession.standardReadAhead)
        var unknown = Self.session(stored: nil)
        #expect(unknown.readAheadSegments(duration: nil) == PlaybackSession.standardReadAhead,
                "nothing known reads nothing extra")
        slow.move(to: 0)
        #expect(!slow.readsWholeSource, "each load decides its own window")
    }

    @Test("the wait until it plays through: the measured rate, the bitrate and what remains")
    func playThroughWait() throws {
        // 26 Mbps needed, 10 arriving, 58 minutes to go, 6 minutes ready.
        let wait = try #require(PlaybackSession.playThroughWait(lead: 6 * 60, arrivingMbps: 10, neededMbps: 26,
                                                                 remaining: 58 * 60))
        // lead + (wait + remaining) × 10/26 ≥ remaining
        #expect(abs(6 * 60 + (wait + 58 * 60) * 10 / 26 - 58 * 60) < 0.001)
        #expect(PlaybackSession.playThroughWait(lead: 0, arrivingMbps: 30, neededMbps: 26, remaining: 3_000) == nil,
                "a link faster than the release plays through now")
        #expect(PlaybackSession.playThroughWait(lead: 3_000, arrivingMbps: 10, neededMbps: 26, remaining: 3_000)
                == nil, "everything left is already here")
        #expect(PlaybackSession.playThroughWait(lead: 0, arrivingMbps: 0, neededMbps: 26, remaining: 3_000) == nil,
                "nothing arriving is no estimate, not an infinite one")
    }

    @Test("paused on a slow link: what is ready and when the rest plays through")
    func pausedShowsTheLead() {
        var session = Self.session(stored: 10)
        _ = session.readAheadSegments(duration: nil)
        for t in 0...10 { session.sample(originBytes: Int64(10 * Double(t) * 125_000), bufferSeconds: nil, at: Double(t)) }
        let status = session.bufferStatus(bufferSeconds: 240, waiting: false, paused: true, softwareDecode: false,
                                          duration: Self.runtime, position: 600, at: 10)
        #expect(status?.readySeconds == 240)
        #expect(status?.readyMinutes == 4)
        let wait = PlaybackSession.playThroughWait(lead: 240, arrivingMbps: 10, neededMbps: 10_864 * 1_048_576 * 8
                                                   / 1_000_000 / Self.runtime, remaining: Self.runtime - 600)
        #expect(status?.playsThroughInMinutes == wait.map { Int(($0 / 60).rounded(.up)) })
        #expect(status?.shortfall == nil, "paused and not proven short at startup: no rate line")

        // Paused with the standard window resting full, the rate proves nothing and no estimate is made.
        var standard = Self.session(stored: nil)
        _ = standard.readAheadSegments(duration: nil)
        for t in 0...10 { standard.sample(originBytes: 0, bufferSeconds: nil, at: Double(t)) }
        #expect(standard.bufferStatus(bufferSeconds: 590, waiting: false, paused: true, softwareDecode: false,
                                      duration: Self.runtime, position: 600, at: 10) == nil)
    }
}
