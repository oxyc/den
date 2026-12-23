@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

/// Dexter: Resurrection (TMDB 259909) as both services answered on 2026-11-22 at 01:05 UTC, when an iPad west of
/// Greenwich (UTC-3, still 21 Nov) was watching it: TMDB dated S2E4 Sunday 22 Nov and still named S2E3 its last
/// aired episode; den-atlas (TVmaze) dated it Friday 20 Nov on Paramount+, where it was out and playing.
@Suite("Episodes out by den-atlas's date count as aired")
struct EpisodeAiredThroughTests {
    private let series = MediaIdentifier(259_909, .tv)
    private let now = ISO8601DateFormatter().date(from: "2026-11-22T01:05:00Z")!
    private let iPadZone = TimeZone(secondsFromGMT: -3 * 3600)!

    private var atlas: SeriesAiring {
        SeriesAiring(
            status: .running, service: "Paramount+",
            next: .init(season: 2, episode: 5, date: TMDBDate.parse("2026-11-27")!),
            previous: .init(season: 2, episode: 4, date: TMDBDate.parse("2026-11-20")!),
            upcoming: [.init(season: 2, episode: 5, date: TMDBDate.parse("2026-11-27")!),
                       .init(season: 2, episode: 6, date: TMDBDate.parse("2026-12-04")!)],
            seasonPremiere: .init(season: 2, date: TMDBDate.parse("2026-10-30")!)
        )
    }

