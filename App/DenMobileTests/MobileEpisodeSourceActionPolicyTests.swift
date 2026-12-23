@testable import Den
import DenKit
import Foundation
import Testing

@Suite("Mobile episode source action policy")
struct MobileEpisodeSourceActionPolicyTests {
    private let now = ISO8601DateFormatter().date(from: "2026-10-30T10:00:00Z")!
    private let timeZone = TimeZone(identifier: "Europe/Helsinki")!

    @Test("far-future play, Sources and Play on TV callbacks do no work")
    func futureEpisodeBlocksEveryCallback() {
        let coord = EpisodeCoord(season: 1, episode: 2)
        let episodes = [episode(coord, airDate: "2026-11-07")]
        var requests: [String] = []

        #expect(MobileEpisodeSourceActionPolicy.blockedCoordinates(
            in: episodes, now: now, timeZone: timeZone
        ) == Set([coord]), "the row can omit every source-producing affordance")
        for action in ["play", "sources", "remote", "recheck", "download"] {
            #expect(!MobileEpisodeSourceActionPolicy.perform(
                coord, in: episodes,
                now: now, timeZone: timeZone,
                whileCurrent: { true },
                action: { requests.append(action) }
            ))
        }
        #expect(requests.isEmpty, "no resolver or remote-play boundary is reached")
    }

    @Test("an aired episode still works without rebuilding the screen, but a retired presentation does not")
    func airedEpisodeAndRetiredPresentation() {
        let coord = EpisodeCoord(season: 1, episode: 1)
        let episodes = [episode(coord, airDate: "2026-10-29")]
        var requests = 0

        #expect(MobileEpisodeSourceActionPolicy.perform(
            coord, in: episodes, now: now, timeZone: timeZone,
            whileCurrent: { true }, action: { requests += 1 }
        ))
        #expect(!MobileEpisodeSourceActionPolicy.perform(
            coord, in: episodes, now: now, timeZone: timeZone,
            whileCurrent: { false }, action: { requests += 1 }
        ))
        #expect(requests == 1)
    }

    @Test("near and unknown episodes retain the existing early-release recovery")
    func nearAndUnknownEpisodesResolve() {
        let near = EpisodeCoord(season: 1, episode: 1)
        let unknown = EpisodeCoord(season: 1, episode: 3)
        let episodes = [episode(near, airDate: "2026-11-06")]

        #expect(MobileEpisodeSourceActionPolicy.allows(near, in: episodes, now: now, timeZone: timeZone))
        #expect(MobileEpisodeSourceActionPolicy.allows(unknown, in: episodes, now: now, timeZone: timeZone))
    }

    private func episode(_ coord: EpisodeCoord, airDate: String) -> Episode {
        Episode(
            id: TMDBID(coord.episode), episodeNumber: coord.episode, seasonNumber: coord.season,
            name: "Episode \(coord.episode)", overview: "", stillPath: nil,
            airDate: TMDBDate.parse(airDate), runtime: 45, voteAverage: 0
        )
    }
}
