@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@Suite("Series and season mark cascade")
struct CascadeParityTests {
    private let id = MediaIdentifier(1_393, .tv)
    private let device = "0000000000000001"

    /// tvOS writes `setEpisodes(cascadeCoords)`, iPhone/iPad `markSeriesWatched` / `markSeasonWatched`: one set of
    /// aired regular episodes decides both, so the same action on the same series leaves the same rows.
    @Test("series and season marks write the same rows through either app's path")
    func cascadeParity() async throws {
        let stamp = Date(timeIntervalSince1970: 300)
        let twoSeasons = twoSeasonDetail()
        for season in [nil, 1, 2] as [Int?] {
            let phone = try EpisodeLibraryModel(path: ":memory:", deviceID: device, now: { stamp })
            let tv = try EpisodeLibraryModel(path: ":memory:", deviceID: device, now: { stamp })
            if let season {
                _ = try await phone.markSeasonWatched(twoSeasons, season: season)
            } else {
                _ = try await phone.markSeriesWatched(twoSeasons)
            }
            let coords = await tv.cascadeCoords(twoSeasons, season: season)
            _ = try await tv.setEpisodes(id, coords: coords, watched: true, display: twoSeasons.asItem)

            let phoneRows = await phone.selections(for: id).filter { $0.progress > 0 }.map { "\($0.coord)" }
            let tvRows = await tv.selections(for: id).filter { $0.progress > 0 }.map { "\($0.coord)" }
            #expect(phoneRows == tvRows, "season \(String(describing: season))")
            #expect(!coords.isEmpty)
            #expect(coords.allSatisfy { $0.season > 0 && (season == nil || $0.season == season) },
                    "Specials are never part of a cascade")
            #expect(!coords.contains(EpisodeCoord(season: 2, episode: 3)), "an unaired episode is not marked")
        }
    }

    /// Specials, season 1 fully aired, season 2 aired through episode 2 of 3.
    private func twoSeasonDetail() -> MediaDetail {
        MediaDetail(identifier: id, title: "The Office", overview: "A workplace comedy.", tagline: nil,
                    posterPath: "/office.jpg", backdropPath: "/office-wide.jpg", voteAverage: 8.6,
                    releaseDate: Date(timeIntervalSince1970: 1_104_537_600), genres: [], runtime: 24,
                    status: "Returning Series", homepage: nil,
                    seasons: [Season(id: TMDBID(10), seasonNumber: 0, name: "Specials", overview: "",
                                     posterPath: nil, episodeCount: 2, airDate: nil),
                              Season(id: TMDBID(11), seasonNumber: 1, name: "Season 1", overview: "",
                                     posterPath: nil, episodeCount: 3, airDate: nil),
                              Season(id: TMDBID(12), seasonNumber: 2, name: "Season 2", overview: "",
                                     posterPath: nil, episodeCount: 3, airDate: nil)],
                    originalLanguage: "en", lastEpisodeToAir: EpisodeCoord(season: 2, episode: 2))
    }
}