    @Test("the schedule moves TMDB's last aired forward to an episode out by its date, never back")
    func airedThroughRule() throws {
        let schedule = try #require(ContinueWatching.Schedule.of(atlas, now: now, timeZone: iPadZone))
        #expect(schedule.today == "2026-11-21")
        #expect(schedule.airedThrough(EpisodeCoord(season: 2, episode: 3)) == EpisodeCoord(season: 2, episode: 4))
        // S2E5 (27 Nov) is not out: nothing moves past S2E4.
        #expect(schedule.airedThrough(nil) == EpisodeCoord(season: 2, episode: 4))
        // TMDB already ahead stays ahead.
        #expect(schedule.airedThrough(EpisodeCoord(season: 2, episode: 6)) == EpisodeCoord(season: 2, episode: 6))
        // The release day itself counts, in the viewer's own day.
        let friday = try #require(ContinueWatching.Schedule.of(
            atlas, now: ISO8601DateFormatter().date(from: "2026-11-20T04:00:00Z")!, timeZone: iPadZone
        ))
        #expect(friday.today == "2026-11-20")
        #expect(friday.airedThrough(EpisodeCoord(season: 2, episode: 3)) == EpisodeCoord(season: 2, episode: 4))
        let thursday = try #require(ContinueWatching.Schedule.of(
            atlas, now: ISO8601DateFormatter().date(from: "2026-11-20T02:00:00Z")!, timeZone: iPadZone
        ))
        #expect(thursday.airedThrough(EpisodeCoord(season: 2, episode: 3)) == EpisodeCoord(season: 2, episode: 3))
    }

    @Test("a released episode TMDB has not caught up with is listed, counted and continued to")
    func releasedEpisodeIsAiredInTheStore() async throws {
        let model = try await caughtUpToE3()
        #expect(await model.selections(for: series).map(\.coord).last == EpisodeCoord(season: 2, episode: 3))
        #expect(await model.continueWatching(library: []).isEmpty, "TMDB alone says nothing is left to watch")

        #expect(await model.noteAiring([TMDBID(series.id.rawValue): atlas], now: now, timeZone: iPadZone))

        #expect(await model.selections(for: series).map(\.coord).last == EpisodeCoord(season: 2, episode: 4))
        let state = try #require(await model.seriesState(for: series))
        #expect(state.totalCount == 14 && state.watchedCount == 13)
        #expect(state.nextUp == EpisodeCoord(season: 2, episode: 4))
        #expect(await model.nextAiredEpisode(after: EpisodeCoord(season: 2, episode: 3), for: series)
            == EpisodeCoord(season: 2, episode: 4))
        let entry = try #require(await model.continueWatching(library: []).first)
        #expect(entry.target.episode == EpisodeCoord(season: 2, episode: 4))
        #expect(entry.target.kind == .next && entry.upcoming == nil)
    }

    @Test("a title page's own airing answer reaches the store without a new-episode pass, and leaves others alone")
    func singleSeriesNote() async throws {
        let model = try await caughtUpToE3()
        let other = MediaIdentifier(1_393, .tv)
        let otherAiring = SeriesAiring(
            status: .running, service: nil, next: nil,
            previous: .init(season: 1, episode: 2, date: TMDBDate.parse("2026-11-18")!)
        )
        #expect(await model.noteAiring([TMDBID(other.id.rawValue): otherAiring], now: now, timeZone: iPadZone))
        let otherRevision = await model.collectionRevision(for: other)

        #expect(await model.noteAiring(atlas, for: TMDBID(series.id.rawValue), now: now, timeZone: iPadZone))
        #expect(await model.selections(for: series).map(\.coord).last == EpisodeCoord(season: 2, episode: 4))
        #expect(await model.continueWatching(library: []).first?.target.episode
            == EpisodeCoord(season: 2, episode: 4))
        #expect(await model.collectionRevision(for: other) == otherRevision, "another series' schedule stands")
        #expect(!(await model.noteAiring(atlas, for: TMDBID(series.id.rawValue), now: now, timeZone: iPadZone)),
                "the same answer again is no change")

        let authority = EpisodeAiringCommitAuthority()
        let retired = authority.capture()
        authority.invalidate()
        let later = ISO8601DateFormatter().date(from: "2026-11-28T12:00:00Z")!
        #expect(!(await model.noteAiring(atlas, for: TMDBID(series.id.rawValue), now: later, authority: retired)))
    }

    @Test("marking the season watched covers the episode out by its date")
    func markSeasonCoversReleasedEpisode() async throws {
        let model = try await caughtUpToE3()
        #expect(await model.noteAiring(atlas, for: TMDBID(series.id.rawValue), now: now, timeZone: iPadZone))
        #expect(try await model.markSeasonWatched(detail(), season: 2))
        let watched = await model.selections(for: series).filter(\.isWatched).map(\.coord)
        #expect(watched.contains(EpisodeCoord(season: 2, episode: 4)))
        #expect(!watched.contains(EpisodeCoord(season: 2, episode: 5)))
    }

    /// S1 and S2E1–E3 watched, with TMDB's layout and last aired as it stood.
    private func caughtUpToE3() async throws -> EpisodeLibraryModel {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "aired-through")
        try await model.note(detail())
        let media = item()
        var at = ISO8601DateFormatter().date(from: "2026-11-01T20:00:00Z")!
        for (season, episodes) in [(1, 1...10), (2, 1...3)] {
            for episode in episodes {
                at = at.addingTimeInterval(3600)
                #expect(try await model.record(series: media, season: season, episode: episode, progress: 1, at: at))
            }
        }
        return model
    }

    private func item() -> MediaItem {
        MediaItem(identifier: series, title: "Dexter: Resurrection", overview: "", posterPath: nil,
                  backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    private func detail() -> MediaDetail {
        MediaDetail(
            identifier: series, title: "Dexter: Resurrection", overview: "", tagline: nil, posterPath: nil,
            backdropPath: nil, voteAverage: 0, releaseDate: nil, genres: [], runtime: 55,
            status: "Returning Series", homepage: nil,
            seasons: [
                Season(id: TMDBID(0), seasonNumber: 0, name: "Specials", overview: "", posterPath: nil,
                       episodeCount: 3, airDate: nil),
                Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "", posterPath: nil,
                       episodeCount: 10, airDate: nil),
                Season(id: TMDBID(2), seasonNumber: 2, name: "Season 2", overview: "", posterPath: nil,
                       episodeCount: 10, airDate: nil),
            ],
            originalLanguage: "en", lastEpisodeToAir: EpisodeCoord(season: 2, episode: 3)
        )
    }
}
