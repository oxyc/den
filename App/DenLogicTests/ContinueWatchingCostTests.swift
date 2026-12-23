import DenKit
import Foundation
import Testing
@testable import Den

/// What rebuilding Continue Watching costs at the den-core boundary while a film plays.
///
/// The player saves a movie's position every three seconds; each save is a library change, and every
/// surface showing the row rebuilds it on a library change. The device log measured `continue_entry` at
/// 15,140 calls a minute during playback — every series asked again on every save, though no series changed.
/// A series' `continue_entry` is asked once per change; the row places each series by the answer kept for it
/// (`ContinueWatching.row`) without crossing the boundary.
@MainActor
@Suite("Continue Watching asks den-core once per change")
struct ContinueWatchingCostTests {
    private static let seriesCount = 40
    /// A minute of playback: one progress save every three seconds.
    private static let savesPerMinute = 20

    private func store(counting calls: Counter) -> EpisodeProgressStore {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        for n in 1...Self.seriesCount {
            let id = MediaIdentifier(1000 + n, .tv)
            store.record(series: id, season: 1, episode: 2, fraction: 0.5, seriesItem: show(id), timeSeconds: 600)
        }
        store.decideContinue = { input in
            calls.value += 1
            return ContinueWatching.decide(input)
        }
        return store
    }

    private func show(_ id: MediaIdentifier) -> MediaItem {
        MediaItem(identifier: id, title: "Show \(id.id.rawValue)", overview: "", posterPath: "/p.jpg",
                  backdropPath: nil, voteAverage: 8, releaseDate: nil)
    }

    @Test("a minute of a movie playing asks den-core about each series once, not on every save")
    func playbackMinute() async {
        let store = store(counting: Counter())
        let library = LibraryModel(store: InMemoryLibraryStore())
        let movie = MediaIdentifier(65057, .movie)

        let tally = SyncCoreTally()
        var shown = 0
        for save in 1...Self.savesPerMinute {
            await library.updateProgress(movie, to: Double(save) / 100, timeSeconds: Double(save * 3))
            shown = await SyncCoreTally.$current.withValue(tally) {
                await ContinueItem.list(episodeProgress: store, library: library).count
            }
        }

        #expect(shown == Self.seriesCount + 1, "every series and the movie are on the row")
        #expect(tally.byOp == ["continue_entry": Self.seriesCount],
                "each series asked once, not \(Self.seriesCount) × \(Self.savesPerMinute): \(tally.byOp)")

        // A change to one series is asked about again, and only that series.
        let changed = MediaIdentifier(1001, .tv)
        store.record(series: changed, season: 1, episode: 3, fraction: 0.1, seriesItem: show(changed), timeSeconds: 60)
        let entry = await SyncCoreTally.$current.withValue(tally) {
            await ContinueItem.list(episodeProgress: store, library: library).first { $0.id == changed }
        }
        #expect(tally.byOp["continue_entry"] == Self.seriesCount + 1)
        if case .episode(let episode) = entry {
            #expect(episode.coord == EpisodeCoord(season: 1, episode: 3), "the answer follows the change")
        } else {
            Issue.record("the changed series left the row")
        }
    }

    @Test("the retained main-thread cache never memoizes a refused decision")
    func refusedDecisionRetries() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let id = MediaIdentifier(8_001, .tv)
        store.record(series: id, season: 1, episode: 2, fraction: 0.4, seriesItem: show(id), timeSeconds: 600)
        var calls = 0
        store.decideContinue = { input in
            calls += 1
            return calls == 1
                ? .none(code: "refused", reason: "injected")
                : ContinueWatching.decide(input)
        }

        for _ in 0..<3 { _ = store.continueWatchingReport() }
        #expect(calls == 2, "one refusal, one recovery, then the answer is kept")
    }

    @Test("the library calling a series watched is a change the policy is asked about")
    func titleWatchedIsPartOfTheInput() async {
        let calls = Counter()
        let store = store(counting: calls)
        let library = LibraryModel(store: InMemoryLibraryStore())
        _ = store.continueWatchingReport(titleWatched: { library.isWatched($0) })
        let before = calls.value

        await library.markWatched(MediaIdentifier(1002, .tv))
        _ = store.continueWatchingReport(titleWatched: { library.isWatched($0) })

        #expect(calls.value == before + 1)
    }

    private final class Counter { var value = 0 }
}
