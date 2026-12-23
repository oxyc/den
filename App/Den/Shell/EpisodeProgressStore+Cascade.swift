import DenKit
import DenLibraryClient
import Foundation

/// The series and season Seen/Unseen cascade's reads and writes, each the shared store's own rule (the iPhone's too).
extension EpisodeProgressStore {
    /// The episodes a whole-series or season Seen/Unseen touches: the shared store's rule, the iPhone's own.
    func cascadeCoords(_ detail: MediaDetail, season: Int? = nil) -> [(season: Int, episode: Int)] {
        model.assumeIsolated { $0.cascadeCoords(detail, season: season) }.map { (season: $0.season, episode: $0.episode) }
    }

    /// The series' watched flag a cascade leaves: the shared store's rule, the iPhone's own.
    func cascadeTitleWatched(_ detail: MediaDetail, watched: Bool) -> Bool {
        model.assumeIsolated { $0.cascadeTitleWatched(detail, watched: watched) }
    }

    /// Clear one season through the shared store, with no reset of the whole series. Delivery is the caller's.
    func unwatchSeason(series: MediaIdentifier, season: Int, asOf: Date? = nil) -> Bool {
        unwatchSeasonWithheld(series: series, season: season, asOf: asOf) != nil
    }

    /// Durable half of `unwatchSeason`, returning captured unwatch events for delivery after the paired title write.
    func unwatchSeasonWithheld(series: MediaIdentifier, season: Int, asOf: Date? = nil) -> [TrackerEvent]? {
        let events: [TrackerEvent]
        do {
            events = try model.assumeIsolated { try $0.unwatchSeasonWithheld(series, season: season, at: asOf) ?? [] }
        } catch {
            DenLog.shared.error(.library, "season unwatch refused: \(error)")
            return nil
        }
        refresh(series)
        return events
    }

    /// Durable half of `clear`: resets the series' episode rows and returns the captured unwatch events for the
    /// caller to publish after any paired title-store write succeeds. Nil when the episode store refused.
    func clearWithheld(series: MediaIdentifier, asOf: Date? = nil) -> [TrackerEvent]? {
        let events: [TrackerEvent]
        do {
            events = try model.assumeIsolated { try $0.unwatchAllWithheld(series, at: asOf) ?? [] }
        } catch {
            DenLog.shared.error(.library, "episode reset refused: \(error)")
            return nil
        }
        refresh(series)
        return events
    }
}
