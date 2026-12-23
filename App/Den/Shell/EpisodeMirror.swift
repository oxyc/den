import DenKit
import DenLibraryClient
import Foundation

/// The tvOS screens' synchronous read view of the shared episode store (`EpisodeLibraryModel`), in the shapes they
/// and the off-main projection (`WatchedProjector`) read: resume marks, bare watched flags, season layouts, title
/// extras and the wire rows. Nothing here is stored or decided — the model holds every row and makes every
/// mutation — so it is rebuilt from the model, one series at a time, after each change it reports.
///
/// Keys: an episode is `tv:<id>:<season>:<episode>`, a series `tv:<id>`.
struct EpisodeMirror {
    typealias Mark = EpisodeProgressStore.Mark
    typealias SeriesShape = EpisodeProgressStore.SeriesShape

    /// Episodes in progress or seen with a time of their own, after any reset of their series.
    private(set) var marks: [String: Mark] = [:]
    /// Episodes seen with no time of their own — a tracker's bit, stamped at the epoch — after any reset.
    private(set) var watchedKeys: Set<String> = []
    /// Season layouts, with the series' display (`display(for:mark:shape:)` names a series from it).
    private(set) var shapes: [String: SeriesShape] = [:] { didSet { shapesRevision &+= 1 } }
    /// Moves on every change to `shapes`, so a reader of them (the assistant's layouts) can tell they may differ.
    private(set) var shapesRevision = 0
    /// When each title was taken off Continue Watching.
    private(set) var dismissed: [String: Date] = [:]
    /// When each series' episodes were reset (Unwatch all): nothing stamped at or before it counts.
    private(set) var unwatched: [String: Date] = [:]
    /// Every wire row, a reset-hidden one included.
    private(set) var canonicalEpisodes: [String: EpisodeRow] = [:]
    /// The model's per-series revision each series was last rebuilt at (`collectionSeriesRevisions`).
    var revisions: [MediaIdentifier: Int] = [:]
    /// Moves each time a series is rebuilt here, local memory included: a series whose count is unchanged has the
    /// same entries above, so a reader (`WatchedProjector`) finds what changed without comparing every row.
    private(set) var rebuilt: [MediaIdentifier: Int] = [:]
    /// The episode keys each series holds above, so a rebuild removes exactly its own.
    private(set) var names: [MediaIdentifier: Set<String>] = [:]

    init() {}

    init(records: [MediaIdentifier: EpisodeLibraryModel.SeriesRecord], local: EpisodeLocalMemory) {
        for (id, record) in records { replace(id, with: record, local: local) }
    }

    static func key(_ series: MediaIdentifier, _ season: Int, _ episode: Int) -> String {
        "\(series.mediaType.rawValue):\(series.id.rawValue):\(season):\(episode)"
    }

    static func titleKey(_ id: MediaIdentifier) -> String { "\(id.mediaType.rawValue):\(id.id.rawValue)" }

    /// One series' marks, through the per-series index rather than a pass over every mark.
    func marks(of series: MediaIdentifier) -> [Mark] {
        (names[series] ?? []).compactMap { marks[$0] }
    }

    /// The latest reset covering an episode key: its series'.
    static func unwatchedAt(_ episodeKey: String, in unwatched: [String: Date]) -> Date? {
        unwatched[episodeKey.split(separator: ":").prefix(2).joined(separator: ":")]
    }

    /// Rebuild one series from its record; nil when the model holds nothing for it any more.
    mutating func replace(_ id: MediaIdentifier, with record: EpisodeLibraryModel.SeriesRecord?,
                          local: EpisodeLocalMemory) {
        rebuilt[id, default: 0] &+= 1
        for name in names.removeValue(forKey: id) ?? [] {
            marks[name] = nil
            watchedKeys.remove(name)
            canonicalEpisodes[name] = nil
        }
        let seriesKey = Self.titleKey(id)
        let shape = record.flatMap { Self.shape($0, asked: local.asked[seriesKey]) }
        if shapes[seriesKey] != shape { shapes[seriesKey] = shape }
        dismissed[seriesKey] = record?.dismissedAt
        unwatched[seriesKey] = record?.episodesResetAt
        guard let record else { return }
        let resetAt = TitleRow.milliseconds(record.episodesResetAt ?? .distantPast)
        var held = Set<String>()
        for row in record.rows {
            let name = Self.key(id, row.season, row.episode)
            held.insert(name)
            canonicalEpisodes[name] = row
            let progress = row.progress
            guard progress.at.t > resetAt, progress.value > 0 else { continue }
            if progress.at.t == 0 {
                if progress.value >= LibraryRecord.watchedThreshold { watchedKeys.insert(name) }
                continue
            }
            let display = record.display
            marks[name] = Mark(
                type: id.mediaType.rawValue, id: id.id.rawValue, season: row.season, episode: row.episode,
                fraction: progress.value, updatedAt: TitleRow.date(progress.at.t), title: display?.title ?? "",
                posterPath: display?.posterPath, voteAverage: display?.voteAverage ?? 0,
                stillPath: local.stills[name], timeSeconds: progress.seconds ?? 0, playing: progress.playing,
                chosenStreamID: local.streams[name], originalLanguage: display?.originalLanguage,
                viewing: progress.viewing)
        }
        if !held.isEmpty { names[id] = held }
    }

