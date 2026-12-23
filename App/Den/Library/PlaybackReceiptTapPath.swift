import DenKit
import DenLibraryClient
import Foundation

/// Managed playback completion follows the same local progress entry points as the native player. Those paths
/// retain display metadata, produce the normal v4 rows and schedule the same tracker delivery.
@MainActor
struct PlaybackReceiptTapPath: PlaybackReceiptEffects {
    let library: LibraryModel
    let episodes: EpisodeProgressStore

    func apply(_ receipt: PlaybackReceiptEffect) async -> Bool {
        if let season = receipt.season, let episode = receipt.episode {
            return episodes.record(series: receipt.title, season: season, episode: episode,
                                   fraction: receipt.progress, timeSeconds: receipt.seconds,
                                   at: receipt.endedAt, syncsSoon: true)
        } else {
            return await library.updateProgress(receipt.title, to: receipt.progress,
                                                timeSeconds: receipt.seconds, at: receipt.endedAt,
                                                preservingNewer: true)
        }
    }
}
