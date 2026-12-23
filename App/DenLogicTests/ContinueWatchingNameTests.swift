import DenKit
import Foundation
import Testing
@testable import Den

/// Where a Continue Watching row takes a series' NAME from when the episode store has none of its own.
///
/// Its own file because `WatchProgressTests` is at its length limit, not because the subject differs: this is
/// the same store, one step before hydration has fetched anything.
@MainActor
@Suite("Continue Watching names")
struct ContinueWatchingNameTests {
    private func season(_ n: Int, _ episodes: Int) -> Season {
        Season(id: TMDBID(9000 + n), seasonNumber: n, name: "Season \(n)", overview: "",
               posterPath: nil, episodeCount: episodes, airDate: nil)
    }

    /// A tracker pull writes bare flags and no mark, and a flag carries no name. The library already holds the
    /// record that pull created, so reading the name from there is the difference between the row carrying the
    /// series now and carrying it a cycle later — and for a series with no mark, that cycle is a launch.
    @Test("a flag-only series takes its name from the library when nothing else has one")
    func test_continueWatching_namesFromTheLibraryRecord() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(95396, .tv)
        store.noteShape(series: series, seasons: [season(1, 6)], lastAired: nil, backdropPath: nil)
        store.noteWatchedFromTracker((1...4).map { (series: series, coord: EpisodeCoord(season: 1, episode: $0)) })
        #expect(store.continueWatching().isEmpty, "nothing this store holds knows its name")
        let entry = store.continueWatching(named: { id in
            MediaItem(identifier: id, title: "Veronika", overview: "", posterPath: "/v.jpg",
                      backdropPath: nil, voteAverage: 7.6, releaseDate: nil)
        }).first { $0.id == series }
        #expect(entry?.series.title == "Veronika", "so the library's record supplies it")
        #expect(entry?.coord == EpisodeCoord(season: 1, episode: 5), "next after the furthest watched episode")
    }
}
