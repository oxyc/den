import DenKit
import DenLibraryClient
import Foundation
import Observation

/// The tvOS screens' episode store: the shared one (`EpisodeLibraryModel`, which the iPhone and iPad use) holds every
/// row and makes every mutation; this keeps the read view the screens draw from (`EpisodeMirror`), rebuilt from the
/// model after each change, and the device-local memory beside it (`EpisodeLocalMemory`). The model runs on the main
/// actor's executor, so every read and write here is synchronous, as the screens read episode state.
@MainActor
@Observable
final class EpisodeProgressStore {
    /// A short-lived receipt used by a cross-store title action: the cascade withholds delivery until the title store
    /// accepts the matching mutation, and if it refuses, restores the series' episode rows first.
    struct MutationSnapshot {
        fileprivate let checkpoint: EpisodeLibraryModel.SeriesCheckpoint
        fileprivate let series: MediaIdentifier
    }

    struct MutationReceipt {
        fileprivate let receipt: EpisodeLibraryModel.SeriesReceipt
        fileprivate let series: MediaIdentifier
    }

    struct PlaybackReceipt: Equatable {
        let progress: Double
        let seconds: Double?
        let playing: Bool?
        let viewing: Int
        let updatedAt: Date
        let isSuppressedByReset: Bool
    }

    struct SourceAffinity: Codable, Equatable {
        var bingeGroup: String?
        var resolutionRawValue: Int

        var resolution: Resolution? { Resolution(rawValue: resolutionRawValue) }
    }

    /// One episode in progress or seen, as the screens read it (`EpisodeMirror.marks`).
    struct Mark: Codable, Equatable {
        var type: String
        var id: Int
        var season: Int
        var episode: Int
        var fraction: Double
        var updatedAt: Date
        // Series display, so Continue Watching can render the series poster.
        var title: String = ""
        var posterPath: String?
        var voteAverage: Double = 0
        /// The episode's still image, for the Continue Watching episode card (AUD-03).
        var stillPath: String?
        /// Absolute resume position (seconds), so resume works without re-deriving from runtime.
        var timeSeconds: Double = 0
        /// Explicit activity state carried with the resume point.
        var playing: Bool? = nil // swiftlint:disable:this implicit_optional_initialization
        /// The stream the user last played this episode on (info-hash identity), so resume returns
        /// to the same source instead of re-picking the top-ranked one (#1).
        var chosenStreamID: String?
        /// The series' original language (ISO 639-1), so resume can auto-pick the original audio (#4).
        var originalLanguage: String?
        var viewing: Int? // above 0: watched and started again; optional so older saved marks decode (nil is 0)
    }

    /// The read view. Reached through `saved`, never directly: while the store is still being opened off the main
    /// thread this is empty, and `saved` waits for the real one rather than answer from it.
    private var mirror = EpisodeMirror()
    @ObservationIgnored private var opened: (model: EpisodeLibraryModel, local: EpisodeLocalMemory)?
    @ObservationIgnored private var pendingLoad: EpisodeMirror.Load?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// False only while the store is still being opened off the main thread (`init(opening:)`).
    private(set) var isLoaded = true

    /// The read view, once open. A read before then waits for it on this thread, so nothing is ever shown as
    /// unwatched merely because it has not been read yet; work that can wait instead awaits `ready()`.
    var saved: EpisodeMirror {
        adoptPendingLoad()
        return mirror
    }
    /// Moves with every rebuild of the read view, and when the opened one is adopted.
    @ObservationIgnored private(set) var ledgerRevision = 0

    var marks: [String: Mark] { saved.marks }
    var watchedKeys: Set<String> { saved.watchedKeys }
    var shapes: [String: SeriesShape] { saved.shapes }
    var dismissed: [String: Date] { saved.dismissed }
    var unwatched: [String: Date] { saved.unwatched }
    var canonicalEpisodes: [String: EpisodeRow] { saved.canonicalEpisodes }

