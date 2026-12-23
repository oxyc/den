import DenKit
import Foundation
import Testing
@testable import Den

/// What a restored device shows before it has fetched anything, and what the mark cap may throw away.
///
/// Both are the same class of fault: state the TV holds is fine, state it has NOT got yet (a season layout)
/// or has discarded (a resume point) turns into a Continue Watching row that misinforms.
@MainActor
@Suite("Continue Watching after a restore")
struct ContinueWatchingRestoreTests {
    private func store() -> EpisodeProgressStore {
        EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
    }

    private func item(_ id: MediaIdentifier) -> MediaItem {
        MediaItem(identifier: id, title: "Severance", overview: "", posterPath: "/p.jpg",
                  backdropPath: nil, voteAverage: 7.6, releaseDate: nil)
    }

    /// Marks arrive from the record log on a restore; the season shape does not — it is TMDB data fetched per
    /// series. So the row is asked about a finished episode with no idea what follows it.
    @Test("a finished episode with no season layout is not offered as 100 percent complete")
    func test_noLayoutDoesNotClaimCompletion() {
        let store = store()
        let series = MediaIdentifier(95396, .tv)
        store.record(series: series, season: 1, episode: 6, fraction: 1.0, seriesItem: item(series))
        let entry = store.continueWatching().first { $0.id == series }
        #expect(entry != nil, "a started series stays on the row rather than vanishing for a round trip")
        #expect(entry?.coord == EpisodeCoord(season: 1, episode: 6))
        #expect(entry?.fraction == 0, "but nothing claims it is finished while the layout is unknown")
        #expect(entry?.resumeSeconds == 0, "and it is not offered as somewhere to resume")
    }

    /// The contrast that proves the rule is about the CLAIM, not about hiding progress: a part-watched episode
    /// still shows where it got to, because that is a resume position and it is true.
    ///
    /// This case never reaches the no-layout branch, and its name used to claim it did. With nothing finished
    /// the policy has no `front`, so `ahead` holds and it answers `resume` from the mark itself — a layout is
    /// only needed to say what comes NEXT (den-core `series.rs`). The case below covers the branch.
    @Test("a part-watched episode is resumed from its mark, with or without a layout")
    func test_partialProgressResumesFromTheMark() {
        let store = store()
        let series = MediaIdentifier(95396, .tv)
        store.record(series: series, season: 1, episode: 6, fraction: 0.4, seriesItem: item(series))
        let entry = store.continueWatching().first { $0.id == series }
        #expect(entry?.fraction == 0.4)
    }

    /// The no-layout branch carrying progress that is NOT finished — which a lone partial mark cannot produce.
    /// A tracker pull flags a LATER episode watched, so the policy has a `front` past the mark: `ahead` is
    /// false, the resume branch is skipped, and with no season layout it answers none/`no_layout`. Dropping the
    /// series there would throw away a true resume position, so the branch keeps the mark as it stands.
    @Test("a part-watched mark behind a watched flag survives the missing layout")
    func test_noLayoutKeepsProgressBehindAWatchedFlag() {
        let store = store()
        let series = MediaIdentifier(95396, .tv)
        store.record(series: series, season: 1, episode: 6, fraction: 0.4, seriesItem: item(series),
                     timeSeconds: 900)
        store.noteWatchedFromTracker([(series: series, coord: EpisodeCoord(season: 2, episode: 1))])
        let entry = store.continueWatching().first { $0.id == series }
        #expect(entry?.coord == EpisodeCoord(season: 1, episode: 6), "the mark it holds, not the flag ahead of it")
        #expect(entry?.fraction == 0.4, "unfinished progress is true, so it is kept")
        #expect(entry?.resumeSeconds == 900, "including the position to resume from")
    }

    /// The episode store keeps every row: past the 500 marks the TV used to cap its own store at, the oldest
    /// in-progress mark keeps its resume point and every finished one stays watched.
    @Test("many newer finished marks evict nothing, the oldest in-progress one included")
    func test_capKeepsInProgressMarks() {
        let store = store()
        let watching = MediaIdentifier(1, .tv)
        store.record(series: watching, season: 1, episode: 1, fraction: 0.4, seriesItem: item(watching))
        // 501 finished marks, every one of them newer than the mark above.
        for index in 0...500 {
            store.record(series: MediaIdentifier(1000 + index, .tv), season: 1, episode: 1, fraction: 1.0)
        }
        #expect(store.marks.values.contains { $0.fraction == 0.4 },
                "the oldest mark is the in-progress one, and it is precisely what must not be evicted")
        #expect(store.isWatched(series: MediaIdentifier(1000, .tv), season: 1, episode: 1),
                "and the oldest finished mark is still watched")
    }
}
