import DenKit
import Testing
@testable import DenLibraryClient

/// UX-01 — proves an in-progress title resumes at its saved position (PlayRoute.startAt was
/// always 0, so Continue Watching restarted from the beginning).
@MainActor
@Suite("Resume (UX-01)")
struct ResumeTests {
    @Test("legacy fallback: resume seconds = saved fraction × runtime when no exact position stored")
    func test_resume_startsAtSavedPosition() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let id = MediaIdentifier(550, .movie)
        await model.updateProgress(id, to: 0.5)                          // → in-progress at 50%, no timeSeconds
        #expect(model.resumeStart(for: id, runtimeMinutes: 100) == 3000) // 0.5 × 100 × 60 (legacy record)
        #expect(model.resumeStart(for: id, runtimeMinutes: nil) == 0)    // unknown runtime, no exact seconds
        #expect(model.resumeStart(for: MediaIdentifier(1, .movie), runtimeMinutes: 100) == 0) // not saved
    }

    @Test("exact position wins: resume uses the stored timeSeconds, not fraction × TMDB runtime")
    func test_resume_prefersExactSeconds() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let id = MediaIdentifier(603, .movie)
        // TMDB runtime (100 min) × fraction (0.5) = 3000, but the player saved 1275s exactly (e.g. a
        // 42.5-min episode/film whose true length ≠ the rounded runtime). The exact value must win.
        await model.updateProgress(id, to: 0.5, timeSeconds: 1275)
        #expect(model.resumeStart(for: id, runtimeMinutes: 100) == 1275)
        #expect(model.resumeStart(for: id, runtimeMinutes: nil) == 1275)   // no runtime needed
    }

    @Test("a movie saved at 5 s or less starts from the beginning, as on Den Web")
    func test_resume_minimumSeconds() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let early = MediaIdentifier(604, .movie)
        await model.updateProgress(early, to: 0.1, timeSeconds: 5)
        #expect(model.resumeStart(for: early, runtimeMinutes: 100) == 0)
        let past = MediaIdentifier(605, .movie)
        await model.updateProgress(past, to: 0.1, timeSeconds: 6)
        #expect(model.resumeStart(for: past, runtimeMinutes: 100) == 6)
    }
}
