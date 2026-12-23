import DenKit
import Foundation
import Testing
@testable import Den

/// Tracker pulls: the bare watched bits a tracker reports, beside the resume points the viewer made.
extension WatchProgressTests {
    @Test("a big tracker pull records watched bits without evicting resume points")
    func test_trackerPull_keepsResumePoints() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let watching = MediaIdentifier(7, .tv)
        store.record(series: watching, season: 2, episode: 3, fraction: 0.4, seriesItem: show(watching),
                     timeSeconds: 1200)
        let history = MediaIdentifier(8, .tv)
        store.noteWatchedFromTracker((1...1_000).map { (history, EpisodeCoord(season: 1, episode: $0)) })
        #expect(store.isWatched(series: history, season: 1, episode: 999))
        #expect(store.resumeSeconds(series: watching, season: 2, episode: 3) == 1200)
        #expect(store.continueWatching().contains { $0.id == watching })
    }

    @Test("a tracker's watched bit doesn't override an explicit un-watch")
    func test_trackerPull_respectsUnwatch() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(9, .tv)
        store.markEpisode(series: series, season: 1, episode: 1, watched: true)
        store.markEpisode(series: series, season: 1, episode: 1, watched: false)
        store.noteWatchedFromTracker([(series, EpisodeCoord(season: 1, episode: 1))])
        #expect(!store.isWatched(series: series, season: 1, episode: 1))
    }
}