    /// The shared store, once open.
    var model: EpisodeLibraryModel {
        adoptPendingLoad()
        return opened!.model
    }
    /// The device-local memory beside the shared store (`EpisodeLocalMemory`).
    var local: EpisodeLocalMemory {
        get { adoptPendingLoad(); return opened!.local }
        set { opened?.local = newValue }
    }

    let defaults: UserDefaults
    let now: () -> Date
    @ObservationIgnored private let deviceID: String

    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onTrackerEvents: (([TrackerEvent]) -> Void)?
    @ObservationIgnored var onEpisodeActivity: (([TrackerEvent]) -> Void)?
    /// Resolves a series' display (title, poster, rating) for a mark that arrived without one — the same TMDB
    /// lookup `LibraryModel` uses to repair a bare record, set by `AppModel` alongside that one.
    @ObservationIgnored var resolveDisplay: (@Sendable (MediaIdentifier) async -> MediaItem?)?
    /// Series already attempted this session, so one TMDB cannot name isn't re-fetched on every merge.
    @ObservationIgnored var hydratingDisplay: Set<MediaIdentifier> = []
    /// The display repair under way, which the next one waits for (`hydrateMissingContinueDisplay(_:)`).
    @ObservationIgnored var displayHydration: Task<Void, Never>?
    /// Resolves a series' full detail, for the season layout of a series nobody has opened — the same detail
    /// the series page notes on load. Set by `AppModel` alongside `resolveDisplay`.
    @ObservationIgnored var resolveShape: (@Sendable (MediaIdentifier) async -> MediaDetail?)?
    /// Layouts already attempted this session, so one TMDB cannot answer isn't re-fetched every launch pass.
    @ObservationIgnored var hydratingShape: Set<MediaIdentifier> = []
    /// den-core's last Continue Watching answer per series, beside the input it answered (`continueDecision`).
    @ObservationIgnored var continueDecisions: ContinueAnswers = [:]
    typealias ContinueAnswers = [String: (input: ContinueWatching.Input, decision: ContinueDecision)]
    /// The policy call itself; a test swaps it to count what crosses the boundary.
    @ObservationIgnored var decideContinue: (ContinueWatching.Input) -> ContinueDecision = ContinueWatching.decide
    /// Set when the shared store refused a write by failing, so delivery pauses rather than send a partial intent.
    var journalError: String?

