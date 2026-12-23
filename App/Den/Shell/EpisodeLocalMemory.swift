import DenKit
import Foundation

/// What this Apple TV remembers about episodes for itself alone, beside the shared episode store
/// (`EpisodeLibraryModel`), which holds the progress: the still a Continue Watching card shows, the release last
/// played per episode and the pack last chosen per series (so a resume and the next episode start on the same
/// source), and when each series' season layout was last asked of TMDB (`EpisodeProgressStore.needsLayout`).
/// None of it is synced or read by another device. One row per entry, so a write touches only what changed.
struct EpisodeLocalMemory {
    struct Asked: Codable, Equatable {
        var notedAt: Date?
        var nextAirDate: Date?
    }

    private(set) var stills: [String: String] = [:]
    private(set) var streams: [String: String] = [:]
    private(set) var affinities: [String: EpisodeProgressStore.SourceAffinity] = [:]
    private(set) var asked: [String: Asked] = [:]
    private let table: KeyValueTable?

    static let tableName = "episode_local"
    private static let still = "still:", stream = "stream:", affinity = "affinity:", layout = "asked:"

    init(table: KeyValueTable?) {
        self.table = table
        let decoder = JSONDecoder()
        for (key, data) in table?.all() ?? [:] {
            if key.hasPrefix(Self.still), let value = String(data: data, encoding: .utf8) {
                stills[String(key.dropFirst(Self.still.count))] = value
            } else if key.hasPrefix(Self.stream), let value = String(data: data, encoding: .utf8) {
                streams[String(key.dropFirst(Self.stream.count))] = value
            } else if key.hasPrefix(Self.affinity),
                      let value = try? decoder.decode(EpisodeProgressStore.SourceAffinity.self, from: data) {
                affinities[String(key.dropFirst(Self.affinity.count))] = value
            } else if key.hasPrefix(Self.layout), let value = try? decoder.decode(Asked.self, from: data) {
                asked[String(key.dropFirst(Self.layout.count))] = value
            }
        }
    }

    /// The episode's still and chosen release, where given; nil leaves what is held.
    mutating func remember(still: String?, stream: String?, for episode: String) {
        var put: [(key: String, value: Data)] = []
        if let still, stills[episode] != still {
            stills[episode] = still
            put.append((Self.still + episode, Data(still.utf8)))
        }
        if let stream, streams[episode] != stream {
            streams[episode] = stream
            put.append((Self.stream + episode, Data(stream.utf8)))
        }
        write(put)
    }

    mutating func remember(_ value: EpisodeProgressStore.SourceAffinity, for series: String) {
        guard affinities[series] != value, let data = try? JSONEncoder().encode(value) else { return }
        affinities[series] = value
        write([(Self.affinity + series, data)])
    }

    mutating func remember(_ value: Asked, for series: String) {
        guard asked[series] != value, let data = try? JSONEncoder().encode(value) else { return }
        asked[series] = value
        write([(Self.layout + series, data)])
    }

    /// Decoration: a failed write is logged and the value kept for this session, never a refused episode action.
    private func write(_ put: [(key: String, value: Data)]) {
        guard !put.isEmpty, let table else { return }
        do {
            try table.apply(put: put)
        } catch {
            DenLog.shared.error(.library, "episode release memory not saved: \(error)")
        }
    }
}
