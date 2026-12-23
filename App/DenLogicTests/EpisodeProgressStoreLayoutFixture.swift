import DenKit
import Foundation
@testable import Den

extension EpisodeProgressStore {
    /// The episode states this store hands the record log: one per wire row it holds.
    func logStates() -> [EpisodeState] {
        canonicalEpisodes.values.compactMap(EpisodeState.init(row:))
    }

    /// Continue Watching dismissals and whole-series resets, per title, as the record log carries them.
    func logExtras() -> [MediaIdentifier: TitleExtras] {
        var extras: [MediaIdentifier: TitleExtras] = [:]
        for (key, at) in dismissed { if let id = Self.episodeSeriesID(key) { extras[id, default: TitleExtras()].dismissedAt = at } }
        for (key, at) in unwatched { if let id = Self.episodeSeriesID(key) { extras[id, default: TitleExtras()].episodesResetAt = at } }
        return extras
    }

    /// A season layout from its parts, as the tests note one: the series' detail with the display the store already
    /// holds for it, so noting a layout never renames a series.
    func noteShape(series: MediaIdentifier, seasons: [Season], lastAired: EpisodeCoord?, backdropPath: String?,
                   nextAirDate: Date? = nil) {
        let shape = shapes[titleKey(series)]
        let mark = marks.values.first { $0.id == series.id.rawValue && $0.type == series.mediaType.rawValue && !$0.title.isEmpty }
        noteShape(MediaDetail(
            identifier: series, title: shape?.title ?? mark?.title ?? "", overview: "", tagline: nil,
            posterPath: shape?.posterPath ?? mark?.posterPath, backdropPath: backdropPath ?? shape?.backdropPath,
            voteAverage: shape?.voteAverage ?? mark?.voteAverage ?? 0, releaseDate: nil, genres: [], runtime: nil,
            status: nil, homepage: nil, seasons: seasons, originalLanguage: shape?.originalLanguage ?? mark?.originalLanguage,
            lastEpisodeToAir: lastAired, nextEpisodeAirDate: nextAirDate))
    }
}
