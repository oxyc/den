import Testing
@testable import DenKit

/// The tvOS dismissed receipt, the iPhone player and the iPhone dismissed receipt all decide durability here.
@Suite("PlaybackReceiptCoverage")
struct PlaybackReceiptCoverageTests {
    @Test("dropping below watched after a finished viewing starts the next viewing")
    func test_viewing_replay() {
        #expect(PlaybackReceiptCoverage.viewing(prior: 4, priorProgress: 1, progress: 0.6) == 5)
        #expect(PlaybackReceiptCoverage.viewing(prior: 0, priorProgress: 0.95, progress: 0.2) == 1)
    }

    @Test("continuing an unfinished viewing, or finishing again, keeps the viewing")
    func test_viewing_same() {
        #expect(PlaybackReceiptCoverage.viewing(prior: 4, priorProgress: 0.3, progress: 0.6) == 4)
        #expect(PlaybackReceiptCoverage.viewing(prior: 4, priorProgress: 1, progress: 0.95) == 4)
        #expect(PlaybackReceiptCoverage.viewing(prior: 0, priorProgress: 0, progress: 0) == 0)
    }

    @Test("a paused row at the same place in the same viewing covers")
    func test_covers_exact() {
        #expect(PlaybackReceiptCoverage.covers(
            progress: 0.6, seconds: 1_440, playing: false, viewing: 5,
            desiredProgress: 0.6, desiredSeconds: 1_440, desiredViewing: 5))
        #expect(PlaybackReceiptCoverage.covers(
            progress: 0.7, seconds: 100, playing: nil, viewing: 5,
            desiredProgress: 0.6, desiredSeconds: 1_440, desiredViewing: 5), "further on covers whatever the seconds")
    }

    @Test("another viewing never covers, even when further on")
    func test_covers_otherViewing() {
        #expect(!PlaybackReceiptCoverage.covers(
            progress: 1, seconds: 2_400, playing: false, viewing: 4,
            desiredProgress: 0.6, desiredSeconds: 1_440, desiredViewing: 5))
        #expect(!PlaybackReceiptCoverage.covers(
            progress: 1, seconds: 2_400, playing: false, viewing: 6,
            desiredProgress: 1, desiredSeconds: 2_400, desiredViewing: 5))
        #expect(!PlaybackReceiptCoverage.covers(
            progress: 0.6, seconds: 1_440, playing: false, viewing: nil,
            desiredProgress: 0.6, desiredSeconds: 1_440, desiredViewing: 0), "no row is no receipt")
    }

    @Test("a playing, earlier or missing row does not cover")
    func test_covers_refusals() {
        #expect(!PlaybackReceiptCoverage.covers(
            progress: 0.6, seconds: 1_440, playing: true, viewing: 5,
            desiredProgress: 0.6, desiredSeconds: 1_440, desiredViewing: 5))
        #expect(!PlaybackReceiptCoverage.covers(
            progress: 0.5, seconds: 1_440, playing: false, viewing: 5,
            desiredProgress: 0.6, desiredSeconds: 1_440, desiredViewing: 5))
        #expect(!PlaybackReceiptCoverage.covers(
            progress: nil, seconds: 1_440, playing: false, viewing: 5,
            desiredProgress: 0.6, desiredSeconds: 1_440, desiredViewing: 5))
        #expect(!PlaybackReceiptCoverage.covers(
            progress: .nan, seconds: 1_440, playing: false, viewing: 5,
            desiredProgress: 0.6, desiredSeconds: 1_440, desiredViewing: 5))
    }

    @Test("at an equal fraction the seconds decide, unless there are none to compare")
    func test_covers_seconds() {
        #expect(!PlaybackReceiptCoverage.covers(
            progress: 0.6, seconds: 1_400, playing: false, viewing: 5,
            desiredProgress: 0.6, desiredSeconds: 1_440, desiredViewing: 5))
        #expect(!PlaybackReceiptCoverage.covers(
            progress: 0.6, seconds: nil, playing: false, viewing: 5,
            desiredProgress: 0.6, desiredSeconds: 1_440, desiredViewing: 5))
        #expect(PlaybackReceiptCoverage.covers(
            progress: 0.6, seconds: nil, playing: false, viewing: 5,
            desiredProgress: 0.6, desiredSeconds: 0, desiredViewing: 5))
        #expect(PlaybackReceiptCoverage.covers(
            progress: 0.6, seconds: nil, playing: false, viewing: 5,
            desiredProgress: 0.6, desiredSeconds: .infinity, desiredViewing: 5))
    }
}
