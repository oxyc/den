import DenKit
import Foundation

@MainActor
struct PairedPlaybackReceiptEffects: PlaybackReceiptEffects {
    let library: LibraryModel
    let episodes: EpisodeLibraryModel

    func apply(_ receipt: PlaybackReceiptEffect) async -> Bool {
        if let season = receipt.season, let episode = receipt.episode {
            let item: MediaItem
            if let recorded = library.record(receipt.title)?.displayItem {
                item = recorded
            } else if let resolved = await library.resolveDisplay?(receipt.title) {
                item = resolved
            } else {
                item = MediaItem(identifier: receipt.title, title: "", overview: "", posterPath: nil,
                                 backdropPath: nil, voteAverage: 0, releaseDate: nil, genreIDs: [])
            }
            do {
                return try await episodes.record(series: item, season: season, episode: episode,
                                                  progress: receipt.progress, seconds: receipt.seconds,
                                                  playing: false, at: receipt.endedAt)
            } catch { return false }
        }
        return await library.updateProgress(receipt.title, to: receipt.progress,
                                            timeSeconds: receipt.seconds, playing: false, at: receipt.endedAt,
                                            preservingNewer: true)
    }
}
