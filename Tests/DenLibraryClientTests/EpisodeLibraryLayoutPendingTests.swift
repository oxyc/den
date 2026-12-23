@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

/// A freshly paired or restored device holds marks before it has fetched any season layout. den-core answers
/// `no_layout` for those, and the iPhone row used to drop every one of them until the layout arrived.
@Suite("Continue Watching while a season layout is pending")
struct EpisodeLibraryLayoutPendingTests {
    private let id = MediaIdentifier(1_393, .tv)
    private let device = "0000000000000001"

    @Test("a finished series stays on the row until its layout loads, then takes its normal place")
    func finishedMarkStaysThenAdvances() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        _ = try await model.record(series: item(), season: 1, episode: 1, progress: 1, seconds: 1_400,
                                   at: Date(timeIntervalSince1970: 100))

        let pending = await model.continueWatching(library: [])
        #expect(pending.count == 1, "no layout is not a finished series")
        #expect(pending.first?.target.episode == EpisodeCoord(season: 1, episode: 1))
        #expect(pending.first?.target.resumeFraction == 0, "a finished mark is not drawn as a full bar")
        #expect(pending.first?.seconds == nil, "and carries no resume position")

        try await model.note(detail())
        let landed = await model.continueWatching(library: [])
        #expect(landed.count == 1)
        #expect(landed.first?.target == ContinueTarget(episode: EpisodeCoord(season: 1, episode: 2),
                                                       resumeFraction: 0, kind: .next))
    }

    @Test("a mid-episode series keeps its resume position while its layout is pending")
    func midEpisodeMarkKeepsItsPosition() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        _ = try await model.record(series: item(), season: 1, episode: 2, progress: 0.4, seconds: 900,
                                   at: Date(timeIntervalSince1970: 100))

        let pending = await model.continueWatching(library: [])
        #expect(pending.first?.target == ContinueTarget(episode: EpisodeCoord(season: 1, episode: 2),
                                                        resumeFraction: 0.4, kind: .resume))
        #expect(pending.first?.seconds == 900)
    }

    @Test("only a pending layout holds a series, so a dismissed one stays off the row")
    func dismissedIsNotHeld() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        _ = try await model.record(series: item(), season: 1, episode: 1, progress: 1, seconds: 1_400,
                                   at: Date(timeIntervalSince1970: 100))
        try await model.dismissFromContinueWatching(id, at: Date(timeIntervalSince1970: 200))
        #expect(await model.continueWatching(library: []).isEmpty)
    }

    private func item() -> MediaItem {
        MediaItem(identifier: id, title: "The Office", overview: "A workplace comedy.",
                  posterPath: "/office.jpg", backdropPath: "/office-wide.jpg", voteAverage: 8.6,
                  releaseDate: Date(timeIntervalSince1970: 1_104_537_600), originalLanguage: "en")
    }

    private func detail() -> MediaDetail {
        MediaDetail(identifier: id, title: "The Office", overview: "A workplace comedy.", tagline: nil,
                    posterPath: "/office.jpg", backdropPath: "/office-wide.jpg", voteAverage: 8.6,
                    releaseDate: Date(timeIntervalSince1970: 1_104_537_600), genres: [], runtime: 24,
                    status: "Ended", homepage: nil,
                    seasons: [Season(id: TMDBID(11), seasonNumber: 1, name: "Season 1", overview: "",
                                     posterPath: nil, episodeCount: 3, airDate: nil)],
                    originalLanguage: "en", lastEpisodeToAir: EpisodeCoord(season: 1, episode: 3))
    }
}