    /// The layout and display a series' record carries, with when its layout was last asked; nil with neither.
    private static func shape(_ record: EpisodeLibraryModel.SeriesRecord,
                              asked: EpisodeLocalMemory.Asked?) -> SeriesShape? {
        guard record.shape != nil || record.display != nil else { return nil }
        let display = record.display
        return SeriesShape(
            episodeCounts: record.shape?.episodeCounts ?? [:], lastAiredSeason: record.shape?.lastAired?.season,
            lastAiredEpisode: record.shape?.lastAired?.episode, backdropPath: display?.backdropPath,
            title: display?.title, posterPath: display?.posterPath, voteAverage: display?.voteAverage,
            originalLanguage: display?.originalLanguage, notedAt: asked?.notedAt, nextAirDate: asked?.nextAirDate)
    }
}

extension EpisodeMirror {
    /// A store opened on a worker thread and handed to the main thread exactly once: the shared model, the
    /// device-local memory and the first mirror built from what the model read at open.
    ///
    /// `@unchecked` because the local memory's table is not thread-safe: the worker alone touches it until `run`
    /// stores the result, and whoever `take`s that result alone from then on. The condition orders the two, and
    /// `take` waits on it when asked before the worker is done.
    final class Load: @unchecked Sendable {
        struct Opened {
            let model: EpisodeLibraryModel
            let local: EpisodeLocalMemory
            let mirror: EpisodeMirror
            /// How long the main thread waited for this in `take`; 0 when it was ready first.
            var waitedMs = 0
        }

        private let condition = NSCondition()
        private var open: (() -> Opened)?
        private var opened: Opened?
        private var done = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        /// Starts opening at once, on a GCD worker rather than the Swift concurrency pool: a main-thread read can
        /// block on `take`, and the worker it waits for must not need a pool thread to make progress.
        init(_ open: @escaping () -> Opened) {
            self.open = open
            DispatchQueue.global(qos: .userInitiated).async { self.run() }
        }

        private func run() {
            condition.lock()
            let open = self.open
            self.open = nil
            condition.unlock()
            guard let open else { return }
            let result = open()
            condition.lock()
            opened = result
            done = true
            let resumed = waiters
            waiters = []
            condition.broadcast()
            condition.unlock()
            resumed.forEach { $0.resume() }
        }

        /// Returns once the worker is done, without blocking the caller's thread.
        func finished() async {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                condition.lock()
                if done {
                    condition.unlock()
                    waiter.resume()
                } else {
                    waiters.append(waiter)
                    condition.unlock()
                }
            }
        }

        /// The opened store, waiting for the worker if it isn't done yet. Called once.
        func take() -> Opened {
            condition.lock()
            defer { condition.unlock() }
            let asked = ContinuousClock.now
            var waited = false
            while opened == nil {
                waited = true
                condition.wait()
            }
            var result = opened!
            opened = nil
            if waited { result.waitedMs = max(1, Perf.since(asked)) }
            return result
        }
    }

    /// `open()`, asked again for about a second while SQLite answers busy; nil, with the last error in the log, after.
    private static func retrying<T>(_ open: () throws -> T) -> T? {
        var failure: (any Error)?
        for attempt in 0..<20 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.05) }
            do { return try open() } catch { failure = error }
        }
        DenLog.shared.error(.library, "episode store table FAILED to open: \(failure.map { "\($0)" } ?? "")")
        return nil
    }

    /// Open the store at `path` — the shared model's table, the local memory's beside it, and the one-time import of
    /// the store tvOS kept before (`EpisodeLegacyStore`) — with one `perf:` line saying what it cost.
    static func open(path: String?, defaults: UserDefaults, deviceID: String,
                     now: @escaping @Sendable () -> Date) -> Load.Opened {
        let span = Perf.begin("launch: episode store opened off main")
        let start = ContinuousClock.now
        let (model, path) = openModel(path: path, defaults: defaults, deviceID: deviceID, now: now)
        let local = EpisodeLocalMemory(table: path.flatMap { path in
            retrying { try KeyValueTable(path: path, table: EpisodeLocalMemory.tableName) }
        })
        let mirror = EpisodeMirror(records: model.takeOpenedRecords() ?? [:], local: local)
        Perf.end(span, "\(Perf.since(start))ms · \(mirror.canonicalEpisodes.count) rows, \(mirror.marks.count) marks")
        return Load.Opened(model: model, local: local, mirror: mirror)
    }

    /// The model at `path`, the earlier store imported into it first; in memory, said so in the log, when the file
    /// cannot be opened. Returns the path the store actually lives at (nil in memory).
    ///
    /// Opening writes the table's schema, so it can meet another connection mid-write — the store a profile reopen
    /// is replacing, still finishing on its own worker — and SQLite answers busy at once. This runs on the opening
    /// worker, so it waits a moment and asks again rather than lose the file to an in-memory store. A failed import
    /// keeps the earlier rows where they are, for the next open to move.
    private static func openModel(path: String?, defaults: UserDefaults, deviceID: String,
                                  now: @escaping @Sendable () -> Date) -> (EpisodeLibraryModel, String?) {
        if let path {
            do {
                try EpisodeLegacyStore.migrate(path: path, defaults: defaults, deviceID: deviceID)
            } catch {
                DenLog.shared.error(.library, "earlier episode store not moved yet at \(path): \(error)")
            }
            if let model = retrying({
                try EpisodeLibraryModel(path: path, deviceID: deviceID, runsOnMainActor: true,
                                        keepsOpenedRecords: true, now: now)
            }) {
                return (model, path)
            }
        }
        DenLog.shared.error(.library, "episode store IN-MEMORY — episode progress will NOT survive relaunch")
        // swiftlint:disable:next force_try
        return (try! EpisodeLibraryModel(path: ":memory:", deviceID: deviceID, runsOnMainActor: true,
                                         keepsOpenedRecords: true, now: now), nil)
    }
}
