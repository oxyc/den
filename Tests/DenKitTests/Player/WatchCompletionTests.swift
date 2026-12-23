import Testing
@testable import DenKit

@Suite("WatchCompletion")
struct WatchCompletionTests {
    @Test("SkipDB's outro is where the credits start")
    func test_creditsStart_outro() {
        #expect(WatchCompletion.creditsStart(outro: 2520, chapters: [], duration: 2640) == 2520)
    }

    @Test("a credits-named chapter stands in when SkipDB has nothing")
    func test_creditsStart_chapter() {
        let chapters = [(name: "Opening", start: 0.0), (name: "Part A", start: 90.0), (name: " Ending ", start: 1300.0)]
        #expect(WatchCompletion.creditsStart(outro: nil, chapters: chapters, duration: 1420) == 1300)
    }

    @Test("an early outro or chapter is not the credits")
    func test_creditsStart_frontHalfRejected() {
        #expect(WatchCompletion.creditsStart(outro: 60, chapters: [(name: "ED", start: 100)], duration: 1400) == nil)
        #expect(WatchCompletion.creditsStart(outro: 900, chapters: [], duration: 0) == nil)
    }

    @Test("a credits chapter is a segment to the next chapter, or to the end")
    func test_creditsChapter() {
        let toEnd = WatchCompletion.creditsChapter(chapters: [(name: "Part A", start: 0), (name: "Credits", start: 2500)],
                                                   duration: 2640)
        #expect(toEnd == SkipSegment(kind: .outro, start: 2500, end: 2640))
        let stinger = WatchCompletion.creditsChapter(
            chapters: [(name: "End Credits", start: 2500), (name: "Post-credits", start: 2600)], duration: 2640)
        #expect(stinger == SkipSegment(kind: .outro, start: 2500, end: 2600))
        #expect(WatchCompletion.creditsChapter(chapters: [(name: "Credits", start: 100)], duration: 2640) == nil)
    }

    @Test("reaching the credits start counts, just before it doesn't")
    func test_reachedCredits() {
        #expect(WatchCompletion.reachedCredits(time: 2520, duration: 2640, outro: 2520, chapters: []))
        #expect(!WatchCompletion.reachedCredits(time: 2519, duration: 2640, outro: 2520, chapters: []))
        #expect(!WatchCompletion.reachedCredits(time: 2600, duration: 2640, outro: nil, chapters: []))
    }

    @Test("a credits chapter counts without SkipDB, an early outro never does")
    func test_reachedCredits_chapterAndEarlyOutro() {
        let chapters = [(name: "Part A", start: 0.0), (name: "Credits", start: 2500.0)]
        #expect(WatchCompletion.reachedCredits(time: 2510, duration: 2640, outro: nil, chapters: chapters))
        #expect(!WatchCompletion.reachedCredits(time: 200, duration: 2640, outro: 120, chapters: []))
        #expect(!WatchCompletion.reachedCredits(time: 2600, duration: 0, outro: 2500, chapters: []))
    }

    /// The iPhone used to build its evidence without `creditsReached`, so stopping in the credits left the
    /// episode at 0.94 and on Continue Watching while the TV and the web marked it watched.
    @Test("stopping in the credits persists as watched")
    func test_creditsMakeTheFractionWatched() {
        let reached = WatchCompletion.reachedCredits(time: 2500, duration: 2640, outro: 2450, chapters: [])
        let fraction = PlaybackProgressPersistencePolicy.fraction(
            duration: 2640, time: 2500, content: .episode,
            evidence: .init(creditsReached: reached, sourceEverPlayed: true))
        #expect(fraction == 1)
    }
}
