import DenKit
import DenLibraryClient
import Foundation

/// The episode store tvOS kept before it adopted the shared one (`EpisodeLibraryModel`), read once and moved over.
///
/// It lived in an `episode_marks` table beside the new store's — one row per resume mark, `canonical:` wire rows,
/// `tracker-event:` journal entries and `state:` collections — and, on a store older than that table or one that
/// could not open it, in UserDefaults blobs. Every episode becomes the row this TV already sent the record log for it
/// (`state(_:)`, the old bridge's rule), merged with its wire row and its journal entry; resets and dismissals become
/// title extras; names, stills, chosen releases and pack choices move to the shared display and the local memory.
/// The old rows and blobs are removed only once the import has committed, and the import merges, so an interrupted
/// move simply runs again on the next open.
enum EpisodeLegacyStore {
    static let tableName = "episode_marks"
    private static let defaultsKeys = (
        marks: "den.episodeProgress.v3", watched: "den.episodeWatched.v1", shapes: "den.seriesShape.v1",
        dismissed: "den.continueDismissed.v1", unwatched: "den.episodeUnwatched.v1",
        affinities: "den.seriesSourceAffinity.v1", journal: "den.episodeTrackerJournal",
        canonical: "den.episodeCanonical", unprojected: "den.episodeUnprojected.v1"
    )

    /// Everything the old store held, as read.
    struct Contents {
        var marks: [String: EpisodeProgressStore.Mark] = [:]
        var watched: Set<String> = []
        var shapes: [String: EpisodeProgressStore.SeriesShape] = [:]
        var dismissed: [String: Date] = [:]
        var unwatched: [String: Date] = [:]
        var affinities: [String: EpisodeProgressStore.SourceAffinity] = [:]
        var journal: [TrackerEvent] = []
        var canonical: [String: EpisodeRow] = [:]
        var isEmpty: Bool {
            marks.isEmpty && watched.isEmpty && shapes.isEmpty && dismissed.isEmpty && unwatched.isEmpty
                && affinities.isEmpty && journal.isEmpty && canonical.isEmpty
        }
    }

    /// Move the old store at `path` (and in `defaults`) into the shared store's table and the local memory there.
    static func migrate(path: String, defaults: UserDefaults, deviceID: String) throws {
        let old = try KeyValueTable(path: path, table: tableName)
        let rows = try old.readAll()
        let contents = read(rows: rows, defaults: defaults)
        guard !contents.isEmpty else { return }
        let started = ContinuousClock.now
        try EpisodeLibraryModel.importLegacy(converted(contents, deviceID: deviceID), path: path)
        var local = EpisodeLocalMemory(table: try KeyValueTable(path: path, table: EpisodeLocalMemory.tableName))
        for (name, mark) in contents.marks {
            local.remember(still: mark.stillPath, stream: mark.chosenStreamID, for: name)
        }
        for (series, affinity) in contents.affinities { local.remember(affinity, for: series) }
        for (series, shape) in contents.shapes where shape.notedAt != nil || shape.nextAirDate != nil {
            local.remember(EpisodeLocalMemory.Asked(notedAt: shape.notedAt, nextAirDate: shape.nextAirDate), for: series)
        }
        try old.apply(put: [], delete: Array(rows.keys))
        for key in [defaultsKeys.marks, defaultsKeys.watched, defaultsKeys.shapes, defaultsKeys.dismissed,
                    defaultsKeys.unwatched, defaultsKeys.affinities, defaultsKeys.journal, defaultsKeys.canonical,
                    defaultsKeys.unprojected] {
            defaults.removeObject(forKey: key)
        }
        DenLog.shared.notice(.library, "episode store moved to the shared store in \(Perf.since(started))ms: "
                             + "\(contents.canonical.count) rows, \(contents.marks.count) marks, "
                             + "\(contents.watched.count) flags, \(contents.journal.count) journal")
    }

