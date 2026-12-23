import DenKit
import Foundation

/// The deterministic state the UI tests launch into. Split out of `AppModel.swift` to keep that file
/// within its length limit; behavior is unchanged, and this half only ever runs under `--uitesting`.
extension AppModel {
#if DEBUG
    /// A canonical directory for UI tests that need the same persistent-household authority as production.
    /// The debug-only local preview Kid deliberately does not satisfy this contract.
    static func uiTestingProfileDirectory() throws -> ProfileDirectory {
        let owner = "00112233445566778899aabbccddeeff"
        let kid = "11112222333344445555666677778888"
        let json = """
        {"format":4,"kind":"profiles","schema":1,"owner":"\(owner)",
         "migration":{"version":1,"attempt":"0123456789abcdef0123456789abcdef",
          "source":{"generation":7,"head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          "backup":{"id":"backup-7","digest":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
          "ownerProfile":"\(owner)",
          "ownerHead":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},
         "profiles":{
          "\(owner)":{"id":"\(owner)","role":"owner",
           "display":{"value":{"name":"Owner"},"at":[1,0,"a1b2c3d4e5f60718"]},
           "library":{"value":{"keyVersion":1,"key":"ERERERERERERERERERERERERERERERERERERERERERE="},
                      "at":[1,1,"a1b2c3d4e5f60718"]},
           "policy":{"value":{"maximumAge":null,"unknownRatings":"allow"},
                     "at":[1,2,"a1b2c3d4e5f60718"]},
           "deleted":{"value":false,"at":[1,3,"a1b2c3d4e5f60718"]}},
          "\(kid)":{"id":"\(kid)","role":"kid",
           "display":{"value":{"name":"Kid"},"at":[10,0,"a1b2c3d4e5f60718"]},
           "library":{"value":{"keyVersion":1,"key":"IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI="},
                      "at":[10,1,"a1b2c3d4e5f60718"]},
           "policy":{"value":{"maximumAge":12,"unknownRatings":"block"},
                     "at":[10,2,"a1b2c3d4e5f60718"]},
           "deleted":{"value":false,"at":[10,3,"a1b2c3d4e5f60718"]}}}}
        """
        return try ProfileDirectory.read(JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))
    }
#endif

    /// A started series (tv/101 S1E1, mid-episode) so Continue Watching + the detail hero have something to
    /// show — only in the normal mock mode (the empty-state tests expect a truly empty Home).
    static func seedUITestingEpisodeProgress(_ episodeProgress: EpisodeProgressStore,
                                             mode: AppEnvironment.MockMode) {
        guard mode == .normal else { return }
        let mockShow = MediaItem(identifier: MediaIdentifier(101, .tv), title: "Mock Show", overview: "",
                                 posterPath: "/mock.jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil)
        // S1E2 watched (for the per-episode indicator) recorded first, so S1E1's in-progress mark stays the
        // most-recent one Continue Watching / the detail hero resume from.
        episodeProgress.markEpisode(series: MediaIdentifier(101, .tv), season: 1, episode: 2,
                                    watched: true, seriesItem: mockShow)
        episodeProgress.record(series: MediaIdentifier(101, .tv), season: 1, episode: 1, fraction: 0.45,
                               seriesItem: mockShow, episodeStillPath: "/still.jpg", timeSeconds: 600)
    }
}
