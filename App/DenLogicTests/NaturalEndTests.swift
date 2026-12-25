import DenKit
import Foundation
import Testing
@testable import Den

/// Finishing an episode whose stream never says it ended.
///
/// The observed failure: a 2626s episode reached its last frame, the picture stopped, and nothing happened —
/// no auto-advance, no dismissal, and not one `end check:` line in four hours of log. The end detection was
/// present and could not fire, because it was handed a freeze clock that every paused tick re-anchored to
/// now, and reaching the end is itself reported as a pause. `frozenFor` never got past ~0.12s.
@MainActor
@Suite("Natural end without an .ended report")
struct NaturalEndTests {
    private func model(_ stub: StubBackend) async -> PlayerModel {
        let model = PlayerModel(candidates: [URL(string: "https://x/a.mkv")!], makeBackend: { _ in stub })
        await model.start()
        return model
    }

    @Test("a stream paused on its last frame finishes — a pause must not re-anchor the end's freeze clock")
    func test_pausedAtTheDurationFinishes() async {
        let stub = StubBackend(kind: .universal)
        let model = await self.model(stub)

        stub.reportedState = .playing
        model.progress = PlaybackProgress(time: 2600, duration: 2626)
        await model.refreshState(generation: model.generation)

        // The stream runs out: the playhead lands on the duration and the backend reports `.paused`, which
        // is what AVPlayer does at EOF. Arriving is not yet finishing — it has to stop there too.
        stub.reportedState = .paused
        model.progress = PlaybackProgress(time: 2626, duration: 2626)
        await model.refreshState(generation: model.generation)
        #expect(!model.finished, "the playhead has only just arrived; a stream still moving is not an end")

        // Only the pause-independent clock is backdated. The regression is precisely that `playheadMovedAt`
        // keeps being re-anchored by every paused tick below, so a fix reading it would still never fire.
        model.playheadStillSince = Date().addingTimeInterval(-5)
        await model.refreshState(generation: model.generation)
        #expect(model.finished, "a playhead parked at the duration is a finished episode")
        #expect(Date().timeIntervalSince(model.playheadMovedAt) < 1,
                "the pause-anchored clock is still pause-anchored — the stall ladder depends on that")
    }

    @Test("a viewer's pause mid-episode never reads as an end, however long it lasts")
    func test_pausedMidEpisodeIsNotAnEnd() async {
        let stub = StubBackend(kind: .universal)
        let model = await self.model(stub)

        stub.reportedState = .playing
        model.progress = PlaybackProgress(time: 1200, duration: 2626)
        await model.refreshState(generation: model.generation)

        stub.reportedState = .paused
        model.playheadStillSince = Date().addingTimeInterval(-600)   // a ten-minute pause
        await model.refreshState(generation: model.generation)
        #expect(!model.finished, "half an episode in, a still playhead is a pause or a stall — never a finish")
    }

    @Test("skipping credits that run to the last frame finishes the episode rather than seeking past it")
    func test_skipCreditsAtTheEndFinishes() async {
        let model = await self.model(StubBackend(kind: .universal))
        model.progress = PlaybackProgress(time: 3299, duration: 3379.07)
        model.skipSegments = SkipSegments([.outro: SkipSegment(kind: .outro, start: 3298, end: 3379.8)])
        model.allowsEndSkip = true

        model.skipActiveSegment()
        #expect(model.finished)
        #expect(model.progress.time == 3299, "no seek was issued")
    }

    @Test("credits at a finale offer no skip, while credits before remaining content still do")
    func test_finaleCreditsHaveNoSkipAction() async {
        let model = await self.model(StubBackend(kind: .universal))
        model.progress = PlaybackProgress(time: 3299, duration: 3379.07)
        model.skipSegments = SkipSegments([.outro: SkipSegment(kind: .outro, start: 3298, end: 3379.8)])

        #expect(model.activeSkip == nil, "ending a finale is not a useful skip destination")
        model.allowsEndSkip = true
        #expect(model.activeSkip?.kind == .outro, "a playable next episode makes the same segment useful")

        model.allowsEndSkip = false
        model.skipSegments = SkipSegments([.outro: SkipSegment(kind: .outro, start: 3298, end: 3340)])
        #expect(model.activeSkip?.kind == .outro, "a stinger after the credits remains a useful destination")
    }

    @Test("auto-skip gives credits a cancellable countdown before ending the episode")
    func test_autoSkipCreditsWaitsForCountdown() async {
        let model = await self.model(StubBackend(kind: .universal))
        model.autoSkip = true
        model.skipSegments = SkipSegments([.outro: SkipSegment(kind: .outro, start: 3298, end: 3379.8)])
        model.allowsEndSkip = true
        let start = ContinuousClock.now

        model.progress = PlaybackProgress(time: 3299, duration: 3379.07)
        model.maybeAutoSkip(now: start)
        #expect(model.autoSkipPrompt?.segment.kind == .outro)
        #expect(!model.finished)

        model.progress = PlaybackProgress(time: 3300.5, duration: 3379.07)
        model.maybeAutoSkip(now: start.advanced(by: AutoSkipPolicy.countdown - .milliseconds(100)))
        #expect(!model.finished, "the countdown has not completed")
        #expect(model.autoSkipPrompt?.secondsRemaining == 1)

        model.maybeAutoSkip(now: start.advanced(by: AutoSkipPolicy.countdown))
        #expect(model.finished)
    }

    @Test("cancelling auto-skip leaves the segment playing")
    func test_cancelAutoSkip() async {
        let model = await self.model(StubBackend(kind: .universal))
        model.autoSkip = true
        model.skipSegments = SkipSegments([.intro: SkipSegment(kind: .intro, start: 10, end: 70)])
        model.progress = PlaybackProgress(time: 10, duration: 1800)
        let start = ContinuousClock.now

        model.maybeAutoSkip(now: start)
        model.cancelAutoSkip()
        model.maybeAutoSkip(now: start.advanced(by: .seconds(10)))

        #expect(model.progress.time == 10)
        #expect(model.autoSkipPrompt == nil)
    }

    @Test("an auto-skip the player undid is tried again, but scrubbing back later is left alone")
    func test_undoneAutoSkipIsRetried() async {
        let model = await self.model(StubBackend(kind: .universal))
        model.autoSkip = true
        model.skipSegments = SkipSegments([.intro: SkipSegment(kind: .intro, start: 0, end: 110)])
        let start = ContinuousClock.now

        // The skip fired, then the opening scrub put the playhead back at the start of the intro.
        model.progress = PlaybackProgress(time: 3, duration: 3800)
        model.maybeAutoSkip(now: start)
        model.maybeAutoSkip(now: start.advanced(by: AutoSkipPolicy.countdown))
        #expect(model.progress.time == 110)
        model.progress = PlaybackProgress(time: 3, duration: 3800)
        model.maybeAutoSkip(now: start.advanced(by: AutoSkipPolicy.countdown + .seconds(3)))
        #expect(model.progress.time == 110)

        // A minute on, the viewer scrubbed back into the intro: not yanked forward.
        model.progress = PlaybackProgress(time: 30, duration: 3800)
        model.maybeAutoSkip(now: start.advanced(by: .seconds(60)))
        #expect(model.progress.time == 30)
    }

    @Test("skipping an intro still seeks past it")
    func test_skipIntroSeeks() async {
        let model = await self.model(StubBackend(kind: .universal))
        model.progress = PlaybackProgress(time: 70, duration: 3379)
        model.skipSegments = SkipSegments([.intro: SkipSegment(kind: .intro, start: 60, end: 120)])

        model.skipActiveSegment()
        #expect(!model.finished)
        #expect(model.progress.time == 120)
    }

    @Test("the tvOS skip overlay stops auto-skip while counting down and skips manually afterwards")
    func test_skipOverlayCancelsDuringCountdown() {
        let overlay = SkipOverlay(frame: .zero)
        let locale = Locale(identifier: "en_US")
        var skips = 0
        var cancels = 0

        overlay.update(label: "Skip Credits", countdown: 8, locale: locale,
                       onSkip: { skips += 1 }, onCancel: { cancels += 1 })
        #expect(overlay.displayedTitle == "Keep Watching")
        #expect(overlay.displayedSubtitle == "Auto-skip in 8s")

        overlay.activate()
        #expect(cancels == 1)
        #expect(skips == 0)

        overlay.update(label: "Skip Credits", countdown: nil, locale: locale,
                       onSkip: { skips += 1 }, onCancel: nil)
        #expect(overlay.displayedTitle == "Skip Credits")
        #expect(overlay.displayedSubtitle == nil)

        overlay.activate()
        #expect(skips == 1)
    }
}
