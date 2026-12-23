import DenKit
import DenLibraryClient
import Foundation

/// Shared Apple collection adapters. The ordering, title/episode de-duplication, and summaries themselves remain
/// in `EpisodeLibraryCollections` and `WatchedIndex`; this extension only projects tvOS's persisted episode
/// cache into their input.
extension EpisodeProgressStore {
    func historyEntries(library records: [LibraryRecord]) -> [EpisodeHistoryEntry] {
        // A series' display falls back to one of its marks; indexed once rather than searched per series.
        var markBySeries: [MediaIdentifier: Mark] = [:]
        for mark in marks.values {
            guard let type = MediaType(rawValue: mark.type) else { continue }
            let id = MediaIdentifier(mark.id, type)
            if markBySeries[id] == nil { markBySeries[id] = mark }
        }
        let titleRecords = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return EpisodeHistoryBuilder.entries(
            seen: seenEpisodes(),
            library: records,
            display: { id in
                Self.display(for: id, mark: markBySeries[id], shape: self.shapes[self.titleKey(id)])
                    ?? titleRecords[id]?.displayItem
            },
            layout: { id in self.shapes[self.titleKey(id)].map { ($0.seasons, $0.lastAired) } }
        )
    }

    /// Every episode this store counts as seen, in one pass over each of its two sources: a watched flag (no time),
    /// and a finished wire row written after its series was last reset. Every mark is one of those rows.
    private func seenEpisodes() -> [SeenEpisode] {
        var seen: [SeenEpisode] = []
        for key in watchedKeys {
            guard let series = Self.episodeSeriesID(key), let coord = Self.coordinate(key) else { continue }
            seen.append(SeenEpisode(series: series, coord: coord, at: nil))
        }
        let unwatched = unwatched
        seen += canonicalEpisodes.compactMap {
            Self.seen(canonical: $0.value, unwatchedAt: EpisodeMirror.unwatchedAt($0.key, in: unwatched))
        }
        return seen
    }

    /// A canonical row counts as seen when finished after its series was last reset (`unwatchedAt`). A row with no
    /// time of its own is a watched flag, counted as one.
    nonisolated static func seen(canonical row: EpisodeRow, unwatchedAt: Date?) -> SeenEpisode? {
        guard row.progress.value >= LibraryRecord.watchedThreshold, row.progress.at.t > 0,
              row.progress.at.t > TitleRow.milliseconds(unwatchedAt ?? .distantPast) else { return nil }
        return SeenEpisode(series: MediaIdentifier(row.title.id, row.title.type),
                           coord: EpisodeCoord(season: row.season, episode: row.episode),
                           at: TitleRow.date(row.progress.at.t))
    }

    /// The series of an episode key ("tv:<id>:<season>:<episode>"), or of a series key ("tv:<id>").
    nonisolated static func episodeSeriesID(_ key: String) -> MediaIdentifier? {
        let parts = key.split(separator: ":")
        guard parts.count == 4 || parts.count == 2, let type = MediaType(rawValue: String(parts[0])),
              let id = Int(parts[1]) else {
            return nil
        }
        return MediaIdentifier(id, type)
    }

    nonisolated static func coordinate(_ key: String) -> EpisodeCoord? {
        let parts = key.split(separator: ":")
        guard parts.count == 4, let season = Int(parts[2]), let episode = Int(parts[3]) else { return nil }
        return EpisodeCoord(season: season, episode: episode)
    }
}