    /// The old table's rows, then any UserDefaults blob for a collection the table had no entry of.
    static func read(rows: [String: Data], defaults: UserDefaults) -> Contents { // swiftlint:disable:this cyclomatic_complexity
        let decoder = JSONDecoder()
        var contents = Contents()
        for (key, data) in rows {
            if key.hasPrefix("tracker-event:") {
                if let event = try? decoder.decode(TrackerEvent.self, from: data) { contents.journal.append(event) }
            } else if key.hasPrefix("canonical:") {
                contents.canonical[String(key.dropFirst("canonical:".count))] = try? decoder.decode(EpisodeRow.self, from: data)
            } else if key.hasPrefix("unprojected") {
                continue
            } else if key.hasPrefix("state:watched:") {
                contents.watched.insert(String(key.dropFirst("state:watched:".count)))
            } else if key.hasPrefix("state:shape:") {
                contents.shapes[String(key.dropFirst("state:shape:".count))] =
                    try? decoder.decode(EpisodeProgressStore.SeriesShape.self, from: data)
            } else if key.hasPrefix("state:dismissed:") {
                contents.dismissed[String(key.dropFirst("state:dismissed:".count))] = try? decoder.decode(Date.self, from: data)
            } else if key.hasPrefix("state:unwatched:") {
                contents.unwatched[String(key.dropFirst("state:unwatched:".count))] = try? decoder.decode(Date.self, from: data)
            } else if key.hasPrefix("state:affinity:") {
                contents.affinities[String(key.dropFirst("state:affinity:".count))] =
                    try? decoder.decode(EpisodeProgressStore.SourceAffinity.self, from: data)
            } else if !key.hasPrefix("state:") {
                contents.marks[key] = try? decoder.decode(EpisodeProgressStore.Mark.self, from: data)
            }
        }
        func blob<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
            defaults.data(forKey: key).flatMap { try? decoder.decode(type, from: $0) }
        }
        // The table's entry wins where both hold one: it is the later of the two stores.
        contents.marks.merge(blob([String: EpisodeProgressStore.Mark].self, defaultsKeys.marks) ?? [:]) { table, _ in table }
        contents.watched.formUnion(blob(Set<String>.self, defaultsKeys.watched) ?? [])
        contents.shapes.merge(blob([String: EpisodeProgressStore.SeriesShape].self, defaultsKeys.shapes) ?? [:]) { table, _ in table }
        contents.dismissed.merge(blob([String: Date].self, defaultsKeys.dismissed) ?? [:]) { table, _ in table }
        contents.unwatched.merge(blob([String: Date].self, defaultsKeys.unwatched) ?? [:]) { table, _ in table }
        contents.affinities.merge(blob([String: EpisodeProgressStore.SourceAffinity].self,
                                       defaultsKeys.affinities) ?? [:]) { table, _ in table }
        let journalIDs = Set(contents.journal.map(\.id))
        contents.journal += (blob([String: TrackerEvent].self, defaultsKeys.journal) ?? [:]).values
            .filter { !journalIDs.contains($0.id) }
        contents.canonical.merge(blob([String: EpisodeRow].self, defaultsKeys.canonical) ?? [:]) { table, _ in table }
        return contents
    }

    /// The old store as the shared store's input.
    static func converted(_ contents: Contents, deviceID: String) -> EpisodeLibraryModel.LegacyImport { // swiftlint:disable:this cyclomatic_complexity
        var legacy = EpisodeLibraryModel.LegacyImport()
        var names = Set(contents.marks.keys).union(contents.watched).union(contents.canonical.keys)
        names.formUnion(contents.unwatched.keys.filter { $0.split(separator: ":").count == 4 })
        for name in names {
            guard let state = state(name, contents),
                  let row = try? EpisodeRow(state: state, device: deviceID, known: contents.canonical[name]) else {
                if let row = contents.canonical[name] { legacy.rows.append(row) }
                continue
            }
            legacy.rows.append(row)
        }
        legacy.rows += contents.journal.compactMap { $0.after.episode }
        legacy.events = contents.journal
        for (key, at) in contents.dismissed {
            guard let id = EpisodeProgressStore.episodeSeriesID(key) else { continue }
            legacy.extras[id, default: TitleExtras()].dismissedAt = at
        }
        for (key, at) in contents.unwatched where key.split(separator: ":").count == 2 {
            guard let id = EpisodeProgressStore.episodeSeriesID(key) else { continue }
            legacy.extras[id, default: TitleExtras()].episodesResetAt = at
        }
        var named: [MediaIdentifier: MediaItem] = [:]
        for (key, shape) in contents.shapes {
            guard let id = EpisodeProgressStore.episodeSeriesID(key) else { continue }
            if !shape.episodeCounts.isEmpty {
                legacy.shapes[id] = EpisodeLibraryModel.SeriesShape(episodeCounts: shape.episodeCounts,
                                                                    lastAired: shape.lastAired)
            }
            if let title = shape.title, !title.isEmpty {
                named[id] = MediaItem(identifier: id, title: title, overview: "", posterPath: shape.posterPath,
                                      backdropPath: shape.backdropPath, voteAverage: shape.voteAverage ?? 0,
                                      releaseDate: nil, originalLanguage: shape.originalLanguage)
            }
        }
        for mark in contents.marks.values.sorted(by: { $0.updatedAt > $1.updatedAt }) where !mark.title.isEmpty {
            guard let type = MediaType(rawValue: mark.type) else { continue }
            let id = MediaIdentifier(mark.id, type)
            guard named[id] == nil else { continue }
            named[id] = MediaItem(identifier: id, title: mark.title, overview: "", posterPath: mark.posterPath,
                                  backdropPath: contents.shapes[EpisodeMirror.titleKey(id)]?.backdropPath,
                                  voteAverage: mark.voteAverage, releaseDate: nil,
                                  originalLanguage: mark.originalLanguage)
        }
        legacy.displays = Array(named.values)
        return legacy
    }

    /// One episode's state as the old store sent it to the record log: its mark, else its watched bit (at the
    /// epoch), its own un-watch, and its wire row.
    static func state(_ name: String, _ contents: Contents) -> EpisodeState? {
        let parts = name.split(separator: ":").map(String.init)
        guard parts.count == 4, let type = MediaType(rawValue: parts[0]), let id = Int(parts[1]),
              let season = Int(parts[2]), let episode = Int(parts[3]) else { return nil }
        var state = EpisodeState(series: MediaIdentifier(id, type), season: season, episode: episode)
        var said = false
        if let mark = contents.marks[name] {
            state.progress = mark.fraction
            state.progressAt = mark.updatedAt
            state.seconds = mark.timeSeconds > 0 ? mark.timeSeconds : nil
            state.playing = mark.playing
            said = true
        } else if contents.watched.contains(name) {
            state.progress = 1
            state.progressAt = Date(timeIntervalSince1970: 0)
            said = true
        }
        if let at = contents.unwatched[name] {
            state.unwatchedAt = at
            said = true
        }
        if let row = contents.canonical[name] {
            state.wireRow = row
            said = true
        }
        return said ? state : nil
    }
}
