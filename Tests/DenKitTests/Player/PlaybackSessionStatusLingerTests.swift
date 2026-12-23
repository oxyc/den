import Foundation
import Testing
@testable import DenKit

/// The delivery status hides by itself: shown while the picture waits or a shortfall was just found, gone
/// `statusLinger` after playback runs normally, and back only when the picture waits again. It must never sit over
/// healthy playback.
@Suite("Playback session: the delivery status hides once playback runs")
struct PlaybackSessionStatusLingerTests {
    private static let runtime: TimeInterval = 58 * 60

    /// A ~25 Mbps release whose startup proved a 9 Mbps link short, judged at 20 s.
    private static func shortSession() -> PlaybackSession {
        var session = PlaybackSession(candidates: [.init(isReady: true, sizeBytes: 10_459 * 1_048_576)],
                                      runtime: runtime)
        session.opened(originBytes: 0, at: 0)
        for t in 0...20 {
            session.sample(originBytes: Int64(9 * Double(t) * 125_000), bufferSeconds: nil, at: TimeInterval(t))
        }
        _ = session.originDelivered(bytes: 22_500_000, at: 20, duration: runtime)
        return session
    }

    private static func status(_ session: inout PlaybackSession, waiting: Bool,
                               at now: TimeInterval) -> PlaybackSession.BufferStatus? {
        session.bufferStatus(bufferSeconds: 8, waiting: waiting, softwareDecode: false, duration: runtime,
                             position: 600, at: now)
    }

    @Test("shown while waiting, gone five seconds after playback resumes, back on a new wait")
    func hidesAfterPlaybackResumes() {
        var session = Self.shortSession()
        #expect(session.loadIsShort)
        #expect(Self.status(&session, waiting: true, at: 20)?.readySeconds == 8)

        #expect(Self.status(&session, waiting: false, at: 21)?.shortfall != nil, "just resumed: still shown")
        #expect(Self.status(&session, waiting: false, at: 25)?.shortfall != nil)
        #expect(Self.status(&session, waiting: false, at: 26) == nil, "five seconds of normal playback hide it")
        #expect(Self.status(&session, waiting: false, at: 300) == nil, "and it stays hidden")

        #expect(Self.status(&session, waiting: true, at: 301)?.readySeconds == 8, "a new wait shows it again")
        #expect(Self.status(&session, waiting: false, at: 302) != nil)
        #expect(Self.status(&session, waiting: false, at: 307) == nil)
    }

    @Test("a shortfall found over a playing picture is shown for the linger, then hidden")
    func freshShortfallShowsOnce() {
        var session = PlaybackSession(candidates: [.init(isReady: true, sizeBytes: 10_459 * 1_048_576)],
                                      runtime: Self.runtime)
        session.opened(originBytes: 0, at: 0)
        for t in 0...20 {
            session.sample(originBytes: Int64(9 * Double(t) * 125_000), bufferSeconds: nil, at: TimeInterval(t))
            _ = Self.status(&session, waiting: false, at: TimeInterval(t))
        }
        _ = session.originDelivered(bytes: 22_500_000, at: 20, duration: Self.runtime)
        #expect(Self.status(&session, waiting: false, at: 20)?.shortfall != nil, "just found: shown")
        #expect(Self.status(&session, waiting: false, at: 25) == nil)
    }

    @Test("a draining buffer is not normal playback: the status stays until the buffer holds")
    func drainingKeepsItUp() {
        var session = Self.shortSession()
        _ = Self.status(&session, waiting: false, at: 21)
        session.sample(originBytes: 30_000_000, bufferSeconds: 12, at: 30)
        session.sample(originBytes: 35_000_000, bufferSeconds: 9, at: 35)
        #expect(session.isDraining)
        #expect(Self.status(&session, waiting: false, at: 35) != nil)
        #expect(Self.status(&session, waiting: false, at: 39) != nil)

        session.sample(originBytes: 40_000_000, bufferSeconds: 9, at: 40)
        #expect(!session.isDraining)
        #expect(Self.status(&session, waiting: false, at: 40) != nil, "held from here")
        #expect(Self.status(&session, waiting: false, at: 45) == nil)
    }
}
