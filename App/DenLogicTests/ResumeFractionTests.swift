import Testing
import DenKit
@testable import Den

/// PlayerView.resumeFraction — what's worth persisting for Continue Watching / resume.
@MainActor
@Suite("Resume fraction")
struct ResumeFractionTests {
    @Test("records ≥2% in, or ≥8s into a long episode; skips otherwise / unknown duration")
    func test_resumeFraction() {
        // Unknown duration → nothing to record.
        let played = PlaybackProgressPersistencePolicy.Evidence(sourceEverPlayed: true)
        #expect(PlaybackProgressPersistencePolicy.fraction(
            duration: 0, time: 50, content: .episode, evidence: played
        ) == nil)
        // 5s into a 47-min episode = 0.18% → an accidental open, too little.
        #expect(PlaybackProgressPersistencePolicy.fraction(
            duration: 2820, time: 5, content: .episode, evidence: played
        ) == nil)
        // 10s into the same episode → under 2% but past 8s → record, so a crash resumes THIS episode.
        #expect(PlaybackProgressPersistencePolicy.fraction(
            duration: 2820, time: 10, content: .episode, evidence: played
        ) != nil)
        // 50% through a movie → record that fraction.
        #expect(PlaybackProgressPersistencePolicy.fraction(
            duration: 100, time: 50, content: .episode, evidence: played
        ) == 0.5)
    }

    @Test("a natural end is persisted as watched even when the backend's final clock is short")
    func test_persistedFraction_naturalEnd() {
        #expect(PlaybackProgressPersistencePolicy.fraction(
            duration: 100, time: 91, content: .movie, evidence: .init(naturallyFinished: true)
        ) == 1)
        #expect(PlaybackProgressPersistencePolicy.fraction(
            duration: 100, time: 91, content: .movie,
            evidence: .init(creditsReached: true, sourceEverPlayed: true)
        ) == 1)
        #expect(PlaybackProgressPersistencePolicy.fraction(
            duration: 100, time: 91, content: .movie, evidence: .init(sourceEverPlayed: true)
        ) == 0.91)
    }

    @Test("an advancing playhead persists even when the engine never raises its first-frame signal")
    func test_persistableFraction_playheadEvidence() {
        let advanced = PlaybackProgressPersistencePolicy.fraction(
            duration: 3000, time: 1500, content: .episode,
            evidence: .init(sourceEverPlayed: true))
        #expect(advanced == 0.5)

        let unread = PlaybackProgressPersistencePolicy.fraction(
            duration: 3000, time: 1500, content: .episode, evidence: .init())
        #expect(unread == nil, "read-ahead without playback must not bank an unseen position")

        let finished = PlaybackProgressPersistencePolicy.fraction(
            duration: 3000, time: 2730, content: .episode,
            evidence: .init(naturallyFinished: true))
        #expect(finished == 1, "the EOF event itself is authoritative playback evidence")
    }
}
