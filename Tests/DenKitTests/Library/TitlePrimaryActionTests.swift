import Foundation
import Testing
@testable import DenKit

/// "Resume" or "Play" on a title page is one decision for Apple TV and the iPhone: both call `TitlePrimaryAction`.
@Suite("Title page Resume vs Play")
struct TitlePrimaryActionTests {
    private func film(_ status: WatchStatus, progress: Double = 0) -> LibraryRecord {
        LibraryRecord(id: MediaIdentifier(1, .movie), status: status, progress: progress,
                      addedAt: Date(timeIntervalSince1970: 1), at: Date(timeIntervalSince1970: 1))
    }

    @Test("a series with one episode finished and the next untouched resumes")
    func finishedEpisodeThenUntouched() {
        let state = SeriesWatchState(watchedCount: 3, totalCount: 10, nextUp: EpisodeCoord(season: 1, episode: 4))
        #expect(TitlePrimaryAction.resumes(mediaType: .tv, series: state, record: nil))
    }

    @Test("a series with nothing watched, or not known yet, plays")
    func nothingWatched() {
        let fresh = SeriesWatchState(watchedCount: 0, totalCount: 10, nextUp: EpisodeCoord(season: 1, episode: 1))
        #expect(!TitlePrimaryAction.resumes(mediaType: .tv, series: fresh, record: nil))
        #expect(!TitlePrimaryAction.resumes(mediaType: .tv, series: nil, record: nil))
    }

    @Test("a film resumes only while it is in progress")
    func filmInProgress() {
        #expect(TitlePrimaryAction.resumes(mediaType: .movie, series: nil, record: film(.inProgress, progress: 0.4)))
        #expect(TitlePrimaryAction.movieResumeFraction(film(.inProgress, progress: 0.4)) == 0.4)
        #expect(!TitlePrimaryAction.resumes(mediaType: .movie, series: nil, record: film(.watched, progress: 1)))
        #expect(!TitlePrimaryAction.resumes(mediaType: .movie, series: nil, record: film(.watchlist)))
        #expect(!TitlePrimaryAction.resumes(mediaType: .movie, series: nil, record: nil))
    }
}
