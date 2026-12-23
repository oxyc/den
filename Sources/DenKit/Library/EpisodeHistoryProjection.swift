import Foundation

/// The canonical watched-history tally for a series.
///
/// Continue Watching and series completion intentionally treat Specials as extras. History captions must use
/// the same coordinate set: otherwise a Special can produce "11 of 10 episodes seen", or a stale cached shape
/// can claim an exact, already-watched episode does not exist. In the latter case the watched count remains
/// useful, but the total is withheld until metadata catches up.
public struct EpisodeHistoryTally: Equatable, Sendable {
    public let watchedEpisodes: Int
    public let totalEpisodes: Int?
    public let latestEpisode: EpisodeCoord?

    public init(watchedEpisodes: Int, totalEpisodes: Int?, latestEpisode: EpisodeCoord?) {
        self.watchedEpisodes = watchedEpisodes
        self.totalEpisodes = totalEpisodes
        self.latestEpisode = latestEpisode
    }
}

public enum EpisodeHistoryProjection {
    public static func tally(
        watched coordinates: some Sequence<EpisodeCoord>,
        seasons: [Season]?,
        lastAired: EpisodeCoord?
    ) -> EpisodeHistoryTally {
        let watched = Set(coordinates.filter { $0.season > 0 })
        let latest = watched.max(by: coordinateOrder)
        guard let seasons, !seasons.isEmpty else {
            return EpisodeHistoryTally(
                watchedEpisodes: watched.count, totalEpisodes: nil, latestEpisode: latest
            )
        }
        let aired = Set(SeriesProgress.airedEpisodes(seasons: seasons, lastAired: lastAired))
        let trustworthyTotal = !aired.isEmpty && watched.isSubset(of: aired) ? aired.count : nil
        return EpisodeHistoryTally(
            watchedEpisodes: watched.count, totalEpisodes: trustworthyTotal, latestEpisode: latest
        )
    }

    private static func coordinateOrder(_ lhs: EpisodeCoord, _ rhs: EpisodeCoord) -> Bool {
        lhs.season != rhs.season ? lhs.season < rhs.season : lhs.episode < rhs.episode
    }
}
