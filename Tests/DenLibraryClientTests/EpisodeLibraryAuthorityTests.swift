@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@Suite("Episode library authorities")
struct EpisodeLibraryAuthorityTests {
    private let series = MediaIdentifier(1_393, .tv)

    @Test("an active Watchlist series with no collection rows has the same zero snapshot and point authority")
    func absentCollectionRevisionAuthority() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "collection-authority")
        let media = MediaItem(
            identifier: MediaIdentifier(1_393, .tv), title: "Series", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let record = LibraryRecord(
            id: media.identifier, status: .watchlist, addedAt: Date(), title: media.title, at: Date()
        )
        let standing = try #require(await model.followStanding(library: [record]))

        #expect(standing.collectionRevisions[media.identifier] == 0)
        #expect(await model.collectionRevision(for: media.identifier) == 0)
    }

    @Test("airing schedules commit only under the captured non-suspending authority token")
    func airingScheduleCommitAuthority() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "airing-authority")
        let media = item()
        try await model.note(detail())
        #expect(try await model.record(series: media, season: 1, episode: 1, progress: 1))
        let now = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        let answer = SeriesAiring(
            status: .running, service: nil, next: nil,
            previous: .init(
                season: 1, episode: 2,
                date: TMDBDate.parse(formatter.string(from: yesterday))!
            ),
            seasonPremiere: nil
        )
        let authority = EpisodeAiringCommitAuthority()
        let retired = authority.capture()
        authority.invalidate()

        #expect(!(await model.noteAiring([series.id: answer], now: now, authority: retired)))
        #expect(await model.continueWatching(library: []).isEmpty)
        #expect(await model.noteAiring([series.id: answer], now: now, authority: authority.capture()))
        #expect(await model.continueWatching(library: []).first?.target.episode
            == EpisodeCoord(season: 1, episode: 2))
    }

    private func item() -> MediaItem {
        MediaItem(identifier: series, title: "Series", overview: "", posterPath: nil, backdropPath: nil,
                  voteAverage: 0, releaseDate: nil)
    }

    private func detail() -> MediaDetail {
        MediaDetail(
            identifier: series, title: "Series", overview: "", tagline: nil, posterPath: nil,
            backdropPath: nil, voteAverage: 0, releaseDate: nil, genres: [], runtime: 45,
            status: "Returning Series", homepage: nil,
            seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "",
                             posterPath: nil, episodeCount: 2, airDate: nil)],
            originalLanguage: "en", lastEpisodeToAir: EpisodeCoord(season: 1, episode: 1)
        )
    }
}
