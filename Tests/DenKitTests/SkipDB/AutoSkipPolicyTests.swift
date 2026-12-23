import Foundation
import Testing
@testable import DenKit

@Suite("AutoSkipPolicy")
struct AutoSkipPolicyTests {
    private let intro = SkipSegment(kind: .intro, start: 10, end: 70)
    private let recap = SkipSegment(kind: .recap, start: 80, end: 120)
    private let length: TimeInterval = 2_400

    private func tick(_ policy: inout AutoSkipPolicy, _ segment: SkipSegment?, _ start: ContinuousClock.Instant,
                      _ seconds: Double, enabled: Bool = true) -> AutoSkipPolicy.Output {
        policy.update(active: segment, duration: length, enabled: enabled,
                      now: start.advanced(by: .milliseconds(Int(seconds * 1000))))
    }

    @Test("an eight-second countdown, then the skip at the exact deadline")
    func exactDeadline() {
        var policy = AutoSkipPolicy()
        let start = ContinuousClock.now
        #expect(tick(&policy, intro, start, 0) == .init(prompt: .init(segment: intro, secondsRemaining: 8)))
        #expect(tick(&policy, intro, start, 7) == .init(prompt: .init(segment: intro, secondsRemaining: 1)))
        #expect(tick(&policy, intro, start, 8) == .init(skip: .seek(to: intro.end), attempt: 1))
    }

    /// The iPhone used to forget a Cancel once the playhead left the segment; the TV and the web keep it.
    @Test("cancel keeps that kind offer-only for the rest of the play; another kind still counts down")
    func cancelLastsThePlay() {
        var policy = AutoSkipPolicy()
        let start = ContinuousClock.now
        _ = tick(&policy, intro, start, 0)
        policy.cancel()
        #expect(tick(&policy, intro, start, 8) == .none)
        #expect(tick(&policy, nil, start, 9) == .none)
        #expect(tick(&policy, intro, start, 10) == .none, "re-entering the cancelled kind gets no new countdown")
        #expect(tick(&policy, recap, start, 11) == .init(prompt: .init(segment: recap, secondsRemaining: 8)))
    }

    @Test("a seek inside the counting-down segment cancels it; one outside only drops the countdown")
    func viewerSeeks() {
        var policy = AutoSkipPolicy()
        let start = ContinuousClock.now
        _ = tick(&policy, intro, start, 0)
        policy.viewerSeeked(to: intro.end + 1)
        #expect(tick(&policy, intro, start, 1) == .init(prompt: .init(segment: intro, secondsRemaining: 8)),
                "leaving and coming back starts a fresh countdown")

