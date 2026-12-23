import Foundation
import Testing
@testable import DenKit

/// "Show what's happening": seconds ready while the picture waits, and the origin's
/// rate against what the release needs whenever it is short, from one projection both apps render.
@Suite("Playback session: what the viewer is told")
struct PlaybackSessionBufferTests {
    private static let runtime: TimeInterval = 58 * 60
    /// 10.2 GiB over 58 minutes: ~25 Mbps.
    private static func session() -> PlaybackSession {
        PlaybackSession(candidates: [.init(isReady: true, sizeBytes: 10_459 * 1_048_576)], runtime: runtime)
    }

    private static func feed(_ session: inout PlaybackSession, mbps: Double, seconds: Int, from start: Int = 0) {
        for t in 0...seconds {
            session.sample(originBytes: Int64(mbps * Double(t) * 125_000), bufferSeconds: nil,
                           at: TimeInterval(start + t))
        }
    }

    @Test("the origin rate is measured over the last ten seconds, and unknown before five")
    func arrivingRate() {
        var session = Self.session()
        Self.feed(&session, mbps: 9, seconds: 3)
        #expect(session.arrivingMbps == nil, "three seconds of samples are not a rate")
        session = Self.session()
        Self.feed(&session, mbps: 9, seconds: 12)
        #expect(session.arrivingMbps.map { ($0 * 10).rounded() / 10 } == 9)
        session.sample(originBytes: nil, bufferSeconds: nil, at: 13)
        #expect(session.arrivingMbps == nil, "a backend that stops reporting bytes is unknown, never zero")
    }

    @Test("waiting on a slow origin: the seconds ready and both rates")
    func waitingShowsBoth() {
        var session = Self.session()
        Self.feed(&session, mbps: 9, seconds: 10)
        let status = session.bufferStatus(bufferSeconds: 12.8, waiting: true, softwareDecode: false,
                                          duration: Self.runtime, at: 10)
        #expect(status == .init(readySeconds: 12, shortfall: .init(arrivingMbps: 9, neededMbps: 25)))
    }

    @Test("playing, the rate shows only after this load's startup proved it short, and only with a small lead")
    func playingShowsAProvenShortfall() {
        var session = Self.session()
        Self.feed(&session, mbps: 9, seconds: 10)
        #expect(session.bufferStatus(bufferSeconds: 20, waiting: false, softwareDecode: false,
                                     duration: Self.runtime, at: 10) == nil, "no startup judgement yet")

        session.opened(originBytes: 0, at: 0)
        _ = session.originDelivered(bytes: 22_500_000, at: 20, duration: Self.runtime)
        #expect(session.loadIsShort)
        Self.feed(&session, mbps: 9, seconds: 10, from: 20)
        #expect(session.bufferStatus(bufferSeconds: 20, waiting: false, softwareDecode: false,
                                     duration: Self.runtime, at: 30)
                == .init(readySeconds: nil, shortfall: .init(arrivingMbps: 9, neededMbps: 25)))
        #expect(session.bufferStatus(bufferSeconds: 300, waiting: false, softwareDecode: false,
                                     duration: Self.runtime, at: 31) == nil,
                "five minutes ahead, the reader may be resting on a full window: its rate proves nothing")
    }

    @Test("a fast origin shows no rate; the software path shows no seconds ready")
    func noFalseClaims() {
        var session = Self.session()
        Self.feed(&session, mbps: 60, seconds: 10)
        #expect(session.bufferStatus(bufferSeconds: 1, waiting: true, softwareDecode: false, duration: Self.runtime,
                                     at: 10) == .init(readySeconds: 1, shortfall: nil))
        #expect(session.bufferStatus(bufferSeconds: 1, waiting: true, softwareDecode: true, duration: Self.runtime,
                                     at: 10) == nil, "a decoded-frame cushion is not media held ahead")
    }
}
