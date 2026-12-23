import DenKit
import Foundation
import Testing
@testable import Den

/// The session-level switch budget. A per-source budget gave every candidate a fresh start, so one bad
/// night walked all twenty and marked them dead on the way past — the failure this exists to stop. The budget
/// itself is the shared session's (`PlaybackSession.switchForSpeed`); these hold tvOS to it.
@MainActor
@Suite("Switch budget spans the session")
struct StallBudgetTests {
    private func model() async -> PlayerModel {
        let urls = (0..<6).map { URL(string: "https://x/\($0).mkv")! }
        let stub = StubBackend(kind: .universal)
        let model = PlayerModel(candidates: urls, makeBackend: { _ in stub })
        await model.start()
        return model
    }

    @Test("the budget survives a load — that is the whole point")
    func test_budgetIsNotResetPerSource() async {
        let model = await model()
        let next = model.playbackSession.switchForSpeed()
        #expect(next == 1)
        await model.load(index: 1)
        #expect(model.playbackSession.speedSwitches == 1, "a new source must not hand back a fresh budget")
        #expect(model.playbackSession.switchForSpeed() == nil, "one switch for slowness per session")
    }

    @Test("the proving run is cleared per source, so it must be earned again")
    func test_provingRunResetsPerSource() async {
        let model = await model()
        model.steadyPlaybackSince = Date(timeIntervalSince1970: 1)
        await model.load(index: 1)
        #expect(model.steadyPlaybackSince == nil)
    }

    /// A minute of uninterrupted playback forgives the earlier failures; a second of it forgives nothing.
    @Test("only a full proving run refreshes the budget")
    func test_onlyContinuousPlaybackForgives() async {
        let model = await model()
        _ = model.playbackSession.switchForSpeed()

        // The first observation cannot prove advancement — there is nothing to compare against — so the
        // run only begins on the SECOND, once the playhead has been seen to move.
        model.progress = PlaybackProgress(time: 5, duration: 3000)
        await model.refreshState(generation: model.generation)
        #expect(model.steadyPlaybackSince == nil, "one reading is not movement")

        model.progress = PlaybackProgress(time: 6, duration: 3000)
        await model.refreshState(generation: model.generation)
        #expect(model.steadyPlaybackSince != nil, "a second, higher reading starts the run")
        #expect(model.playbackSession.speedSwitches == 1, "a moment of playback proves nothing")

        // Backdate the run past the threshold and advance again.
        model.steadyPlaybackSince = Date().addingTimeInterval(-PlayerModel.provingRun - 1)
        model.progress = PlaybackProgress(time: 30, duration: 3000)
        await model.refreshState(generation: model.generation)
        #expect(model.playbackSession.speedSwitches == 0, "a full run of playback forgives the earlier switch")
    }

    @Test("a source that never advances never earns anything back")
    func test_frozenPlayheadEarnsNothing() async {
        let model = await model()
        _ = model.playbackSession.switchForSpeed()
        model.steadyPlaybackSince = Date().addingTimeInterval(-PlayerModel.provingRun - 1)
        // The playhead does NOT move, so the watchdog must not credit the elapsed wall-clock.
        await model.refreshState(generation: model.generation)
        #expect(model.playbackSession.speedSwitches == 1)
    }

    @Test("a pause before the first frame is not time without a picture")
    func test_pauseDoesNotCountTowardTheNoFrameDeadline() async {
        let stub = StubBackend(kind: .universal)
        let urls = (0..<3).map { URL(string: "https://x/\($0).mkv")! }
        let model = PlayerModel(candidates: urls, makeBackend: { _ in stub })
        await model.start()
        stub.reportedState = .playing
        stub.reportedFirstFrame = false
        model.loadStartedAt = Date().addingTimeInterval(-30)
        await model.refreshState(generation: model.generation)
        #expect(model.videoConfirmed)
        // Ten seconds of playback without a frame, then a long pause.
        model.playingSince = Date().addingTimeInterval(-10)
        stub.reportedState = .paused
        await model.refreshState(generation: model.generation)
        model.pausedSince = Date().addingTimeInterval(-300)
        stub.reportedState = .playing
        await model.refreshState(generation: model.generation)
        #expect(!model.neverRenderedHandled, "five minutes paused are not five minutes without a picture")
        #expect(model.index == 0)
    }

    /// The mid-playback ladder is the shared session's (`PlaybackSession.stalled`); this holds tvOS to its steps.
    @Test("a lone source frozen past its patience is reloaded in place six times, then given up on")
    func test_postConfirmStall_nursesALoneSourceThenSaysSo() async {
        let stub = StubBackend(kind: .universal)
        stub.reportedState = .playing
        let model = PlayerModel(candidates: [URL(string: "https://x/0.mkv")!], makeBackend: { _ in stub })
        await model.start()
        model.state = .playing
        // Nothing measured and nothing to fall back to: 30 s for a slow buffer, four times over.
        func freeze(for seconds: TimeInterval) {
            model.lastAdvanceAt = Date().addingTimeInterval(-seconds)
            model.stallRecoveringUntil = .distantPast
            model.checkPostConfirmStall()
        }
        freeze(for: 119)
        #expect(model.toastMessage == nil, "under the patience nothing is decided")
        for _ in 1...6 {
            model.toastMessage = nil
            freeze(for: 121)
            #expect(model.toastMessage == "Reconnecting…")
            #expect(model.errorMessage == nil)
        }
        freeze(for: 121)
        #expect(model.errorMessage == "Playback stalled and no other source worked. Try another source.")
        #expect(model.index == 0)
    }

    @Test("the cap is a real bound, not advice")
    func test_capIsSmallEnoughToProtectTheList() {
        #expect(PlaybackSession.maxSpeedSwitches == 1, "at most two loads before a picture")
        #expect(PlayerModel.provingRun >= 30, "too short a run would forgive a source that framed briefly")
    }
}
