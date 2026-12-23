import DenKit
import DenLibraryClient
import Foundation
import Testing

struct LibraryCollectionPresentationTests {
    @Test func filtersSearchesAndSortsWithoutChangingRecords() {
        let records = [record(2, .tv, "Zebra", 2020, at: 20), record(1, .movie, "Alpha", 2024, at: 10)]
        #expect(LibraryCollectionPresentation.records(records, filter: .movies).map(\.title) == ["Alpha"])
        #expect(LibraryCollectionPresentation.records(records, query: "ebr").map(\.title) == ["Zebra"])
        #expect(LibraryCollectionPresentation.records(records, sort: .title).map(\.title) == ["Alpha", "Zebra"])
        #expect(LibraryCollectionPresentation.records(records, sort: .year).map(\.title) == ["Alpha", "Zebra"])
        #expect(records.map(\.title) == ["Zebra", "Alpha"])
    }

    @Test func groupsWatchedMonthsAndPlacesUndatedHistoryLast() {
        var january = record(1, .movie, "January", 2024, at: 10)
        january.watchedAt = Date(timeIntervalSince1970: 1_704_153_600)
        var february = record(3, .movie, "February", 2024, at: 30)
        february.watchedAt = Date(timeIntervalSince1970: 1_707_955_200)
        var earlier = record(2, .tv, "Imported", 2020, at: 20)
        earlier.watchedAt = nil
        let calendar = Calendar(identifier: .gregorian)
        let groups = LibraryCollectionPresentation.watchedGroups(
            [earlier, january, february], calendar: calendar, locale: Locale(identifier: "en_US_POSIX")
        )
        #expect(groups.map(\.id) == ["2024-02", "2024-01", "earlier"])
        #expect(groups.map(\.records.count) == [1, 1, 1])
    }

    @Test func recentResumeUsesPlaybackTimeRatherThanOriginalAddTime() {
        var playedLater = record(1, .movie, "Played later", 2020, at: 1)
        playedLater.status = Stamped(.inProgress, at: Date(timeIntervalSince1970: 2))
        playedLater.progress = Stamped(0.2, at: Date(timeIntervalSince1970: 100))
        var addedLater = record(2, .movie, "Added later", 2020, at: 50)
        addedLater.status = Stamped(.inProgress, at: Date(timeIntervalSince1970: 51))
        addedLater.progress = Stamped(0.3, at: Date(timeIntervalSince1970: 60))
        #expect(LibraryCollectionPresentation.records([addedLater, playedLater]).map(\.title)
                == ["Played later", "Added later"])
    }

    @Test func completedReplayUsesLatestWatchedStatusForSortAndMonth() {
        var replay = record(1, .movie, "Replay", 2020, at: 1)
        replay.watchedAt = Date(timeIntervalSince1970: 1_704_153_600) // January 2024, first watch
        replay.status = Stamped(.watched, at: Date(timeIntervalSince1970: 1_707_955_200)) // February replay
        var firstWatch = record(2, .movie, "First watch", 2020, at: 1)
        let firstWatchDate = Date(timeIntervalSince1970: 1_706_000_000)
        firstWatch.watchedAt = firstWatchDate
        firstWatch.status = Stamped(.watched, at: firstWatchDate)

        #expect(LibraryCollectionPresentation.records([firstWatch, replay]).map(\.title)
                == ["Replay", "First watch"])
        let calendar = Calendar(identifier: .gregorian)
        let groups = LibraryCollectionPresentation.watchedGroups(
            [firstWatch, replay], calendar: calendar, locale: Locale(identifier: "en_US_POSIX")
        )
        #expect(groups.map(\.id) == ["2024-02", "2024-01"])
        #expect(groups.first?.records.map(\.title) == ["Replay"])
    }

    /// The Apple TV's per-type rows and the iPhone's single list ask the same function, so a series the viewer has
    /// started is in both.
    @Test func savedKeepsEveryWatchlistedTitleIncludingStartedSeries() {
        let movie = record(1, .movie, "Movie", 2024, at: 1)
        let waiting = record(2, .tv, "Waiting", 2024, at: 2)
        var started = record(3, .tv, "Started", 2024, at: 3)
        started.progress = Stamped(0.4, at: Date(timeIntervalSince1970: 4))
        let watchlist = [movie, waiting, started]

        #expect(LibraryCollectionPresentation.saved(watchlist).map(\.title) == ["Movie", "Waiting", "Started"])
        #expect(LibraryCollectionPresentation.saved(watchlist, type: .tv).map(\.title) == ["Waiting", "Started"])
        #expect(LibraryCollectionPresentation.saved(watchlist, type: .movie).map(\.title) == ["Movie"])
    }

    private func record(_ id: Int, _ type: MediaType, _ title: String, _ year: Int, at: TimeInterval) -> LibraryRecord {
        let date = Date(timeIntervalSince1970: at)
        return LibraryRecord(id: MediaIdentifier(id, type), status: .watchlist, addedAt: date,
                             title: title, posterPath: "/poster.jpg", year: year, at: date)
    }
}