        policy.viewerSeeked(to: intro.start + 1)
        #expect(tick(&policy, intro, start, 2) == .none, "seeking within the segment means watching it")
        policy.viewerSeeked(to: intro.end + 1)
        #expect(tick(&policy, intro, start, 3) == .none, "and that holds for the rest of the play")
    }

    @Test("leaving a segment mid-countdown drops it; coming back starts over")
    func leavingDropsTheCountdown() {
        var policy = AutoSkipPolicy()
        let start = ContinuousClock.now
        _ = tick(&policy, intro, start, 0)
        _ = tick(&policy, nil, start, 5)
        #expect(tick(&policy, intro, start, 6) == .init(prompt: .init(segment: intro, secondsRemaining: 8)))
    }

    @Test("a skip the engine undid is retried twice, two seconds apart, inside ten seconds")
    func undoneSkipIsRetried() {
        var policy = AutoSkipPolicy()
        let start = ContinuousClock.now
        _ = tick(&policy, intro, start, 0)
        #expect(tick(&policy, intro, start, 8).skip == .seek(to: intro.end))
        #expect(tick(&policy, intro, start, 9) == .none, "too soon: the seek may still be landing")
        #expect(tick(&policy, intro, start, 10) == .init(skip: .seek(to: intro.end), attempt: 2))
        #expect(tick(&policy, intro, start, 12) == .init(skip: .seek(to: intro.end), attempt: 3))
        #expect(tick(&policy, intro, start, 14) == .none, "three tries at most")
    }

    @Test("scrubbing back into a skipped segment later is left alone, manual or automatic")
    func settledAfterTheRetryWindow() {
        var policy = AutoSkipPolicy()
        let start = ContinuousClock.now
        #expect(policy.skipped(intro, duration: length, now: start) == .seek(to: intro.end))
        #expect(tick(&policy, intro, start, 30) == .none)
    }

    @Test("credits that run to the end finish the title instead of seeking past it")
    func creditsToTheEndFinish() {
        var policy = AutoSkipPolicy()
        let credits = SkipSegment(kind: .outro, start: 3298, end: 3379.8)
        #expect(policy.skipped(credits, duration: 3379.07, now: .now) == .finish)
        let stinger = SkipSegment(kind: .outro, start: 3298, end: 3340)
        #expect(policy.skipped(stinger, duration: 3379.07, now: .now) == .seek(to: 3340))
        let unknown = SkipSegment(kind: .intro, start: 0, end: 90)
        #expect(policy.skipped(unknown, duration: 0, now: .now) == .seek(to: 90))
    }

    @Test("disabled, low confidence and reset")
    func suppressionAndReset() {
        var policy = AutoSkipPolicy()
        let start = ContinuousClock.now
        let uncertain = SkipSegment(kind: .preview, start: 140, end: 170, confidence: 0.79)
        #expect(tick(&policy, uncertain, start, 0) == .none, "below the bar it only offers the button")
        #expect(tick(&policy, recap, start, 1, enabled: false) == .none)
        _ = tick(&policy, recap, start, 2)
        policy.cancel()
        policy.reset()
        #expect(tick(&policy, recap, start, 3) == .init(prompt: .init(segment: recap, secondsRemaining: 8)))
    }

    @Test("a credits chapter stands in for a missing SkipDB outro")
    func creditsChapterFallback() {
        let chapters = [(name: "Part A", start: 0.0), (name: "Credits", start: 2500.0), (name: "Stinger", start: 2600.0)]
        let fallback = AutoSkipPolicy.active(in: .none, chapters: chapters, time: 2510, duration: 2640,
                                             allowsEndSkip: false)
        #expect(fallback == SkipSegment(kind: .outro, start: 2500, end: 2600))
        let outro = SkipSegment(kind: .outro, start: 2450, end: 2550)
        #expect(AutoSkipPolicy.active(in: SkipSegments([.outro: outro]), chapters: chapters, time: 2560,
                                      duration: 2640, allowsEndSkip: false) == nil,
                "a SkipDB outro wins over the chapter, even once the playhead is past it")
    }

    @Test("credits to the end are offered only with a next episode to hand over to")
    func endSkipNeedsANextEpisode() {
        let credits = SkipSegments([.outro: SkipSegment(kind: .outro, start: 3298, end: 3379.8)])
        #expect(AutoSkipPolicy.active(in: credits, chapters: [], time: 3299, duration: 3379.07,
                                      allowsEndSkip: false) == nil)
        #expect(AutoSkipPolicy.active(in: credits, chapters: [], time: 3299, duration: 3379.07,
                                      allowsEndSkip: true)?.kind == .outro)
        let stinger = SkipSegments([.outro: SkipSegment(kind: .outro, start: 3298, end: 3340)])
        #expect(AutoSkipPolicy.active(in: stinger, chapters: [], time: 3299, duration: 3379.07,
                                      allowsEndSkip: false)?.kind == .outro)
    }

    /// den-edge#1466: the web ignores an outro starting in the front half or before the duration is known.
    @Test("an outro in the front half, or before the duration is known, is never offered")
    func earlyOutroIgnored() {
        let early = SkipSegments([.outro: SkipSegment(kind: .outro, start: 120, end: 150)])
        #expect(AutoSkipPolicy.active(in: early, chapters: [], time: 130, duration: 1320, allowsEndSkip: true) == nil)
        let late = SkipSegments([.outro: SkipSegment(kind: .outro, start: 1200, end: 1250)])
        #expect(AutoSkipPolicy.active(in: late, chapters: [], time: 1210, duration: 0, allowsEndSkip: true) == nil)
    }
}
