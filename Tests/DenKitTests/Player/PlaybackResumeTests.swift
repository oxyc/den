import Testing
@testable import DenKit

/// Every episode and movie Play on the Apple TV and the iPhone resumes through this rule.
@Suite("PlaybackResume")
struct PlaybackResumeTests {
    @Test("a part-watched episode resumes at its saved seconds")
    func test_resumesSavedSeconds() {
        #expect(PlaybackResume.episodeStart(progress: 0.4, seconds: 900, episodeRuntimeMinutes: 45) == 900)
        #expect(PlaybackResume.episodeStart(progress: 0.4, seconds: 900, episodeRuntimeMinutes: nil) == 900)
    }

    /// Den Web's `resumeSeekSeconds` is `at > 5`; the Apple apps used to resume any positive second.
    @Test("an episode at 5 s or less is a start, as on the web")
    func test_minimumSeconds() {
        #expect(PlaybackResume.minimumSeconds == 5)
        #expect(PlaybackResume.episodeStart(progress: 0.01, seconds: 3, episodeRuntimeMinutes: 45) == 0)
        #expect(PlaybackResume.episodeStart(progress: 0.01, seconds: 5, episodeRuntimeMinutes: 45) == 0)
        #expect(PlaybackResume.episodeStart(progress: 0.01, seconds: 5.5, episodeRuntimeMinutes: 45) == 5.5)
    }

    @Test("a finished episode starts again")
    func test_finishedRestarts() {
        #expect(PlaybackResume.episodeStart(progress: 1, seconds: 2_400, episodeRuntimeMinutes: 45) == 0)
        #expect(PlaybackResume.episodeStart(progress: LibraryRecord.watchedThreshold, seconds: 2_000,
                                            episodeRuntimeMinutes: nil) == 0)
    }

    @Test("an episode with no usable position starts from the beginning")
    func test_noPosition() {
        #expect(PlaybackResume.episodeStart(progress: 0.4, seconds: nil, episodeRuntimeMinutes: 45) == 0)
        #expect(PlaybackResume.episodeStart(progress: 0.4, seconds: 0, episodeRuntimeMinutes: 45) == 0)
        #expect(PlaybackResume.episodeStart(progress: 0.4, seconds: -5, episodeRuntimeMinutes: 45) == 0)
        #expect(PlaybackResume.episodeStart(progress: 0.4, seconds: .nan, episodeRuntimeMinutes: 45) == 0)
    }

    /// The Apple TV used to open a corrupt position past the end of the file, which wedges the engine; the iPhone
    /// restarted it.
    @Test("a position well past the episode's own runtime restarts; within the 10% margin it resumes")
    func test_pastRuntime() {
        #expect(PlaybackResume.episodeStart(progress: 0.4, seconds: 9_000, episodeRuntimeMinutes: 45) == 0)
        #expect(PlaybackResume.episodeStart(progress: 0.4, seconds: 2_971, episodeRuntimeMinutes: 45) == 0)
        #expect(PlaybackResume.episodeStart(progress: 0.4, seconds: 2_970, episodeRuntimeMinutes: 45) == 2_970)
    }

    /// Callers pass nil rather than the series' average: a 70-minute finale of a 45-minute series, stopped at
    /// 55 minutes, would otherwise restart.
    @Test("without the episode's own runtime the past-the-end check is skipped")
    func test_noEpisodeRuntime() {
        #expect(PlaybackResume.episodeStart(progress: 0.8, seconds: 3_300, episodeRuntimeMinutes: nil) == 3_300)
        #expect(PlaybackResume.episodeStart(progress: 0.4, seconds: 9_000, episodeRuntimeMinutes: 0) == 9_000)
    }

    @Test("a movie resumes at its exact seconds, else progress × runtime")
    func test_movieStart() {
        #expect(PlaybackResume.movieStart(progress: 0.2, seconds: 1_275, runtimeMinutes: 100) == 1_275)
        #expect(PlaybackResume.movieStart(progress: 0.5, seconds: nil, runtimeMinutes: 100) == 3_000)
        #expect(PlaybackResume.movieStart(progress: 0.5, seconds: 0, runtimeMinutes: 100) == 3_000)
        #expect(PlaybackResume.movieStart(progress: 0.5, seconds: nil, runtimeMinutes: nil) == 0)
        #expect(PlaybackResume.movieStart(progress: 0.5, seconds: .nan, runtimeMinutes: 0) == 0)
    }

    @Test("a movie at 5 s or less is a start, as on the web")
    func test_movieMinimumSeconds() {
        #expect(PlaybackResume.movieStart(progress: 0.001, seconds: 3, runtimeMinutes: 100) == 0)
        #expect(PlaybackResume.movieStart(progress: 0.001, seconds: 5, runtimeMinutes: 100) == 0)
        #expect(PlaybackResume.movieStart(progress: 0.001, seconds: 5.5, runtimeMinutes: 100) == 5.5)
        // 0.0005 × 100 min = 3 s estimated from a legacy record: still a start.
        #expect(PlaybackResume.movieStart(progress: 0.0005, seconds: nil, runtimeMinutes: 100) == 0)
    }
}