    /// The tracker intent the shared store holds, by event id.
    var trackerJournal: [String: TrackerEvent] {
        let events = model.assumeIsolated { $0.heldTrackerEvents() }
        return Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Opens the store at `path` here and now. ":memory:" keeps it for this process alone.
    init(path: String = ":memory:", defaults: UserDefaults = .standard, now: @escaping () -> Date = { Date() },
         deviceIdentity: LibraryDeviceIdentityProvider? = nil) {
        self.defaults = defaults
        self.now = now
        deviceID = (deviceIdentity ?? { LibraryDeviceIdentity.resolution(in: defaults) })().id
        let opened = EpisodeMirror.open(path: path, defaults: defaults, deviceID: deviceID,
                                        now: MainClock(now).read)
        adopt(opened)
    }

    /// Opens the store with its saved state read off the main thread — the launch path. `path` is resolved on the
    /// worker too. The store is usable at once: a read before the worker is done waits for it.
    init(opening path: @escaping @Sendable () -> String?, defaults: UserDefaults = .standard,
         now: @escaping () -> Date = { Date() }, deviceIdentity: LibraryDeviceIdentityProvider? = nil) {
        self.defaults = defaults
        self.now = now
        let deviceID = (deviceIdentity ?? { LibraryDeviceIdentity.resolution(in: defaults) })().id
        self.deviceID = deviceID
        isLoaded = false
        let clock = MainClock(now)
        let defaultsBox = DefaultsHandOff(defaults)
        let load = EpisodeMirror.Load {
            EpisodeMirror.open(path: path(), defaults: defaultsBox.defaults, deviceID: deviceID, now: clock.read)
        }
        pendingLoad = load
        loadTask = Task { [weak self] in
            await load.finished()
            self?.adoptPendingLoad()
        }
    }

    /// Returns once the saved state is open; at once for a store opened in `init(path:)`.
    func ready() async {
        await loadTask?.value
    }

    /// Take the store opened off the main thread: when the worker finishes, or at the first read if that comes
    /// sooner — in which case the read waits, and the log says for how long.
    private func adoptPendingLoad() {
        guard let load = pendingLoad else { return }
        pendingLoad = nil
        let opened = load.take()
        if opened.waitedMs > 0 {
            DenLog.shared.info(.perf, "launch: episode store read before it opened — main thread waited \(opened.waitedMs)ms")
        }
        adopt(opened)
        isLoaded = true
    }

    private func adopt(_ store: EpisodeMirror.Load.Opened) {
        opened = (store.model, store.local)
        var adopted = store.mirror
        adopted.revisions = store.model.assumeIsolated { $0.collectionSeriesRevisions() }
        mirror = adopted
        ledgerRevision &+= 1
        if !adopted.marks.isEmpty || !adopted.watchedKeys.isEmpty { nameWhatArrivedNameless() }
    }

    func key(_ series: MediaIdentifier, _ season: Int, _ episode: Int) -> String {
        EpisodeMirror.key(series, season, episode)
    }

    func titleKey(_ id: MediaIdentifier) -> String { EpisodeMirror.titleKey(id) }

    /// Rebuild the read view of one series from the shared store.
    func refresh(_ series: MediaIdentifier) {
        let (record, revision) = model.assumeIsolated {
            ($0.seriesRecords(for: [series])[series], $0.collectionRevision(for: series))
        }
        let local = self.local
        mirror.replace(series, with: record, local: local)
        mirror.revisions[series] = revision
        ledgerRevision &+= 1
    }

    /// Rebuild every series the shared store says changed since the read view last looked. Returns whether any did.
    @discardableResult
    func refreshChanged() -> Bool {
        let held = saved.revisions
        let (revisions, records) = model.assumeIsolated { model -> ([MediaIdentifier: Int], [MediaIdentifier: EpisodeLibraryModel.SeriesRecord]) in
            let revisions = model.collectionSeriesRevisions()
            let changed = Set(revisions.keys).union(held.keys).filter { revisions[$0] != held[$0] }
            return (revisions, changed.isEmpty ? [:] : model.seriesRecords(for: changed))
        }
        let changed = Set(revisions.keys).union(held.keys).filter { revisions[$0] != held[$0] }
        guard !changed.isEmpty else { return false }
        let local = self.local
        for id in changed { mirror.replace(id, with: records[id], local: local) }
        mirror.revisions = revisions
        ledgerRevision &+= 1
        return true
    }

    /// `syncsSoon` false is the player's periodic save while it plays: the position is kept here at once, and goes
    /// out with the next sync the foreground poll runs anyway, rather than scheduling one of its own every save.
    @discardableResult
    func record(series: MediaIdentifier, season: Int, episode: Int, fraction: Double,
                seriesItem: MediaItem? = nil, episodeStillPath: String? = nil, timeSeconds: Double = 0,
                chosenStreamID: String? = nil, playing: Bool? = nil, at: Date? = nil,
                syncsSoon: Bool = true, expectedViewing: Int? = nil) -> Bool {
        let name = key(series, season, episode)
        let clamped = min(1, max(0, fraction))
        let seconds = timeSeconds > 0 ? timeSeconds : nil
        // The periodic player save carries `syncsSoon == false`. While paused those calls carry the exact same
        // position and display, so writing them again would rebuild projections for no new fact. An explicit
        // pause/exit carries `syncsSoon == true` and is written: another device then gets the full guarded Resume
        // lease from the deliberate pause, not from an older periodic tick.
        if !syncsSoon, let held = marks[name], held.fraction == clamped, held.timeSeconds == timeSeconds,
           held.playing == playing, held.title == (seriesItem?.title ?? held.title),
           held.posterPath == (seriesItem?.posterPath ?? held.posterPath),
           held.stillPath == (episodeStillPath ?? held.stillPath),
           held.chosenStreamID == (chosenStreamID ?? held.chosenStreamID) {
            return true
        }
        let written: Bool
        do {
            written = try model.assumeIsolated { model in
                if try model.record(id: series, display: seriesItem, season: season, episode: episode,
                                    progress: clamped, seconds: seconds, playing: playing, at: at,
                                    expectedViewing: expectedViewing, restampsUnchanged: syncsSoon) {
                    return true
                }
                // No new row: either the progress was already exactly this, or the store refused it.
                guard let held = model.playbackReceipt(for: series, coord: EpisodeCoord(season: season, episode: episode)),
                      expectedViewing.map({ $0 == held.viewing }) ?? true,
                      held.progress == clamped, held.seconds == seconds, held.playing == playing else { return false }
                if let seriesItem { try model.noteDisplay(seriesItem) }
                return true
            }
        } catch {
            DenLog.shared.error(.library, "episode progress not saved for s\(season)e\(episode): \(error)")
            journalError = "Couldn’t save episode progress. Reopen Den to retry safely."
            return false
        }
        guard written else {
            DenLog.shared.notice(.library, "s\(season)e\(episode) refused by the episode store")
            return false
        }
        local.remember(still: episodeStillPath, stream: chosenStreamID, for: name)
        refresh(series)
        if syncsSoon, !PlaybackFlags.progressSyncDisabled { onChange?() }
        return true
    }

    /// Exact O(1) receipt for the row `record` mutates.
    func playbackReceipt(series: MediaIdentifier, season: Int, episode: Int) -> PlaybackReceipt? {
        let coord = EpisodeCoord(season: season, episode: episode)
        return model.assumeIsolated { $0.playbackReceipt(for: series, coord: coord) }.map {
            PlaybackReceipt(progress: $0.progress, seconds: $0.seconds, playing: $0.playing, viewing: $0.viewing,
                            updatedAt: $0.updatedAt, isSuppressedByReset: $0.isSuppressedByReset)
        }
    }

    /// The stream last played for a specific episode (info-hash identity), to resume on the same source.
    func chosenStream(series: MediaIdentifier, season: Int, episode: Int) -> String? {
        local.streams[key(series, season, episode)]
    }

    /// Remember the release family the viewer chose for a series. `bingeGroup` is an addon-stable pack
    /// identity; resolution is the safe fallback when that exact pack is absent from a later episode.
    func rememberSourceAffinity(series: MediaIdentifier, bingeGroup: String?, resolution: Resolution?) {
        let resolution = resolution ?? .unknown
        guard bingeGroup != nil || resolution != .unknown else { return }
        local.remember(SourceAffinity(bingeGroup: bingeGroup, resolutionRawValue: resolution.rawValue),
                       for: titleKey(series))
    }

    /// Resume an episode's exact encode first. For a new episode, prefer the last pack/release selected
    /// anywhere in the series, then its resolution, while retaining every other ranked fallback.
    func prioritizingSourceAffinity(_ streams: [RankedStream], series: MediaIdentifier,
                                    episodeStreamID: String?) -> [RankedStream] {
        if let episodeStreamID,
           let index = streams.firstIndex(where: { DeadStreamStore.identity($0) == episodeStreamID }) {
            var ordered = streams
            ordered.insert(ordered.remove(at: index), at: 0)
            return ordered
        }
        guard let affinity = local.affinities[titleKey(series)],
              let pick = BingePlan.continuationSource(from: streams, bingeGroup: affinity.bingeGroup,
                                                      preferredResolution: affinity.resolution) else {
            return streams
        }
        return [pick] + streams.filter { $0.stream.url != pick.stream.url }
    }

    /// The complete bulk intent commits before any projection or delivery.
    @discardableResult
    func markEpisode(series: MediaIdentifier, season: Int, episode: Int, watched: Bool,
                     seriesItem: MediaItem? = nil, stillPath: String? = nil, asOf: Date? = nil) -> Bool {
        markEpisodes(series: series, coords: [(season, episode)], watched: watched,
                     seriesItem: seriesItem, stillPath: stillPath, asOf: asOf)
    }

    /// `asOf` marks as of that time instead of now, and writes nothing for an episode whose state is already later
    /// (an assistant's request never overrides a change made after it was sent: den-spec assistant-v1 §6).
    @discardableResult
    func markEpisodes(series: MediaIdentifier, coords: [(season: Int, episode: Int)], watched: Bool,
                      seriesItem: MediaItem? = nil, stillPath: String? = nil, asOf: Date? = nil) -> Bool {
        guard let events = markEpisodesWithheld(
            series: series, coords: coords, watched: watched,
            seriesItem: seriesItem, stillPath: stillPath, asOf: asOf
        ) else { return false }
        deliverEpisodeMutation(events)
        return true
    }

    /// The durable half of `markEpisodes`, without publishing tracker/sync work yet. A series/title cascade uses
    /// this so a refused title-store mutation can restore the episode rows without having already exported work.
    func markEpisodesWithheld(series: MediaIdentifier, coords: [(season: Int, episode: Int)], watched: Bool,
                              seriesItem: MediaItem? = nil, stillPath: String? = nil,
                              asOf: Date? = nil) -> [TrackerEvent]? {
        guard journalError == nil else { return nil }
        let exact = coords.map { EpisodeCoord(season: $0.season, episode: $0.episode) }
        let events: [TrackerEvent]?
        do {
            events = try model.assumeIsolated {
                try $0.setEpisodes(series, coords: exact, watched: watched, display: seriesItem,
                                   at: asOf, emitActivity: false)
            }
        } catch {
            DenLog.shared.error(.library, "episode action not saved; it remains retryable: \(error)")
            return nil
        }
        guard let events else { return nil }
        if let stillPath {
            for coord in exact { local.remember(still: stillPath, stream: nil, for: key(series, coord.season, coord.episode)) }
        }
        refresh(series)
        return events
    }

    /// The series' episode state before a two-store action.
    func mutationSnapshot(series: MediaIdentifier,
                          coords: [(season: Int, episode: Int)]? = nil) -> MutationSnapshot? {
        MutationSnapshot(checkpoint: model.assumeIsolated { $0.checkpoint(series) }, series: series)
    }

    func mutationReceipt(since snapshot: MutationSnapshot, newEvents: [TrackerEvent] = []) -> MutationReceipt {
        MutationReceipt(receipt: model.assumeIsolated { $0.receipt(since: snapshot.checkpoint) },
                        series: snapshot.series)
    }

    /// Restore before announcing the refusal: only rows still exactly as the refused action left them.
    func restore(_ receipt: MutationReceipt) -> Bool {
        do {
            guard try model.assumeIsolated({ try $0.restore(receipt.receipt) }) else { return false }
        } catch {
            journalError = "Couldn’t restore episode progress after a refused title change. Reopen Den to retry safely."
            DenLog.shared.error(.library, "episode action rollback failed: \(error)")
            return false
        }
        refresh(receipt.series)
        return true
    }

    func deliverEpisodeMutation(_ events: [TrackerEvent]) {
        guard !events.isEmpty else { return }
        onTrackerEvents?(events)
        onEpisodeActivity?(events)
        onChange?()
    }

    func deliverEpisodeReset(_ events: [TrackerEvent] = []) {
        if !events.isEmpty { onEpisodeActivity?(events) }
        onChange?()
    }

    /// Record episodes a tracker reports watched: the watched bit only, with no time of its own, and never under
    /// a reset of the series (it carries no time, so it can't prove it came after one).
    func noteWatchedFromTracker(_ episodes: [(series: MediaIdentifier, coord: EpisodeCoord)]) {
        let changed: Bool
        do {
            changed = try model.assumeIsolated { try $0.noteWatchedFromTracker(episodes) }
        } catch {
            DenLog.shared.error(.library, "tracker watched episodes not saved: \(error)")
            return
        }
        guard changed else { return }
        for series in Set(episodes.map(\.series)) { refresh(series) }
        onChange?()
    }

    /// Forget all episode progress for a series (used when un-seeing it, so the completion rollup no longer counts
    /// it as watched): the series' reset, which no older row from anywhere can come back past.
    @discardableResult
    func clear(series: MediaIdentifier, asOf: Date? = nil, notify: Bool = true) -> Bool {
        guard let events = clearWithheld(series: series, asOf: asOf) else { return false }
        if notify { deliverEpisodeReset(events) }
        return true
    }

    /// The resume fraction for an episode (0 if none; 1 for a watched episode with no time of its own).
    func fraction(series: MediaIdentifier, season: Int, episode: Int) -> Double {
        let episodeKey = key(series, season, episode)
        return marks[episodeKey]?.fraction ?? (watchedKeys.contains(episodeKey) ? 1 : 0)
    }

    /// Where to resume — 0 for an episode that is effectively finished.
    ///
    /// This is what the player wrote (`model.progress.time`); resume with this, not `fraction × TMDB-runtime`,
    /// which is a rounded whole-minute average episode length and lands several seconds off. The rule is the
    /// iPhone's (`PlaybackResume.episodeStart`); `episodeRuntimeMinutes` is the episode's own runtime, when the
    /// screen has it.
    func resumeSeconds(series: MediaIdentifier, season: Int, episode: Int,
                       episodeRuntimeMinutes: Int? = nil) -> Double {
        guard let mark = marks[key(series, season, episode)] else { return 0 }
        return PlaybackResume.episodeStart(progress: mark.fraction, seconds: mark.timeSeconds,
                                           episodeRuntimeMinutes: episodeRuntimeMinutes)
    }

    func isWatched(series: MediaIdentifier, season: Int, episode: Int) -> Bool {
        let episodeKey = key(series, season, episode)
        return watchedKeys.contains(episodeKey)
            || (marks[episodeKey]?.fraction ?? 0) >= LibraryRecord.watchedThreshold
    }

    /// Whether any episode of a series has progress: a poster marks it as being watched.
    func isStarted(series: MediaIdentifier) -> Bool {
        !saved.marks(of: series).isEmpty
    }

    /// One series' episode state as its page draws it, read in one pass and WITHOUT registering an observation:
    /// for a reader that follows the store itself (`DetailSeriesProgress`), so a save for another series does not
    /// redraw the view that asked.
    func seriesProgress(_ series: MediaIdentifier, seasons: [Season], lastAired: EpisodeCoord?) -> SeriesProgressSnapshot {
        adoptPendingLoad()
        let view = _mirror
        let newest = Self.newestMark(of: series, in: view)
        let state = SeriesProgress.state(seasons: seasons, lastAired: lastAired) { season, episode in
            let episodeKey = EpisodeMirror.key(series, season, episode)
            return view.watchedKeys.contains(episodeKey)
                || (view.marks[episodeKey]?.fraction ?? 0) >= LibraryRecord.watchedThreshold
        }
        return SeriesProgressSnapshot(latestSeason: newest?.season, state: state)
    }

    /// The series' most recently touched mark.
    private static func newestMark(of series: MediaIdentifier, in view: EpisodeMirror) -> Mark? {
        view.marks(of: series).max { $0.updatedAt < $1.updatedAt }
    }
}

extension EpisodeProgressStore {
    /// When the series' most recently touched episode mark was made, read without registering an observation: the
    /// time its completion stands as of. A series with no mark (completed by a tracker import) answers the epoch,
    /// older than any choice the viewer has made since.
    func newestMarkAt(series: MediaIdentifier) -> Date {
        adoptPendingLoad()
        return Self.newestMark(of: series, in: _mirror)?.updatedAt ?? Date(timeIntervalSince1970: 0)
    }
}

/// The store's clock for the shared model, which asks it only on the main actor's executor it runs on.
private final class MainClock: @unchecked Sendable {
    private let now: () -> Date
    init(_ now: @escaping () -> Date) { self.now = now }
    var read: @Sendable () -> Date { { [self] in now() } }
}

/// UserDefaults handed to the opening worker, which reads the earlier store's blobs once.
private final class DefaultsHandOff: @unchecked Sendable {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults) { self.defaults = defaults }
}
