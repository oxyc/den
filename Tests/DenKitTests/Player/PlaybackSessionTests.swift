import Foundation
import Testing
@testable import DenKit

/// The shared session's contract. Each case where the two players used to disagree is a test here, so tvOS and the touch
/// player are held to the same answer for the same input.
@Suite("Playback session (shared by tvOS and iOS)")
struct PlaybackSessionTests {
    private static let ready = PlaybackSession.Candidate(isReady: true)
    private static let unready = PlaybackSession.Candidate(isReady: false)

    @Test("a control sync during playback keeps the session; a changed authority ends it")
    func controlSyncKeepsPlaying() {
        #expect(PlaybackSession.retainsAuthority(expectedRevision: 4, currentRevision: 4),
                "a control-first refresh keeps the revision: the player stays open")
        #expect(!PlaybackSession.retainsAuthority(expectedRevision: 4, currentRevision: 5),
                "a profile or policy change is a new revision: the session ends")
    }

    @Test("no first frame within the start deadline moves on, scaled by what is left behind it")
    func noFirstFrameTimesOut() {
        var ladder = PlaybackSession(candidates: [Self.ready, Self.ready, Self.ready])
        #expect(ladder.startDeadline == 30)
        #expect(!ladder.hasTimedOutStarting(state: .playing, started: false, elapsed: 29))
        #expect(ladder.hasTimedOutStarting(state: .playing, started: false, elapsed: 30),
                "an engine `.playing` at 0:00 with nothing drawn has not started")
        #expect(ladder.hasTimedOutStarting(state: .loading, started: false, elapsed: 30), "an open that never returns")
        #expect(!ladder.hasTimedOutStarting(state: .playing, started: true, elapsed: 3_000),
                "a started source is never judged by the start timeout")
        #expect(!ladder.hasTimedOutStarting(state: .paused, started: false, elapsed: 3_000))
        let first = ladder.startTimedOut()
        #expect(first == .init(.next(1), condemnsCurrent: true))

        ladder.move(to: 1)
        #expect(ladder.startDeadline == 60, "one alternative left: twice the patience")
        ladder.move(to: 2)
        #expect(ladder.startDeadline == 120, "the only source left: four times")
        let last = ladder.startTimedOut()
        #expect(last == .init(.end(.didNotStart), condemnsCurrent: true))
    }

    @Test("diagnostics describe a candidate and a failure without a URL or release name")
    func diagnosticsArePrivacySafe() {
        let session = PlaybackSession(candidates: [
            .init(isReady: true, sizeBytes: 3 * 1_048_576, codec: "hevc", container: "mkv"),
            .init(isReady: false),
        ])
        #expect(session.describeCurrent() == "candidate 1/2 readiness=ready codec=hevc container=mkv size=3MiB")
        #expect(session.describeCandidates == "2 candidate source(s) — 1 ready, 1 need preparing, 3–3 MiB")
        #expect(PlaybackSession.describe(PlaybackFailure(kind: "sourceRefused", code: 503)) == "sourceRefused#503")
        #expect(PlaybackSession.describe(nil) == "none")
        #expect(PlaybackSession.Decision(.next(1), condemnsCurrent: true).logName
                == "next candidate 2, marking it dead")
        #expect(PlaybackSession.Decision(.end(.didNotStart)).logName == "end (did not start)")
    }

    @Test("rate limits end without condemning")
    func serviceFailuresNeverCondemn() {
        var session = PlaybackSession(candidates: [Self.ready, Self.ready])
        let limited = session.failed(PlaybackFailure(kind: "sourceRateLimited", code: 429))
        #expect(limited == .init(.end(.rateLimited)))
    }

    @Test("a device-only failure moves on without condemning; an unready source is never condemned")
    func skipAndCondemn() {
        var session = PlaybackSession(candidates: [Self.ready, Self.ready])
        let skipped = session.failed(PlaybackFailure(kind: "dolbyVisionRequiresHardware"))
        #expect(skipped == .init(.next(1)))
        let condemned = session.failed(nil)
        #expect(condemned == .init(.next(1), condemnsCurrent: true))

        var unready = PlaybackSession(candidates: [Self.unready])
        let spared = unready.failed(nil)
        #expect(spared == .init(.end(.noPlayableSource)))
    }

    @Test("an automatic move never lands on an unready source")
    func automaticMovesSkipUnready() {
        let session = PlaybackSession(candidates: [Self.ready, Self.unready, Self.unready])
        #expect(session.nextReady() == nil)
        #expect(session.readyAlternatives == 0)
        #expect(session.patience == 4)
    }

    @Test("route merges route headers cleanly")
    func routeMergesHeaders() throws {
        let defaults = try #require(UserDefaults(suiteName: "playback-session-route-\(UUID())"))
        let routes = OriginRoutes(defaults: defaults)
        let url = URL(string: "https://media.example/a.mkv")!
        let routed = PlaybackSession.route(url, headers: ["User-Agent": "proxy"], routes: routes)
        #expect(routed.url == url, "a URL outside the routes table is opened as it is")
        #expect(routed.headers == ["User-Agent": "proxy"])
        #expect(PlaybackSession.route(url, headers: nil, routes: routes).headers == nil)
    }
}

@Suite("Decoder switch presentation (#833)")
struct DecoderSwitchPresentationTests {
    /// Runs the mutating reads one after another, outside `#expect`, which cannot capture an `inout` value.
    private func trace(_ state: inout DecoderSwitchPresentation,
                       _ steps: [(inout DecoderSwitchPresentation) -> Bool]) -> [Bool] {
        steps.map { $0(&state) }
    }

    @Test("a replacement load rejects an escalation queued by the load it replaced")
    func retiredLoadCannotArmReplacement() {
        var state = DecoderSwitchPresentation()
        let retired = state.replaceSession()
        let before = trace(&state, [{ $0.beginSwitch(for: retired) }, { $0.isSwitching(settled: false) }])
        #expect(before == [true, true])

        let replacement = state.replaceSession()
        let after = trace(&state, [
            { $0.isSwitching(settled: false) },       // the replacement starts with no cover
            { $0.beginSwitch(for: retired) },         // a late event from the retired load cannot arm it
            { $0.isSwitching(settled: false) },
            { $0.beginSwitch(for: replacement) },     // the replacement can arm its own switch
            { $0.isSwitching(settled: false) },
        ])
        #expect(after == [false, false, false, true, true])
    }

    @Test("the software path's first frame, or a terminal engine state, retires the switch for good")
    func settlementRetires() {
        var state = DecoderSwitchPresentation()
        let session = state.replaceSession()
        let reads = trace(&state, [
            { $0.beginSwitch(for: session) },
            { $0.isSwitching(settled: false) },
            { $0.isSwitching(settled: true) },
            { $0.isSwitching(settled: false) },       // settled stays settled until another escalation
        ])
        #expect(reads == [true, true, false, false])
    }

    @Test("stop or dismissal retires a switch in flight")
    func stopRetires() {
        var state = DecoderSwitchPresentation()
        state.beginSwitch(for: state.replaceSession())
        state.replaceSession()
        let switching = state.isSwitching(settled: false)
        #expect(!switching)
    }
}
