import DenKit
import Foundation
import Synchronization
// swiftlint:disable file_length
// swiftlint:disable type_body_length

/// A lock-backed generation token for schedule publication. Authority invalidation and an accepted schedule
/// mutation use the same lock, so neither can interleave at the commit boundary.
public final class EpisodeAiringCommitAuthority: Sendable {
    public struct Token: Sendable {
        fileprivate let authority: EpisodeAiringCommitAuthority
        fileprivate let generation: UInt64
    }

    private let generation = Mutex<UInt64>(0)

    public init() {}

    public func capture() -> Token {
        Token(authority: self, generation: generation.withLock { $0 })
    }

    public func invalidate() {
        generation.withLock { $0 &+= 1 }
    }

    fileprivate func withCurrent<Result>(_ token: Token, perform: () -> Result) -> Result? {
        guard token.authority === self else { return nil }
        return generation.withLock { current in
            guard current == token.generation else { return nil }
            return perform()
        }
    }
}

public struct EpisodeContinueEntry: Sendable, Identifiable, Equatable {
    public let series: MediaItem
    public let target: ContinueTarget
    public let updatedAt: Date
    public let seconds: Double?
    /// When `target`'s episode comes out, for a caught-up series kept on the row waiting for it; nil once it is out.
    public let upcoming: ReleaseNotice?
    public var id: MediaIdentifier { series.identifier }

    public init(series: MediaItem, target: ContinueTarget, updatedAt: Date, seconds: Double?,
                upcoming: ReleaseNotice? = nil) {
        self.series = series
        self.target = target
        self.updatedAt = updatedAt
        self.seconds = seconds
        self.upcoming = upcoming
    }
}

/// One started series as the Continue Watching row weighs it (`EpisodeContinueRow.assemble`): the policy's input, and
/// what its card shows wherever the row places it. Kept per series, so a write asks again about that series alone.
public struct EpisodeContinueCandidate: Sendable, Identifiable, Equatable {
    public let row: ContinueWatching.RowSeries
    public let series: MediaItem
    public let updatedAt: Date
    /// The resume position of each episode that has one: whichever episode the row places the series at.
    public let seconds: [EpisodeCoord: Double]
    public var id: MediaIdentifier { series.identifier }

    public init(row: ContinueWatching.RowSeries, series: MediaItem, updatedAt: Date, seconds: [EpisodeCoord: Double]) {
        self.row = row
        self.series = series
        self.updatedAt = updatedAt
        self.seconds = seconds
    }

    /// The series' card where the row placed it.
    public func entry(at place: ContinueWatching.Place) -> EpisodeContinueEntry {
        let target: ContinueTarget
        var upcoming: ReleaseNotice?
        var noResumePosition = false
        switch place {
        case .resume(let coord, let fraction):
            target = ContinueTarget(episode: coord, resumeFraction: fraction, kind: .resume)
        case .next(let coord):
            target = ContinueTarget(episode: coord, resumeFraction: 0, kind: .next)
        case .upcoming(let coord, let date):
            target = ContinueTarget(episode: coord, resumeFraction: 0, kind: .next)
            // The schedule is den-atlas's, which dates an episode by the day its service releases it.
            upcoming = .out(date, service: nil)
        case .hold(let coord, let fraction, let finished):
            target = ContinueTarget(episode: coord, resumeFraction: fraction, kind: finished ? .start : .resume)
            noResumePosition = finished
        }
        return EpisodeContinueEntry(series: series, target: target, updatedAt: updatedAt,
                                    seconds: noResumePosition ? nil : seconds[target.episode], upcoming: upcoming)
    }
}

public struct EpisodeHistoryEntry: Sendable, Identifiable, Equatable {
    public let series: MediaItem
    public let watchedEpisodes: Int
    public let totalEpisodes: Int?
    public let latestEpisode: EpisodeCoord?
    public let watchedAt: Date
    public var id: MediaIdentifier { series.identifier }

    public init(series: MediaItem, watchedEpisodes: Int, totalEpisodes: Int?,
                latestEpisode: EpisodeCoord?, watchedAt: Date) {
        self.series = series
        self.watchedEpisodes = watchedEpisodes
        self.totalEpisodes = totalEpisodes
        self.latestEpisode = latestEpisode
        self.watchedAt = watchedAt
    }
}

/// The profile-scoped episode projection shared by mobile presentation and the record log.
///
/// The wire rows remain authoritative. Display and series shape are only an offline cache, deliberately
/// colocated so an episode received from another device can become a useful Continue Watching entry as soon as
/// this profile has viewed the series detail once. The actor is also the single owner of its SQLite connection.
public actor EpisodeLibraryModel: EpisodeProgressSyncing {
    public struct MutationGeneration: Sendable, Equatable {
        fileprivate let authority: RuntimeFence
        fileprivate let global: UInt64
        fileprivate let title: UInt64
        fileprivate let identifier: MediaIdentifier

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.authority === rhs.authority && lhs.global == rhs.global && lhs.title == rhs.title
                && lhs.identifier == rhs.identifier
        }
    }

    fileprivate final class RuntimeFence: @unchecked Sendable {
        private let lock = NSLock()
        private var active: Bool
        private var writable = true
        private var generation: UInt64 = 0
        private var titleGenerations: [MediaIdentifier: UInt64] = [:]

        init(active: Bool) { self.active = active }
        func setActive(_ value: Bool) {
            lock.lock()
            defer { lock.unlock() }
            guard active != value else { return }
            active = value
            generation &+= 1
        }
        func setWritable(_ value: Bool) {
            lock.lock()
            defer { lock.unlock() }
            guard writable != value else { return }
            writable = value
            generation &+= 1
        }
        func invalidateMutations() {
            lock.lock()
            defer { lock.unlock() }
            guard active else { return }
            generation &+= 1
        }
        func invalidateMutations(for ids: Set<MediaIdentifier>) {
            lock.lock()
            defer { lock.unlock() }
            guard active else { return }
            for id in ids { titleGenerations[id, default: 0] &+= 1 }
        }
        func mutationSnapshot(for id: MediaIdentifier) -> MutationGeneration? {
            lock.lock()
            defer { lock.unlock() }
            guard active else { return nil }
            return MutationGeneration(
                authority: self, global: generation,
                title: titleGenerations[id, default: 0], identifier: id
            )
        }
        func isCurrent(_ expected: MutationGeneration, for id: MediaIdentifier) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return active && expected.authority === self
                && expected.identifier == id && generation == expected.global
                && titleGenerations[id, default: 0] == expected.title
        }
        func snapshot() -> UInt64? {
            lock.lock()
            defer { lock.unlock() }
            return active ? generation : nil
        }
        func isCurrent(_ expected: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return active && generation == expected
        }
        /// Linearizes the durable commit with deactivation: once `setActive(false)` returns, no old-generation
        /// SQLite write can still begin or be in flight.
        func commit<T>(_ expected: UInt64, _ operation: () throws -> T) rethrows -> T? {
            lock.lock()
            defer { lock.unlock() }
            guard active && writable && generation == expected else { return nil }
            return try operation()
        }
        func commitMutation<T>(_ expected: MutationGeneration, for id: MediaIdentifier,
                               _ operation: () throws -> T) rethrows -> T? {
            lock.lock()
            defer { lock.unlock() }
            guard active && writable, expected.authority === self,
                  expected.identifier == id,
                  generation == expected.global,
                  titleGenerations[id, default: 0] == expected.title else { return nil }
            return try operation()
        }
        /// The same fence for rows this profile's log already holds. `writable` gates this device's own edits; a
        /// fold of the log is no edit, and refusing it loses the rows, since the log's cursor moves past them anyway.
        func commitReceived<T>(_ expected: UInt64, _ operation: () throws -> T) rethrows -> T? {
            lock.lock()
            defer { lock.unlock() }
            guard active && generation == expected else { return nil }
            return try operation()
        }
        /// Presentation authorization is control-plane state, not a viewer mutation. A sealed cached profile must
        /// be able to replace its scope and purge rich metadata while the store remains read-only, but retirement
        /// or any intervening writable transition still invalidates the captured generation.
        func commitAuthorization<T>(_ expected: UInt64, replacingScope: Bool,
                                    _ operation: () throws -> T) rethrows -> T? {
            lock.lock()
            defer { lock.unlock() }
            guard active && generation == expected else { return nil }
            // A changed policy scope retires mutations that captured the old generation but have not reached
            // their durable commit yet. An unchanged restricted revalidation can clear cached display metadata
            // without making routine control polling reject a concurrent legitimate edit.
            if replacingScope { generation &+= 1 }
            return try operation()
        }
    }

    public struct SeriesShape: Codable, Equatable, Sendable {
        public let episodeCounts: [Int: Int]
        public let lastAired: EpisodeCoord?

        public init(episodeCounts: [Int: Int], lastAired: EpisodeCoord?) {
            self.episodeCounts = episodeCounts
            self.lastAired = lastAired
        }

        private enum CodingKeys: String, CodingKey {
            case episodeCounts, lastAiredSeason, lastAiredEpisode
        }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            episodeCounts = try values.decode([Int: Int].self, forKey: .episodeCounts)
            if let season = try values.decodeIfPresent(Int.self, forKey: .lastAiredSeason),
               let episode = try values.decodeIfPresent(Int.self, forKey: .lastAiredEpisode) {
                lastAired = EpisodeCoord(season: season, episode: episode)
            } else {
                lastAired = nil
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(episodeCounts, forKey: .episodeCounts)
            try values.encodeIfPresent(lastAired?.season, forKey: .lastAiredSeason)
            try values.encodeIfPresent(lastAired?.episode, forKey: .lastAiredEpisode)
        }

        public var seasons: [Season] {
            episodeCounts.sorted { $0.key < $1.key }.map {
                Season(id: TMDBID($0.key), seasonNumber: $0.key, name: "Season \($0.key)", overview: "",
                       posterPath: nil, episodeCount: $0.value, airDate: nil)
            }
        }
    }

    public enum MetadataAuthorizationError: Error, Equatable {
        case staleAuthority
    }

    public struct EpisodeSelection: Equatable, Sendable, Identifiable {
        public let coord: EpisodeCoord
        public let progress: Double
        public let seconds: Double?
        public let playing: Bool?
        public let viewing: Int
        public let updatedAt: Date?
        public var id: String { "\(coord.season):\(coord.episode)" }
        public var isWatched: Bool { progress >= LibraryRecord.watchedThreshold }
    }

    public struct PlaybackReceipt: Equatable, Sendable {
        public let progress: Double
        public let seconds: Double?
        public let playing: Bool?
        public let viewing: Int
        public let updatedAt: Date
        public let isSuppressedByReset: Bool
    }

    public typealias ContinueEntry = EpisodeContinueEntry
    public typealias HistoryEntry = EpisodeHistoryEntry

    fileprivate struct StoredExtra: Codable, Equatable, Sendable {
        var dismissedAt: Date?
        var episodesResetAt: Date?
    }

    private struct StoredDisplay: Codable, Equatable, Sendable {
        let title: String
        let overview: String
        let posterPath: String?
        let backdropPath: String?
        let voteAverage: Double
        let releaseDate: Date?
        let genreIDs: [Int]
        let originalLanguage: String?

        /// `held` keeps its backdrop when `item` has none: a player's or card's item often carries no backdrop, and
        /// that says nothing about the one a series' detail already gave.
        init(_ item: MediaItem, keepingBackdrop held: StoredDisplay? = nil) {
            title = item.title
            overview = item.overview
            posterPath = item.posterPath
            backdropPath = item.backdropPath ?? held?.backdropPath
            voteAverage = item.voteAverage
            releaseDate = item.releaseDate
            genreIDs = item.genreIDs
            originalLanguage = item.originalLanguage
        }

        func item(_ id: MediaIdentifier) -> MediaItem {
            MediaItem(identifier: id, title: title, overview: overview, posterPath: posterPath,
                      backdropPath: backdropPath, voteAverage: voteAverage, releaseDate: releaseDate,
                      genreIDs: genreIDs, originalLanguage: originalLanguage)
        }
    }

    private struct LoadedState {
        var rows: [String: EpisodeRow] = [:]
        var extras: [MediaIdentifier: StoredExtra] = [:]
        var displays: [MediaIdentifier: StoredDisplay] = [:]
        var shapes: [MediaIdentifier: SeriesShape] = [:]
        var events: [String: TrackerEvent] = [:]
        var metadataScope: String?
        var permitsLibraryMetadataFallback = true
        var inertEventsPruned = false
    }

    /// Called ONLY for locally originated episode watched/unwatched mutations (never synced `merge`/`fold`
    /// or tracker imports).
    public var onLocalEpisodeActivity: (@Sendable ([TrackerEvent]) -> Void)?

    public func setOnLocalEpisodeActivity(_ handler: (@Sendable ([TrackerEvent]) -> Void)?) {
        onLocalEpisodeActivity = handler
    }

    private struct EpisodeMutation {
        var puts: [(String, Data)] = []
        var replacements: [(String, EpisodeRow)] = []
        var events: [TrackerEvent] = []
    }

    /// One series as stored: its raw rows (a reset-hidden row included), its title extras, display and shape. What a
    /// client that keeps its own synchronous read view of this store (tvOS) rebuilds that view from, per series.
    public struct SeriesRecord: Sendable, Equatable {
        public let rows: [EpisodeRow]
        public let dismissedAt: Date?
        public let episodesResetAt: Date?
        public let display: MediaItem?
        public let shape: SeriesShape?
    }

    /// The series' state before a two-store action, so a refusal by the other store can put it back.
    public struct SeriesCheckpoint: Sendable {
        fileprivate let id: MediaIdentifier
        fileprivate let rows: [String: EpisodeRow]
        fileprivate let extra: StoredExtra?
        fileprivate let eventIDs: Set<String>
    }

    /// A checkpoint and what the action left, compared row by row on restore.
    public struct SeriesReceipt: Sendable {
        fileprivate let before: SeriesCheckpoint
        fileprivate let rows: [String: EpisodeRow]
        fileprivate let extra: StoredExtra?
        fileprivate let events: Set<String>
    }

    /// The executor this store runs on. nil is its own serial queue; the main actor's lets a main-actor client
    /// (tvOS) read and write it synchronously through `assumeIsolated`, as its screens read episode state.
    private nonisolated let queue: DispatchSerialQueue?
    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue?.asUnownedSerialExecutor() ?? MainActor.sharedUnownedExecutor
    }

    private let table: KeyValueTable
    private let deviceID: String
    private let now: @Sendable () -> Date
    private var rows: [String: EpisodeRow] = [:]
    /// Every row's state for the record log, kept beside `rows` once first asked for, so a sync after one write
    /// builds one state rather than one per episode ever watched. `stateList` is its array, rebuilt after a change.
    private var states: [String: EpisodeState]?
    private var stateList: [EpisodeState]?
    private nonisolated let opened: Mutex<[MediaIdentifier: SeriesRecord]?>
    /// Row keys by series, so one series' rows are read without scanning every row. Written only by `setRow`.
    private var rowKeys: [MediaIdentifier: Set<String>] = [:]
    /// Watched history by series. Only the series in `staleHistory` are re-read from their rows on the next read.
    private var watchedIndex = WatchedIndex()
    private var staleHistory: Set<MediaIdentifier> = []
    /// Series with any episode in progress or seen, for the placeholder display; kept beside `watchedIndex`.
    private var withEpisodes: Set<MediaIdentifier> = []
    /// den-core's last Continue Watching answer per series, beside the input it answered: the same input gets the
    /// same answer, so an unchanged series is not asked again.
    private var continueDecisions: [MediaIdentifier: (input: ContinueWatching.Input, decision: ContinueDecision)] = [:]
    private var extras: [MediaIdentifier: StoredExtra] = [:]
    private var displays: [MediaIdentifier: StoredDisplay] = [:]
    private var shapes: [MediaIdentifier: SeriesShape] = [:]
    /// When each followed series' episodes come out (`noteAiring`): a caught-up series whose next episode is due
    /// soon stays on Continue Watching (den-core `continue_entry`). Not stored: each launch asks den-atlas again.
    private var schedules: [MediaIdentifier: ContinueWatching.Schedule] = [:]
    /// O(series) snapshot/O(1) mutation index used by aggregate presentation to identify exactly what changed.
    private var collectionRevisionBySeries: [MediaIdentifier: Int] = [:]
    /// Display/shape authority changes are independent from progress. Detail presentation must not mistake a
    /// re-authorized or refreshed metadata bundle for an unrelated global episode write.
    private var metadataRevisionBySeries: [MediaIdentifier: Int] = [:]
    private var events: [String: TrackerEvent] = [:]
    private var metadataScope: String?
    private var permitsLibraryMetadataFallback = true
    private nonisolated let runtimeFence: RuntimeFence

    public private(set) var contentRevision = 0
    public private(set) var lastError: String?

    /// `runsOnMainActor` puts the store on the main actor's executor (`unownedExecutor`). `keepsOpenedRecords` keeps
    /// every series' record as read at open, for `takeOpenedRecords()` on the thread that opened it.
    public init(path: String, deviceID: String, initiallyActive: Bool = true, runsOnMainActor: Bool = false,
                keepsOpenedRecords: Bool = false, now: @escaping @Sendable () -> Date = { Date() }) throws {
        let stored = try KeyValueTable(path: path, table: Self.tableName, tracksRevision: true)
        var loaded = try Self.load(from: stored)
        Self.pruneInertEvents(&loaded, in: stored)
        queue = runsOnMainActor ? nil : DispatchSerialQueue(label: "den.episode-library")
        table = stored
        self.deviceID = deviceID
        self.now = now
        runtimeFence = RuntimeFence(active: initiallyActive)
        self.opened = Mutex(keepsOpenedRecords ? Self.records(of: loaded) : nil)
        rows = loaded.rows
        for (key, row) in loaded.rows {
            rowKeys[MediaIdentifier(row.title.id, row.title.type), default: []].insert(key)
        }
        staleHistory = Set(rowKeys.keys)
        extras = loaded.extras
        displays = loaded.displays
        shapes = loaded.shapes
        let collectionIDs = Set(rowKeys.keys).union(extras.keys).union(displays.keys).union(shapes.keys)
        collectionRevisionBySeries = Dictionary(uniqueKeysWithValues: collectionIDs.map { ($0, 1) })
        let metadataIDs = Set(displays.keys).union(shapes.keys)
        metadataRevisionBySeries = Dictionary(uniqueKeysWithValues: metadataIDs.map { ($0, 1) })
        events = loaded.events
        metadataScope = loaded.metadataScope
        permitsLibraryMetadataFallback = loaded.permitsLibraryMetadataFallback
    }

    /// Invalidates all work owned by a retired profile runtime. Starting it again is a new generation.
    public nonisolated func setRuntimeActive(_ active: Bool) { runtimeFence.setActive(active) }
    public nonisolated func setRuntimeWritable(_ writable: Bool) { runtimeFence.setWritable(writable) }
    nonisolated func captureMutationGeneration(for id: MediaIdentifier) -> MutationGeneration? {
        runtimeFence.mutationSnapshot(for: id)
    }
    nonisolated func invalidateMutationGeneration() { runtimeFence.invalidateMutations() }
    nonisolated func invalidateMutationGeneration(for ids: Set<MediaIdentifier>) {
        runtimeFence.invalidateMutations(for: ids)
    }

    /// Every write of a row, an extra or an event moves `contentRevision`. nil while retired, when the reads below
    /// answer empty.
    public func revision() async -> Int? {
        runtimeFence.snapshot() == nil ? nil : contentRevision
    }

    /// The table's own revision: every row, extra and event this model keeps is a row there, written through it.
    public func durableRevision() async -> Int? {
        runtimeFence.snapshot() == nil ? nil : table.revision()
    }

    /// A stable in-process token for one series' displayed progress. Detail pages use this to ignore the global
    /// episode-store revision when another series changes.
    public func seriesRevision(for id: MediaIdentifier) -> Int? {
        guard runtimeFence.snapshot() != nil else { return nil }
        var hasher = Hasher()
        hasher.combine(id)
        for value in selections(for: id) {
            hasher.combine(value.coord.season)
            hasher.combine(value.coord.episode)
            hasher.combine(value.progress)
            hasher.combine(value.seconds)
            hasher.combine(value.playing)
            hasher.combine(value.viewing)
            hasher.combine(value.updatedAt)
        }
        return hasher.finalize()
    }

    /// A per-series token for cached display/shape metadata. Unlike `seriesRevision`, this changes when profile
    /// authorization purges metadata or a refreshed detail updates it while episode progress stays identical.
    public func seriesMetadataRevision(for id: MediaIdentifier) -> Int? {
        guard runtimeFence.snapshot() != nil else { return nil }
        return metadataRevisionBySeries[id]
    }

    /// Stable, process-local revisions for every series that can participate in aggregate Continue/History rows.
    public func collectionSeriesRevisions() -> [MediaIdentifier: Int] {
        guard runtimeFence.snapshot() != nil else { return [:] }
        return collectionRevisionBySeries
    }

    /// One series' O(1) Continue/follow authority token, without copying the full revision directory.
    public func collectionRevision(for id: MediaIdentifier) -> Int? {
        guard runtimeFence.snapshot() != nil else { return nil }
        return collectionRevisionBySeries[id] ?? 0
    }

    /// Compares one pass's candidate authorities in a single actor turn, without rebuilding standings or rows.
    public func collectionRevisionsAreCurrent(_ expected: [MediaIdentifier: Int]) -> Bool {
        guard runtimeFence.snapshot() != nil else { return false }
        return expected.allSatisfy { id, revision in
            collectionRevisionBySeries[id] ?? 0 == revision
        }
    }

    public func trackerEvents() async throws -> [TrackerEvent] {
        heldTrackerEvents()
    }

    /// `trackerEvents`, for a caller already on this store's executor.
    public func heldTrackerEvents() -> [TrackerEvent] {
        guard runtimeFence.snapshot() != nil else { return [] }
        return Array(events.values)
    }

    /// When each title was taken off Continue Watching. A film has no episode rows, so this is the only place its
    /// dismissal lives; the row's assembly drops a film dismissed at or after its last activity.
    public func titleDismissals() -> [MediaIdentifier: Date] {
        guard runtimeFence.snapshot() != nil else { return [:] }
        return extras.compactMapValues(\.dismissedAt)
    }

    public func episodeStates() async -> [EpisodeState] {
        guard runtimeFence.snapshot() != nil else { return [] }
        if let stateList { return stateList }
        let built = states ?? rows.compactMapValues(EpisodeState.init(row:))
        states = built
        let list = Array(built.values)
        stateList = list
        return list
    }

    public func titleExtras() async -> [MediaIdentifier: TitleExtras] {
        guard runtimeFence.snapshot() != nil else { return [:] }
        return extras.mapValues { TitleExtras(dismissedAt: $0.dismissedAt, episodesResetAt: $0.episodesResetAt) }
    }

    // swiftlint:disable cyclomatic_complexity
    /// Fold remote canonical rows into this profile. Older rows remain stored because the title reset is the
    /// tombstone that prevents resurrection; all user-facing projections apply that reset before reading them.
    public func merge(episodes incoming: [EpisodeState], extras incomingExtras: [MediaIdentifier: TitleExtras]) async -> Bool {
        fold(episodes: incoming, extras: incomingExtras)
    }

    /// `merge`, for a caller already on this store's executor.
    public func fold(episodes incoming: [EpisodeState], extras incomingExtras: [MediaIdentifier: TitleExtras]) -> Bool {
        guard let generation = runtimeFence.snapshot() else { return false }
        // What changed so far is read ahead of what is held, so a later state for the same key merges onto the
        // earlier one. Mutating a copy of `rows` instead would copy every row on the first change.
        var changedRows: [String: EpisodeRow] = [:]
        var changedExtras: [MediaIdentifier: StoredExtra] = [:]
        do {
            for state in incoming where state.series.mediaType == .tv {
                let key = Self.rowKey(state.series, state.season, state.episode)
                let held = changedRows[key] ?? rows[key]
                guard let candidate = try EpisodeRow(state: state, device: deviceID, known: held) else { continue }
                let merged = try held.map { try EpisodeRow.merge($0, candidate) } ?? candidate
                if held != merged { changedRows[key] = merged }
            }
            for (id, incoming) in incomingExtras {
                let held = changedExtras[id] ?? extras[id]
                let merged = StoredExtra(
                    dismissedAt: Self.later(held?.dismissedAt, incoming.dismissedAt),
                    episodesResetAt: Self.later(held?.episodesResetAt, incoming.episodesResetAt)
                )
                if held != merged { changedExtras[id] = merged }
            }
            guard !changedRows.isEmpty || !changedExtras.isEmpty else { return false }
            var put = try changedRows.map { ($0.key, try Self.encode($0.value)) }
            put += try changedExtras.map { (Self.extraKey($0.key), try Self.encode($0.value)) }
            guard try runtimeFence.commitReceived(generation, { try table.apply(put: put) }) != nil else { return false }
            for (key, row) in changedRows { setRow(key, row) }
            for (id, extra) in changedExtras {
                extras[id] = extra
                staleHistory.insert(id)
                noteCollectionChange(id)
            }
            contentRevision &+= 1
            lastError = nil
            return true
        } catch {
            lastError = "Couldn’t save synced episode state."
            return false
        }
    }
    // swiftlint:enable cyclomatic_complexity

    /// Cache already-authorized detail. This never fetches metadata, which keeps Kid policy at the catalog gate.
    @discardableResult
    public func note(_ detail: MediaDetail, authorizedGeneration: MutationGeneration? = nil) throws -> Bool {
        guard let generation = authorizedGeneration ?? runtimeFence.mutationSnapshot(for: detail.identifier),
              runtimeFence.isCurrent(generation, for: detail.identifier),
              detail.mediaType == .tv else { return false }
        let display = StoredDisplay(detail.asItem)
        let shape = SeriesShape(
            episodeCounts: Dictionary(detail.seasons.filter { $0.seasonNumber > 0 && $0.episodeCount > 0 }
                .map { ($0.seasonNumber, $0.episodeCount) }, uniquingKeysWith: { first, _ in first }),
            lastAired: detail.lastEpisodeToAir
        )
        guard displays[detail.identifier] != display || shapes[detail.identifier] != shape else { return true }
        let put = [(Self.displayKey(detail.identifier), try Self.encode(display)),
                   (Self.shapeKey(detail.identifier), try Self.encode(shape))]
        guard try runtimeFence.commitMutation(
            generation, for: detail.identifier, { try table.apply(put: put) }
        ) != nil else { return false }
        displays[detail.identifier] = display
        shapes[detail.identifier] = shape
        noteMetadataChange(detail.identifier)
        noteCollectionChange(detail.identifier)
        contentRevision &+= 1
        lastError = nil
        return true
    }

    /// Binds display/shape cache entries to the exact profile policy that admitted them. A policy-scope
    /// replacement removes every prior rich field atomically; approval-only revocations use `revokeMetadata`.
    public func authorizeMetadata(scope: PairedTitleMetadataResolver.Scope,
                                  revalidateRestricted: Bool = false) throws {
        guard let generation = runtimeFence.snapshot() else {
            throw MetadataAuthorizationError.staleAuthority
        }
        let replacingScope = metadataScope != scope.rawValue
            || permitsLibraryMetadataFallback != scope.permitsLibraryFallback
        guard replacingScope
                || (revalidateRestricted && !scope.permitsLibraryFallback) else {
            guard runtimeFence.isCurrent(generation) else { throw MetadataAuthorizationError.staleAuthority }
            return
        }
        let metadataIDs = Set(displays.keys).union(shapes.keys)
        let displayKeys = displays.keys.map(Self.displayKey)
        let shapeKeys = shapes.keys.map(Self.shapeKey)
        guard try runtimeFence.commitAuthorization(generation, replacingScope: replacingScope, {
            try table.apply(put: [
                (Self.metadataScopeKey, Data(scope.rawValue.utf8)),
                (Self.metadataFallbackKey, Data([scope.permitsLibraryFallback ? 1 : 0])),
            ],
                            delete: displayKeys + shapeKeys)
        }) != nil else { throw MetadataAuthorizationError.staleAuthority }
        displays.removeAll()
        shapes.removeAll()
        for id in metadataIDs {
            noteMetadataChange(id)
            noteCollectionChange(id)
        }
        metadataScope = scope.rawValue
        permitsLibraryMetadataFallback = scope.permitsLibraryFallback
        contentRevision &+= 1
    }

    /// Removes rich metadata only for titles whose exact approval was revoked. The session invalidates those title
    /// mutation generations synchronously before this actor hop, so an old queued note cannot reinsert the rows.
    public func revokeMetadata(for ids: Set<MediaIdentifier>) throws {
        guard !ids.isEmpty, let generation = runtimeFence.snapshot() else { return }
        let affected = ids.filter { displays[$0] != nil || shapes[$0] != nil }
        guard !affected.isEmpty else { return }
        let keys = affected.flatMap { [Self.displayKey($0), Self.shapeKey($0)] }
        guard try runtimeFence.commitAuthorization(generation, replacingScope: false, {
            try table.apply(put: [], delete: keys)
        }) != nil else { throw MetadataAuthorizationError.staleAuthority }
        for id in affected {
            displays.removeValue(forKey: id)
            shapes.removeValue(forKey: id)
            noteMetadataChange(id)
            noteCollectionChange(id)
        }
        contentRevision &+= 1
    }

    /// Save playback or a manual episode edit as one canonical wire row.
    @discardableResult
    public func record(series: MediaItem, season: Int, episode: Int, progress: Double,
                       seconds: Double? = nil, playing: Bool? = nil, at: Date? = nil,
                       expectedViewing: Int? = nil, restampsUnchanged: Bool = false,
                       authorizedGeneration: MutationGeneration? = nil,
                       emitActivity: Bool = false) throws -> Bool {
        try record(id: series.identifier, display: series, season: season, episode: episode, progress: progress,
                   seconds: seconds, playing: playing, at: at, expectedViewing: expectedViewing,
                   restampsUnchanged: restampsUnchanged, authorizedGeneration: authorizedGeneration,
                   emitActivity: emitActivity)
    }

    /// `record(series:…)` for a caller that may hold no display for the series (a deep-linked or remote-started
    /// play): the row is written and the cached display left as it is. `restampsUnchanged` writes an unchanged position
    /// again at the new time — a deliberate pause, so another device's guarded Resume runs from it.
    @discardableResult
    public func record(id seriesID: MediaIdentifier, display series: MediaItem?, season: Int, episode: Int,
                       progress: Double, seconds: Double? = nil, playing: Bool? = nil, at: Date? = nil,
                       expectedViewing: Int? = nil, restampsUnchanged: Bool = false,
                       authorizedGeneration: MutationGeneration? = nil,
                       emitActivity: Bool = false) throws -> Bool {
        guard let generation = authorizedGeneration ?? runtimeFence.mutationSnapshot(for: seriesID),
              runtimeFence.isCurrent(generation, for: seriesID), seriesID.mediaType == .tv,
              season >= 0, episode > 0 else { return false }
        let clamped = min(1, max(0, progress))
        let stamped = at ?? now()
        let key = Self.rowKey(seriesID, season, episode)
        let before = rows[key]
        guard expectedViewing == nil || (before?.progress.viewing ?? 0) == expectedViewing else { return false }
        let resetAt = TitleRow.milliseconds(extras[seriesID]?.episodesResetAt ?? .distantPast)
        let isSuppressedByReset = before.map { $0.progress.at.t <= resetAt } ?? false
        let liveWriteMustClearReset = at == nil && TitleRow.milliseconds(stamped) <= resetAt
        guard !(isSuppressedByReset || liveWriteMustClearReset) || at != nil || resetAt < Int64.max else {
            return false
        }
        let mutationStamp = (isSuppressedByReset || liveWriteMustClearReset) && at == nil
            ? max(stamped, TitleRow.date(resetAt + 1)) : stamped
        guard let after = EpisodeRow(
            title: seriesID, season: season, episode: episode, progress: clamped,
            seconds: seconds, playing: playing, at: mutationStamp, preservingNewer: at != nil,
            device: deviceID, known: before, reassertsUnchanged: isSuppressedByReset || restampsUnchanged
        ) else { return false }
        var puts = [(key, try Self.encode(after))]
        // Progress is valid in a restricted profile, but caller-supplied display fields are not policy evidence.
        // A retained view/player can still hold rich metadata after an approval change purged this cache. Only an
        // unrestricted scope may promote those fields; Kid metadata enters through `note(_:)` after authorization.
        let display = permitsLibraryMetadataFallback
            ? series.map { StoredDisplay($0, keepingBackdrop: displays[seriesID]) } : nil
        if let display {
            puts.append((Self.displayKey(seriesID), try Self.encode(display)))
        }
        let prior = before ?? Self.zeroRow(id: seriesID, season: season, episode: episode)
        // Only a save den-core can turn into a tracker command is journalled. It acts on an episode event only while
        // the row still holds that event's exact progress, and only for a watched or cleared value, so a part-way
        // playback save (one every 30 s) could never be delivered and would only pile up.
        let captured = try TrackerEvent.capture(before: .episode(prior), after: .episode(after), at: after.progress.at)
        let event = try captured.flatMap { try $0.pushes(current: $0.after).isEmpty ? nil : $0 }
        if let event {
            puts.append((Self.eventKey(event.id), try Self.encode(event)))
        }
        guard try runtimeFence.commitMutation(
            generation, for: seriesID, { try table.apply(put: puts) }
        ) != nil else { return false }
        setRow(key, after)
        if let event { events[event.id] = event }
        if let display {
            if displays[seriesID] != display { noteMetadataChange(seriesID) }
            displays[seriesID] = display
        }
        contentRevision &+= 1
        lastError = nil
        emitRecordActivityIfNeeded(event, emit: emitActivity)
        return true
    }

    private func emitRecordActivityIfNeeded(_ event: TrackerEvent?, emit: Bool) {
        if emit, let event { onLocalEpisodeActivity?([event]) }
    }

    /// The episodes a series-wide or season-wide mark touches: the aired regular episodes, as of the series'
    /// schedule — every whole-series or season Seen/Unseen on tvOS and iPhone/iPad takes its coordinates from here,
    /// so the same action on the same series writes the same rows on both.
    public func cascadeCoords(_ detail: MediaDetail, season: Int? = nil) -> [EpisodeCoord] {
        let aired = SeriesProgress.airedEpisodes(seasons: detail.seasons, lastAired: lastAired(detail))
        guard let season else { return aired }
        return aired.filter { $0.season == season }
    }

    /// The series' own watched flag after a mark cascade, for both apps: a watched mark leaves the series watched
    /// exactly when every aired episode now is (so the last unwatched season completes it), and any unwatch —
    /// an explicit "unseen" of a season or the series — clears it.
    public func cascadeTitleWatched(_ detail: MediaDetail, watched: Bool) -> Bool {
        guard watched else { return false }
        let coords = cascadeCoords(detail)
        return !coords.isEmpty && coords.allSatisfy {
            (effectiveRow(Self.rowKey(detail.identifier, $0.season, $0.episode))?.progress.value ?? 0)
                >= LibraryRecord.watchedThreshold
        }
    }

    /// Mark every aired episode. Already-complete series produce no new stamps or tracker intent.
    @discardableResult
    public func markSeriesWatched(_ detail: MediaDetail, at: Date? = nil,
                                  authorizedGeneration: MutationGeneration? = nil) throws -> Bool {
        guard let generation = authorizedGeneration ?? runtimeFence.mutationSnapshot(for: detail.identifier),
              runtimeFence.isCurrent(generation, for: detail.identifier), detail.mediaType == .tv else { return false }
        // In a restricted profile, retained caller metadata is not policy evidence. Authorized rich fields enter
        // through `note(_:)` at the resolver gate; this mutation only consumes the aired-episode coordinates.
        if permitsLibraryMetadataFallback {
            guard try note(detail, authorizedGeneration: generation) else { return false }
        }
        guard runtimeFence.isCurrent(generation, for: detail.identifier) else { return false }
        let coords = cascadeCoords(detail)
        let stamped = at ?? now()
        let mutation = try watchedMutation(id: detail.identifier, coords: coords, stamped: stamped,
                                           explicitDate: at != nil)
        guard !mutation.replacements.isEmpty else { return false }
        guard try runtimeFence.commitMutation(
            generation, for: detail.identifier, { try table.apply(put: mutation.puts) }
        ) != nil else { return false }
        for (key, row) in mutation.replacements { setRow(key, row) }
        for event in mutation.events { events[event.id] = event }
        contentRevision &+= 1
        lastError = nil
        if !mutation.events.isEmpty { onLocalEpisodeActivity?(mutation.events) }
        return true
    }

    /// Mark the aired episodes of one displayed season in a single local transaction and tracker batch.
    @discardableResult
    public func markSeasonWatched(_ detail: MediaDetail, season: Int, at: Date? = nil,
                                  authorizedGeneration: MutationGeneration? = nil) throws -> Bool {
        guard let generation = authorizedGeneration ?? runtimeFence.mutationSnapshot(for: detail.identifier),
              runtimeFence.isCurrent(generation, for: detail.identifier),
              detail.mediaType == .tv, season >= 0 else { return false }
        if permitsLibraryMetadataFallback {
            guard try note(detail, authorizedGeneration: generation) else { return false }
        }
        guard runtimeFence.isCurrent(generation, for: detail.identifier) else { return false }
        let coords = cascadeCoords(detail, season: season)
        let stamped = at ?? now()
        let mutation = try watchedMutation(id: detail.identifier, coords: coords, stamped: stamped,
                                           explicitDate: at != nil)
        guard !mutation.replacements.isEmpty else { return false }
        guard try runtimeFence.commitMutation(
            generation, for: detail.identifier, { try table.apply(put: mutation.puts) }
        ) != nil else { return false }
        for (key, row) in mutation.replacements { setRow(key, row) }
        for event in mutation.events { events[event.id] = event }
        contentRevision &+= 1
        lastError = nil
        if !mutation.events.isEmpty { onLocalEpisodeActivity?(mutation.events) }
        return true
    }

    private func watchedMutation(id: MediaIdentifier, coords: [EpisodeCoord], stamped: Date,
                                 explicitDate: Bool) throws -> EpisodeMutation {
        var mutation = EpisodeMutation()
        // As in `record`: a live mark lands after the series' episode reset, never at or before it, where the reset
        // would hide it. A row the reset hides is re-asserted even when its stored value is already watched.
        let resetAt = TitleRow.milliseconds(extras[id]?.episodesResetAt ?? .distantPast)
        let live = explicitDate || resetAt == Int64.max ? stamped : max(stamped, TitleRow.date(resetAt + 1))
        for coord in coords {
            let key = Self.rowKey(id, coord.season, coord.episode)
            if effectiveRow(key)?.progress.value ?? 0 >= LibraryRecord.watchedThreshold { continue }
            let before = rows[key]
            guard let after = EpisodeRow(
                title: id, season: coord.season, episode: coord.episode, progress: 1,
                at: live, preservingNewer: explicitDate, device: deviceID, known: before,
                reassertsUnchanged: before.map { $0.progress.at.t <= resetAt } ?? false
            ) else { continue }
            let prior = before ?? Self.zeroRow(id: id, season: coord.season, episode: coord.episode)
            if let event = try TrackerEvent.capture(before: .episode(prior), after: .episode(after), at: after.progress.at) {
                mutation.events.append(event)
                mutation.puts.append((Self.eventKey(event.id), try Self.encode(event)))
            }
            mutation.replacements.append((key, after))
            mutation.puts.append((key, try Self.encode(after)))
        }
        return mutation
    }

    /// Whole-series unwatch. Callers must confirm destructive intent in UI before invoking this method.
    /// Repeating it while no post-reset progress exists is deliberately a no-op.
    @discardableResult
    public func unwatchAll(_ id: MediaIdentifier, at: Date? = nil,
                           authorizedGeneration: MutationGeneration? = nil) throws -> Bool {
        guard let captured = try unwatchAllWithheld(id, at: at, authorizedGeneration: authorizedGeneration) else {
            return false
        }
        if !captured.isEmpty { onLocalEpisodeActivity?(captured) }
        return true
    }

    /// Durable half of `unwatchAll`, returning captured episode tracker events without publishing local activity yet.
    public func unwatchAllWithheld(_ id: MediaIdentifier, at: Date? = nil,
                                   authorizedGeneration: MutationGeneration? = nil) throws -> [TrackerEvent]? {
        guard let generation = authorizedGeneration ?? runtimeFence.mutationSnapshot(for: id),
              runtimeFence.isCurrent(generation, for: id), id.mediaType == .tv else { return nil }
        let active = effectiveRows(for: id)
        guard !active.isEmpty else { return nil }
        let stamped = at ?? now()
        var extra = extras[id] ?? StoredExtra()
        extra.episodesResetAt = Self.later(extra.episodesResetAt, stamped)
        var puts = [(Self.extraKey(id), try Self.encode(extra))]
        var replacements: [(String, EpisodeRow)] = []
        var captured: [TrackerEvent] = []
        for before in active {
            let key = Self.rowKey(before)
            guard let after = EpisodeRow(
                title: id, season: before.season, episode: before.episode, progress: 0,
                at: stamped, preservingNewer: at != nil, device: deviceID, known: before
            ) else { continue }
            if let event = try TrackerEvent.capture(before: .episode(before), after: .episode(after), at: after.progress.at) {
                captured.append(event)
                puts.append((Self.eventKey(event.id), try Self.encode(event)))
            }
            replacements.append((key, after))
            puts.append((key, try Self.encode(after)))
        }
        guard try runtimeFence.commitMutation(
            generation, for: id, { try table.apply(put: puts) }
        ) != nil else { return nil }
        for (key, row) in replacements { setRow(key, row) }
        for event in captured { events[event.id] = event }
        extras[id] = extra
        staleHistory.insert(id)
        noteCollectionChange(id)
        contentRevision &+= 1
        lastError = nil
        return captured
    }

    /// Clear one season without writing the whole-series reset tombstone used by `unwatchAll`.
    @discardableResult
    public func unwatchSeason(_ id: MediaIdentifier, season: Int, at: Date? = nil,
                              authorizedGeneration: MutationGeneration? = nil) throws -> Bool {
        guard let captured = try unwatchSeasonWithheld(
            id, season: season, at: at, authorizedGeneration: authorizedGeneration
        ) else {
            return false
        }
        if !captured.isEmpty { onLocalEpisodeActivity?(captured) }
        return true
    }

    /// Durable half of `unwatchSeason`, returning captured episode tracker events without publishing local activity yet.
    public func unwatchSeasonWithheld(_ id: MediaIdentifier, season: Int, at: Date? = nil,
                                      authorizedGeneration: MutationGeneration? = nil) throws -> [TrackerEvent]? {
        guard let generation = authorizedGeneration ?? runtimeFence.mutationSnapshot(for: id),
              runtimeFence.isCurrent(generation, for: id), id.mediaType == .tv, season >= 0 else { return nil }
        let active = effectiveRows(for: id).filter { $0.season == season && $0.progress.value > 0 }
        guard !active.isEmpty else { return nil }
        let stamped = at ?? now()
        var puts: [(String, Data)] = []
        var replacements: [(String, EpisodeRow)] = []
        var captured: [TrackerEvent] = []
        for before in active {
            let key = Self.rowKey(before)
            guard let after = EpisodeRow(
                title: id, season: before.season, episode: before.episode, progress: 0,
                at: stamped, preservingNewer: at != nil, device: deviceID, known: before
            ) else { continue }
            if let event = try TrackerEvent.capture(before: .episode(before), after: .episode(after), at: after.progress.at) {
                captured.append(event)
                puts.append((Self.eventKey(event.id), try Self.encode(event)))
            }
            replacements.append((key, after))
            puts.append((key, try Self.encode(after)))
        }
        guard !replacements.isEmpty,
              try runtimeFence.commitMutation(
                  generation, for: id, { try table.apply(put: puts) }
              ) != nil else { return nil }
        for (key, row) in replacements { setRow(key, row) }
        for event in captured { events[event.id] = event }
        contentRevision &+= 1
        lastError = nil
        return captured
    }

    /// Mark exact episodes watched or unwatched in one transaction, with the cached display when one is given.
    /// Returns the tracker events the change captured — empty when it changed nothing — or nil when refused.
    /// A live mark lands after the series' episode reset, as `markSeriesWatched` does (`watchedMutation`).
    public func setEpisodes(_ id: MediaIdentifier, coords: [EpisodeCoord], watched: Bool, display: MediaItem? = nil,
                            at: Date? = nil,
                            authorizedGeneration: MutationGeneration? = nil,
                            emitActivity: Bool = true) throws -> [TrackerEvent]? {
        guard let generation = authorizedGeneration ?? runtimeFence.mutationSnapshot(for: id),
              runtimeFence.isCurrent(generation, for: id), id.mediaType == .tv else { return nil }
        var seen = Set<EpisodeCoord>()
        let unique = coords.filter { $0.season >= 0 && $0.episode > 0 && seen.insert($0).inserted }
        let stamped = at ?? now()
        var mutation = watched
            ? try watchedMutation(id: id, coords: unique, stamped: stamped, explicitDate: at != nil)
            : try unwatchedMutation(id: id, coords: unique, stamped: stamped, explicitDate: at != nil)
        let stored = permitsLibraryMetadataFallback
            ? display.map { StoredDisplay($0, keepingBackdrop: displays[id]) } : nil
        let newDisplay = stored.flatMap { displays[id] == $0 ? nil : $0 }
        guard !mutation.replacements.isEmpty || newDisplay != nil else { return [] }
        if let newDisplay { mutation.puts.append((Self.displayKey(id), try Self.encode(newDisplay))) }
        guard try runtimeFence.commitMutation(
            generation, for: id, { try table.apply(put: mutation.puts) }
        ) != nil else { return nil }
        for (key, row) in mutation.replacements { setRow(key, row) }
        for event in mutation.events { events[event.id] = event }
        if let newDisplay {
            displays[id] = newDisplay
            noteMetadataChange(id)
            noteCollectionChange(id)
        }
        contentRevision &+= 1
        lastError = nil
        if emitActivity, !mutation.events.isEmpty { onLocalEpisodeActivity?(mutation.events) }
        return mutation.events
    }

    private func unwatchedMutation(id: MediaIdentifier, coords: [EpisodeCoord], stamped: Date,
                                   explicitDate: Bool) throws -> EpisodeMutation {
        var mutation = EpisodeMutation()
        for coord in coords {
            let key = Self.rowKey(id, coord.season, coord.episode)
            guard let before = effectiveRow(key), let after = EpisodeRow(
                title: id, season: coord.season, episode: coord.episode, progress: 0,
                at: stamped, preservingNewer: explicitDate, device: deviceID, known: before
            ) else { continue }
            if let event = try TrackerEvent.capture(before: .episode(before), after: .episode(after), at: after.progress.at) {
                mutation.events.append(event)
                mutation.puts.append((Self.eventKey(event.id), try Self.encode(event)))
            }
            mutation.replacements.append((key, after))
            mutation.puts.append((key, try Self.encode(after)))
        }
        return mutation
    }

    /// Episodes a tracker reports watched: a bare watched bit, stamped at the Unix epoch because it carries no time,
    /// so any row with a time of its own outranks it. Written only where the episode has no row and its series no
    /// reset — the bit cannot prove it came after either — and with no tracker event, since it came from one.
    @discardableResult
    public func noteWatchedFromTracker(_ pulled: [(series: MediaIdentifier, coord: EpisodeCoord)]) throws -> Bool {
        guard let generation = runtimeFence.snapshot() else { return false }
        var changed: [String: EpisodeRow] = [:]
        for (series, coord) in pulled where series.mediaType == .tv && coord.season >= 0 && coord.episode > 0 {
            let key = Self.rowKey(series, coord.season, coord.episode)
            guard extras[series]?.episodesResetAt == nil, rows[key] == nil, changed[key] == nil else { continue }
            changed[key] = EpisodeRow(
                schema: TitleRow.currentSchema, title: WireTitle(type: series.mediaType, id: series.id.rawValue),
                season: coord.season, episode: coord.episode,
                progress: WireProgress(value: 1, at: WireStamp(t: 0, c: 0, d: deviceID), viewing: 0)
            )
        }
        guard !changed.isEmpty else { return false }
        let put = try changed.map { ($0.key, try Self.encode($0.value)) }
        guard try runtimeFence.commit(generation, { try table.apply(put: put) }) != nil else { return false }
        for (key, row) in changed { setRow(key, row) }
        contentRevision &+= 1
        lastError = nil
        return true
    }

    /// Cache a series' display alone — a name found for one that arrived without — leaving its shape as it is.
    @discardableResult
    public func noteDisplay(_ item: MediaItem) throws -> Bool {
        let id = item.identifier
        guard permitsLibraryMetadataFallback, let generation = runtimeFence.mutationSnapshot(for: id) else {
            return false
        }
        let display = StoredDisplay(item, keepingBackdrop: displays[id])
        guard displays[id] != display else { return true }
        let put = [(Self.displayKey(id), try Self.encode(display))]
        guard try runtimeFence.commitMutation(generation, for: id, { try table.apply(put: put) }) != nil else {
            return false
        }
        displays[id] = display
        noteMetadataChange(id)
        noteCollectionChange(id)
        contentRevision &+= 1
        return true
    }

    /// Each named series' record, as stored; a series this store holds nothing for is left out.
    public func seriesRecords(for ids: some Sequence<MediaIdentifier>) -> [MediaIdentifier: SeriesRecord] {
        guard runtimeFence.snapshot() != nil else { return [:] }
        var records: [MediaIdentifier: SeriesRecord] = [:]
        for id in ids {
            let held = (rowKeys[id] ?? []).compactMap { rows[$0] }
            guard !held.isEmpty || extras[id] != nil || displays[id] != nil || shapes[id] != nil else { continue }
            records[id] = SeriesRecord(rows: held, dismissedAt: extras[id]?.dismissedAt,
                                       episodesResetAt: extras[id]?.episodesResetAt,
                                       display: displays[id]?.item(id), shape: shapes[id])
        }
        return records
    }

    /// Every series' record as read at open, once, when the store was opened with `keepsOpenedRecords`: what a
    /// client builds its first read view from on the thread that opened the store, before handing both over.
    public nonisolated func takeOpenedRecords() -> [MediaIdentifier: SeriesRecord]? {
        opened.withLock { held in
            defer { held = nil }
            return held
        }
    }

    /// The series' rows, extra and event ids before a two-store action.
    public func checkpoint(_ id: MediaIdentifier) -> SeriesCheckpoint {
        let held = (rowKeys[id] ?? []).reduce(into: [String: EpisodeRow]()) { $0[$1] = rows[$1] }
        return SeriesCheckpoint(id: id, rows: held, extra: extras[id], eventIDs: Set(events.keys))
    }

    /// What the action left since `checkpoint`.
    public func receipt(since checkpoint: SeriesCheckpoint) -> SeriesReceipt {
        let keys = Set(checkpoint.rows.keys).union(rowKeys[checkpoint.id] ?? [])
        let after = keys.reduce(into: [String: EpisodeRow]()) { $0[$1] = rows[$1] }
        return SeriesReceipt(before: checkpoint, rows: after, extra: extras[checkpoint.id],
                             events: Set(events.keys).subtracting(checkpoint.eventIDs))
    }

    /// Put back what the refused action wrote, in one transaction: only rows, the extra and events still exactly as
    /// it left them, so a newer change made since is kept.
    @discardableResult
    // swiftlint:disable:next cyclomatic_complexity
    public func restore(_ receipt: SeriesReceipt) throws -> Bool {
        guard let generation = runtimeFence.snapshot() else { return false }
        let id = receipt.before.id
        var put: [(String, Data)] = []
        var delete: [String] = []
        var restoredRows: [(String, EpisodeRow?)] = []
        for (key, after) in receipt.rows where rows[key] == after && receipt.before.rows[key] != after {
            if let before = receipt.before.rows[key] { put.append((key, try Self.encode(before))) } else { delete.append(key) }
            restoredRows.append((key, receipt.before.rows[key]))
        }
        let restoresExtra = extras[id] == receipt.extra && receipt.before.extra != receipt.extra
        if restoresExtra {
            if let before = receipt.before.extra { put.append((Self.extraKey(id), try Self.encode(before))) } else {
                delete.append(Self.extraKey(id))
            }
        }
        let dropped = receipt.events.filter { events[$0] != nil }
        delete += dropped.map(Self.eventKey)
        guard !put.isEmpty || !delete.isEmpty else { return true }
        guard try runtimeFence.commit(generation, { try table.apply(put: put, delete: delete) }) != nil else {
            return false
        }
        for (key, row) in restoredRows {
            if let row { setRow(key, row) } else { removeRow(key) }
        }
        if restoresExtra {
            extras[id] = receipt.before.extra
            staleHistory.insert(id)
            noteCollectionChange(id)
        }
        for event in dropped { events[event] = nil }
        contentRevision &+= 1
        return true
    }

    @discardableResult
    public func dismissFromContinueWatching(_ id: MediaIdentifier, at: Date? = nil,
                                            authorizedGeneration: MutationGeneration? = nil) throws -> Bool {
        guard let generation = authorizedGeneration ?? runtimeFence.mutationSnapshot(for: id),
              runtimeFence.isCurrent(generation, for: id) else { return false }
        let stamped = at ?? now()
        var extra = extras[id] ?? StoredExtra()
        guard stamped > (extra.dismissedAt ?? .distantPast) else { return false }
        extra.dismissedAt = stamped
        let put = [(Self.extraKey(id), try Self.encode(extra))]
        guard try runtimeFence.commitMutation(
            generation, for: id, { try table.apply(put: put) }
        ) != nil else { return false }
        extras[id] = extra
        noteCollectionChange(id)
        contentRevision &+= 1
        return true
    }

    public func selections(for id: MediaIdentifier) -> [EpisodeSelection] {
        guard runtimeFence.snapshot() != nil else { return [] }
        let coords: [EpisodeCoord]
        if let shape = shapes[id] {
            let aired = SeriesProgress.airedEpisodes(seasons: shape.seasons, lastAired: lastAired(id, shape))
            let synced = projectedRows(for: id)
                .map { EpisodeCoord(season: $0.season, episode: $0.episode) }
            coords = Set(aired + synced).sorted(by: Self.coordOrder)
        } else {
            // Wire rows carry exact coordinates but no TMDB layout. A restricted/offline profile may safely expose
            // only those known rows; it must not guess a next episode or expand an unaired season.
            coords = projectedRows(for: id).map { EpisodeCoord(season: $0.season, episode: $0.episode) }
                .sorted(by: Self.coordOrder)
        }
        return coords.map { coord in
            playbackSelection(for: id, coord: coord)
        }
    }

    /// Exact O(1) playback identity lookup. It deliberately reads the raw row that `record` will mutate, including
    /// a progress-zero or reset-suppressed row; presentation selections continue to use effective rows. Sharing the
    /// same viewing base prevents an unwatched episode from initializing playback at viewing zero while its atomic
    /// mutation fence correctly sees a later raw viewing.
    public func playbackReceipt(for id: MediaIdentifier, coord: EpisodeCoord) -> PlaybackReceipt? {
        guard runtimeFence.snapshot() != nil else { return nil }
        let key = Self.rowKey(id, coord.season, coord.episode)
        guard let row = rows[key] else { return nil }
        let resetAt = TitleRow.milliseconds(extras[id]?.episodesResetAt ?? .distantPast)
        return PlaybackReceipt(
            progress: row.progress.value, seconds: row.progress.seconds,
            playing: row.progress.playing, viewing: row.progress.viewing,
            updatedAt: TitleRow.date(row.progress.at.t), isSuppressedByReset: row.progress.at.t <= resetAt
        )
    }

    private func playbackSelection(for id: MediaIdentifier, coord: EpisodeCoord) -> EpisodeSelection {
        let row = effectiveRow(Self.rowKey(id, coord.season, coord.episode))
        return EpisodeSelection(
            coord: coord, progress: row?.progress.value ?? 0, seconds: row?.progress.seconds,
            playing: row?.progress.playing, viewing: row?.progress.viewing ?? 0,
            updatedAt: row.map { TitleRow.date($0.progress.at.t) }
        )
    }

    /// Series received through episode sync that still need an authorized metadata hydration on this device.
    public func missingMetadataSeries() -> [MediaIdentifier] {
        guard runtimeFence.snapshot() != nil else { return [] }
        let ids = Set(rows.values.map { MediaIdentifier($0.title.id, $0.title.type) }).filter { id in
            effectiveRows(for: id).contains { $0.progress.value > 0 }
        }
        return ids.filter { id in
            guard displays[id] != nil, let shape = shapes[id] else { return true }
            let aired = Set(SeriesProgress.airedEpisodes(seasons: shape.seasons, lastAired: lastAired(id, shape)))
            return effectiveRows(for: id).contains {
                $0.progress.value > 0 && !aired.contains(EpisodeCoord(season: $0.season, episode: $0.episode))
            }
        }.sorted { lhs, rhs in
            let left = effectiveRows(for: lhs).map { TitleRow.date($0.progress.at.t) }.max() ?? .distantPast
            let right = effectiveRows(for: rhs).map { TitleRow.date($0.progress.at.t) }.max() ?? .distantPast
            return left != right ? left > right : Self.idOrder(lhs, rhs)
        }
    }

    public func seriesState(for id: MediaIdentifier) -> SeriesWatchState? {
        guard runtimeFence.snapshot() != nil, let shape = shapes[id], !shape.seasons.isEmpty else { return nil }
        let effective = projectedRows(for: id)
        let watched = Set(effective
            .filter { $0.progress.value >= LibraryRecord.watchedThreshold }
            .map { EpisodeCoord(season: $0.season, episode: $0.episode) })
        let aired = SeriesProgress.airedEpisodes(seasons: shape.seasons, lastAired: lastAired(id, shape))
        let exact = effective.filter { $0.season > 0 }
            .map { EpisodeCoord(season: $0.season, episode: $0.episode) }
        let universe = Set(aired + exact).sorted(by: Self.coordOrder)
        return SeriesWatchState(watchedCount: universe.filter { watched.contains($0) }.count,
                                totalCount: universe.count,
                                nextUp: universe.first { !watched.contains($0) })
    }

    /// The episode that plays after `current`: the shared policy's `episode_after` (den-core, as the TV asks it) over
    /// the authorized TMDB shape, and only once it has aired. Fail-closed: it never promotes a synced row beyond the
    /// shape into an "aired" episode, so it cannot warm or advance into an unreleased coordinate, and with no shape
    /// it guesses nothing.
    public func nextAiredEpisode(after current: EpisodeCoord, for id: MediaIdentifier) -> EpisodeCoord? {
        guard runtimeFence.snapshot() != nil, let shape = shapes[id], !shape.seasons.isEmpty else { return nil }
        let next = SeriesProgress.episode(after: current, in: shape.seasons, lastAired: lastAired(id, shape))
        return next.aired ? next.episode : nil
    }

    /// What auto-advance and Next play after `current`: `nextAiredEpisode` once the TMDB shape is here. Without one
    /// (an offline or restricted profile, or a shape not yet hydrated) it is the next regular episode this library
    /// already holds a row for: a known episode rather than a guess, so a missing shape doesn't read as a finale.
    public func nextEpisode(after current: EpisodeCoord, for id: MediaIdentifier) -> EpisodeCoord? {
        guard runtimeFence.snapshot() != nil else { return nil }
        if let shape = shapes[id], !shape.seasons.isEmpty { return nextAiredEpisode(after: current, for: id) }
        guard current.season > 0 else { return nil }
        let known = selections(for: id).map(\.coord).filter { $0.season > 0 }
        guard let index = known.firstIndex(of: current), known.indices.contains(index + 1) else { return nil }
        return known[index + 1]
    }

    /// The series with an episode in progress or seen, after any whole-series reset — what a poster counts as being
    /// watched (`TitleStanding.of`). `among` limits the answer to those series; nil asks about every series.
    public func markedSeries(among ids: [MediaIdentifier]? = nil) -> Set<MediaIdentifier> {
        guard runtimeFence.snapshot() != nil else { return [] }
        return Set((ids ?? Array(rowKeys.keys)).filter { !effectiveRows(for: $0).isEmpty })
    }

    /// Web's second poster line for series whose synced episode store already knows the season layout, as counts.
    /// Specials and empty future seasons do not count; a series with no regular season known is left out ("Series").
    public func posterSeriesSizes(for ids: [MediaIdentifier]) -> [MediaIdentifier: PosterSeriesSize] {
        guard runtimeFence.snapshot() != nil else { return [:] }
        var sizes: [MediaIdentifier: PosterSeriesSize] = [:]
        for id in ids where id.mediaType == .tv {
            let regular = (shapes[id]?.seasons ?? []).filter { $0.seasonNumber > 0 && $0.episodeCount > 0 }
            if regular.count > 1 {
                sizes[id] = .seasons(regular.count)
            } else if let season = regular.first {
                sizes[id] = .episodes(season.episodeCount)
            }
        }
        return sizes
    }

    /// den-atlas's release dates for the followed series, as of `now`. Returns whether any series' schedule changed;
    /// each one that did is marked changed for the incremental Continue Watching projection.
    @discardableResult
    public func noteAiring(_ airing: [TMDBID: SeriesAiring], now: Date, timeZone: TimeZone = .current,
                           authority: EpisodeAiringCommitAuthority.Token? = nil) -> Bool {
        let next = ContinueWatching.Schedule.of(airing, now: now, timeZone: timeZone)
        let changed = Set(next.keys).union(schedules.keys).filter { next[$0] != schedules[$0] }
        guard !changed.isEmpty else { return false }
        let commit = {
            self.schedules = next
            for id in changed { self.noteCollectionChange(id) }
            return true
        }
        guard let authority else { return commit() }
        return authority.authority.withCurrent(authority, perform: commit) ?? false
    }

    /// Seeds cached release schedules from disk when this store has none yet, so the first Continue Watching
    /// projection keeps caught-up weekly series instead of dropping them until den-atlas answers.
    @discardableResult
    public func noteAiringIfEmpty(_ airing: [TMDBID: SeriesAiring], now: Date,
                                  timeZone: TimeZone = .current) -> Bool {
        guard schedules.isEmpty, !airing.isEmpty else { return false }
        return noteAiring(airing, now: now, timeZone: timeZone)
    }

    /// den-atlas's release dates for one series, as of `now`, leaving every other series' as they are: what a title
    /// page commits from the answer it fetched for its own episode list, so the episodes that list shows as out are
    /// the ones this store counts as aired — without waiting for the next new-episode pass over every followed series.
    /// Returns whether the series' schedule changed.
    @discardableResult
    public func noteAiring(_ airing: SeriesAiring, for series: TMDBID, now: Date, timeZone: TimeZone = .current,
                           authority: EpisodeAiringCommitAuthority.Token? = nil) -> Bool {
        let id = MediaIdentifier(series.rawValue, .tv)
        let next = ContinueWatching.Schedule.of(airing, now: now, timeZone: timeZone)
        guard schedules[id] != next else { return false }
        let commit = {
            self.schedules[id] = next
            self.noteCollectionChange(id)
            return true
        }
        guard let authority else { return commit() }
        return authority.authority.withCurrent(authority, perform: commit) ?? false
    }

    /// The series on Continue Watching, in the row's order (`EpisodeContinueRow.assemble`, `ContinueWatching.row`).
    public func continueWatching(library: [LibraryRecord]) -> [ContinueEntry] {
        guard runtimeFence.snapshot() != nil else { return [] }
        let records = Dictionary(uniqueKeysWithValues: library.map { ($0.id, $0) })
        return continueWatching(records: records)
    }

    private func continueWatching(records: [MediaIdentifier: LibraryRecord]) -> [ContinueEntry] {
        EpisodeContinueRow.assemble(rowKeys.keys.compactMap { continueCandidate(for: $0, records: records) },
                                    titleContinueWatching: [], titleDismissals: [:]).entries
    }

    /// Every started series' Continue Watching candidate, for `EpisodeContinueRow.assemble`.
    public func continueCandidates(library: [LibraryRecord]) -> [EpisodeContinueCandidate] {
        guard runtimeFence.snapshot() != nil else { return [] }
        let records = Dictionary(library.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        return rowKeys.keys.compactMap { continueCandidate(for: $0, records: records) }
    }

    /// What following a series rests on (`FollowedSeries.from`): the row's series entries; the series off it because
    /// they are watched up to their newest episode (`ContinueDecision.isCaughtUpDrop`); and those taken off it since
    /// last watched (`dismissedAt` at or after the latest mark, as den-core weighs it). nil while this store is not
    /// running: its row is then empty for want of an answer, not because no series is on it.
    public func followStanding(library: [LibraryRecord]) -> FollowStanding? {
        guard runtimeFence.snapshot() != nil else { return nil }
        let records = Dictionary(uniqueKeysWithValues: library.map { ($0.id, $0) })
        // Asks den-core about every series with a row, so each one's answer below is this pass's.
        let continuing = continueWatching(records: records).filter { $0.id.mediaType == .tv }
        var caughtUp = Set<MediaIdentifier>()
        var caughtUpItems: [MediaItem] = []
        for id in rowKeys.keys where id.mediaType == .tv && !effectiveRows(for: id).isEmpty {
            guard continueDecisions[id]?.decision.isCaughtUpDrop == true else { continue }
            caughtUp.insert(id)
            if let item = records[id]?.displayItem ?? displayItem(id, fallback: records[id]) {
                caughtUpItems.append(item)
            }
        }
        caughtUpItems.sort { Self.idOrder($0.identifier, $1.identifier) }
        var dismissed = Set<MediaIdentifier>()
        for (id, extra) in extras where id.mediaType == .tv {
            guard let at = extra.dismissedAt else { continue }
            let latest = effectiveRows(for: id).map { TitleRow.date($0.progress.at.t) }.max() ?? .distantPast
            if at >= latest { dismissed.insert(id) }
        }
        let revisionIDs = Set(library.lazy.map(\.id)).union(rowKeys.keys).filter { $0.mediaType == .tv }
        let collectionRevisions = Dictionary(uniqueKeysWithValues: revisionIDs.map {
            ($0, collectionRevisionBySeries[$0, default: 0])
        })
        return FollowStanding(
            continuing: continuing, caughtUp: caughtUp, caughtUpItems: caughtUpItems,
            dismissed: dismissed,
            collectionRevisions: collectionRevisions
        )
    }

    /// `followStanding`'s answer.
    public struct FollowStanding: Sendable {
        public let continuing: [ContinueEntry]
        public let caughtUp: Set<MediaIdentifier>
        /// Episode metadata for caught-up series that may have no title-library row on this device. Consumers still
        /// apply their exact title presentation authority before publishing or acting on these items.
        public let caughtUpItems: [MediaItem]
        public let dismissed: Set<MediaIdentifier>
        /// O(1) per-series Continue/follow authorities captured in the same actor turn as this standing snapshot.
        public let collectionRevisions: [MediaIdentifier: Int]
    }

    /// One series' entry on the Continue Watching row — the one the row shows for it — or nil when it has none.
    /// A title page plays this rather than the row's newest entry, which belongs to whichever series moved last.
    public func continueEntry(for id: MediaIdentifier, library: [LibraryRecord]) -> ContinueEntry? {
        guard runtimeFence.snapshot() != nil else { return nil }
        let records = Dictionary(uniqueKeysWithValues: library.map { ($0.id, $0) })
        guard let candidate = continueCandidate(for: id, records: records) else { return nil }
        return EpisodeContinueRow.assemble([candidate], titleContinueWatching: [], titleDismissals: [:]).entries.first
    }

    /// Each series' Continue Watching candidate for several series in one actor turn, indexing `library` once: what a
    /// projection that keeps its candidates asks again for the series a write changed.
    public func continueCandidates(for ids: Set<MediaIdentifier>, library: [LibraryRecord]) -> [EpisodeContinueCandidate] {
        guard runtimeFence.snapshot() != nil else { return [] }
        let records = Dictionary(library.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        return ids.compactMap { continueCandidate(for: $0, records: records) }
    }

    private func continueCandidate(
        for id: MediaIdentifier, records: [MediaIdentifier: LibraryRecord]
    ) -> EpisodeContinueCandidate? {
        let active = effectiveRows(for: id)
        guard !active.isEmpty else { return nil }
        // A row stamped at the epoch is a watched bit with no time of its own (a tracker pull, a timeless record). It
        // is never the mark or the last finish: the policy weighs the furthest one by position, as `flag`.
        let timed = active.filter { $0.progress.at.t != 0 }
        let flag = active.filter { $0.progress.at.t == 0 && $0.progress.value >= LibraryRecord.watchedThreshold }
            .max { ($0.season, $0.episode) < ($1.season, $1.episode) }
        let latest = timed.max { Self.rowOrder($0, $1) }
        let finished = timed.filter { $0.progress.value >= LibraryRecord.watchedThreshold }
            .max { ($0.progress.at.t, $0.season, $0.episode) < ($1.progress.at.t, $1.season, $1.episode) }
        let mark = latest.map { row in
            ContinueWatching.Input.Mark(coord: EpisodeCoord(season: row.season, episode: row.episode),
                                        fraction: row.progress.value,
                                        at: TitleRow.date(row.progress.at.t), viewing: row.progress.viewing)
        }
        let shape = shapes[id]
        let input = ContinueWatching.Input(
            mark: mark,
            finished: finished.map { EpisodeCoord(season: $0.season, episode: $0.episode) },
            finishedAt: finished.map { TitleRow.date($0.progress.at.t) },
            flag: flag.map { EpisodeCoord(season: $0.season, episode: $0.episode) },
            seasons: shape?.seasons ?? [], lastAired: shape.flatMap { lastAired(id, $0) },
            dismissedAt: extras[id]?.dismissedAt,
            titleWatched: records[id]?.status.value == .watched,
            schedule: schedules[id]
        )
        // The row places the series by this answer (`ContinueWatching.row`); following a series (`followStanding`) reads
        // it too.
        let decision = continueDecision(id, input)
        guard let item = displayItem(id, fallback: records[id]) else { return nil }
        var seconds: [EpisodeCoord: Double] = [:]
        for row in active {
            if let position = row.progress.seconds { seconds[EpisodeCoord(season: row.season, episode: row.episode)] = position }
        }
        return EpisodeContinueCandidate(
            row: ContinueWatching.RowSeries(id: id, input: input, decision: decision,
                                            progressAt: records[id]?.progress.at, addedAt: records[id]?.addedAt),
            series: item, updatedAt: latest.map { TitleRow.date($0.progress.at.t) } ?? .distantPast,
            seconds: seconds
        )
    }

    /// One history row per series. A title-level watched row and episode-level history never duplicate it.
    public func history(library: [LibraryRecord]) -> [HistoryEntry] {
        guard runtimeFence.snapshot() != nil else { return [] }
        let records = Dictionary(library.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Only the series whose rows or reset changed since the last read are read again: through the index, or —
        // on the first read, when every series is stale — in one pass over the rows, which skips a lookup per row.
        var seenBy: [MediaIdentifier: [EpisodeCoord: Date?]] = [:]
        var active: Set<MediaIdentifier> = []
        func take(_ row: EpisodeRow, of id: MediaIdentifier) {
            guard row.progress.value > 0,
                  row.progress.at.t > TitleRow.milliseconds(extras[id]?.episodesResetAt ?? .distantPast) else { return }
            active.insert(id)
            guard row.progress.value >= LibraryRecord.watchedThreshold else { return }
            seenBy[id, default: [:]].noteSeen(EpisodeCoord(season: row.season, episode: row.episode),
                                              at: TitleRow.date(row.progress.at.t))
        }
        if staleHistory.count == rowKeys.count {
            for row in rows.values { take(row, of: MediaIdentifier(row.title.id, row.title.type)) }
        } else {
            for id in staleHistory {
                for key in rowKeys[id] ?? [] { if let row = rows[key] { take(row, of: id) } }
            }
        }
        for id in staleHistory {
            watchedIndex.replace(id, seen: seenBy[id] ?? [:])
            if active.contains(id) { withEpisodes.insert(id) } else { withEpisodes.remove(id) }
        }
        staleHistory.removeAll()
        return watchedIndex.entries(
            library: library,
            display: { self.displayItem($0, fallback: records[$0], hasEpisodes: self.withEpisodes.contains($0)) },
            layout: { id in
                self.shapes[id].map { WatchedIndex.Layout(seasons: $0.seasons, lastAired: self.lastAired(id, $0)) }
            }
        )
    }

    private func setRow(_ key: String, _ row: EpisodeRow) {
        rows[key] = row
        let id = MediaIdentifier(row.title.id, row.title.type)
        rowKeys[id, default: []].insert(key)
        staleHistory.insert(id)
        noteCollectionChange(id)
        if states != nil { states?[key] = EpisodeState(row: row) }
        stateList = nil
    }

    private func removeRow(_ key: String) {
        guard let row = rows.removeValue(forKey: key) else { return }
        let id = MediaIdentifier(row.title.id, row.title.type)
        rowKeys[id]?.remove(key)
        if rowKeys[id]?.isEmpty == true { rowKeys[id] = nil }
        staleHistory.insert(id)
        noteCollectionChange(id)
        states?[key] = nil
        stateList = nil
    }

    private func noteCollectionChange(_ id: MediaIdentifier) {
        collectionRevisionBySeries[id, default: 0] &+= 1
    }

    private func noteMetadataChange(_ id: MediaIdentifier) {
        metadataRevisionBySeries[id, default: 0] &+= 1
    }

    /// The newest episode of a series out as of its schedule's day: the stored TMDB shape's last aired, moved
    /// forward by den-atlas's dates (`Schedule.airedThrough`). Every "has it aired" read of this store goes through
    /// here, so the episode list, its progress counts and Continue Watching agree about which episodes are out.
    private func lastAired(_ id: MediaIdentifier, _ shape: SeriesShape) -> EpisodeCoord? {
        schedules[id]?.airedThrough(shape.lastAired) ?? shape.lastAired
    }

    private func lastAired(_ detail: MediaDetail) -> EpisodeCoord? {
        schedules[detail.identifier]?.airedThrough(detail.lastEpisodeToAir) ?? detail.lastEpisodeToAir
    }

    private func continueDecision(_ id: MediaIdentifier, _ input: ContinueWatching.Input) -> ContinueDecision {
        if let known = continueDecisions[id],
           ContinueWatching.stillAnswers(known.decision, asked: known.input, for: input) { return known.decision }
        switch ContinueWatching.answer(input) {
        case .success(let decision):
            continueDecisions[id] = (input, decision)
            return decision
        case .refused:
            return continueDecisions[id]?.decision
                ?? .none(code: "refused", reason: "the policy could not answer")
        }
    }

    private func effectiveRows(for id: MediaIdentifier) -> [EpisodeRow] {
        projectedRows(for: id).filter { $0.progress.value > 0 }
    }

    private func projectedRows(for id: MediaIdentifier) -> [EpisodeRow] {
        let resetAt = TitleRow.milliseconds(extras[id]?.episodesResetAt ?? .distantPast)
        return (rowKeys[id] ?? []).compactMap { rows[$0] }.filter { $0.progress.at.t > resetAt }
    }

    private func effectiveRow(_ key: String) -> EpisodeRow? {
        guard let row = rows[key] else { return nil }
        let id = MediaIdentifier(row.title.id, row.title.type)
        guard row.progress.value > 0,
              row.progress.at.t > TitleRow.milliseconds(extras[id]?.episodesResetAt ?? .distantPast) else { return nil }
        return row
    }

    /// `hasEpisodes` is whether the series has any episode with progress, when the caller already knows.
    private func displayItem(_ id: MediaIdentifier, fallback: LibraryRecord?, hasEpisodes: Bool? = nil) -> MediaItem? {
        if let display = displays[id] { return display.item(id) }
        if permitsLibraryMetadataFallback, let fallback, !fallback.title.isEmpty { return fallback.displayItem }
        guard id.mediaType == .tv, hasEpisodes ?? !effectiveRows(for: id).isEmpty else { return nil }
        return MediaItem(identifier: id, title: "TV #\(id.id.rawValue)", overview: "", posterPath: nil,
                         backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    private static func load(from table: KeyValueTable) throws -> LoadedState {
        var loaded = LoadedState()
        let decoder = JSONDecoder()
        for (key, data) in try table.readAll() {
            if key.hasPrefix("row:"), let value = try? decoder.decode(EpisodeRow.self, from: data) {
                loaded.rows[key] = value
            } else if key.hasPrefix("extra:"), let id = Self.id(from: key.dropFirst(6)),
                      let value = try? decoder.decode(StoredExtra.self, from: data) {
                loaded.extras[id] = value
            } else if key.hasPrefix("display:"), let id = Self.id(from: key.dropFirst(8)),
                      let value = try? decoder.decode(StoredDisplay.self, from: data) {
                loaded.displays[id] = value
            } else if key.hasPrefix("shape:"), let id = Self.id(from: key.dropFirst(6)),
                      let value = try? decoder.decode(SeriesShape.self, from: data) {
                loaded.shapes[id] = value
            } else if key.hasPrefix("event:"), let value = try? decoder.decode(TrackerEvent.self, from: data) {
                loaded.events[value.id] = value
            } else if key == Self.metadataScopeKey, let value = String(data: data, encoding: .utf8), !value.isEmpty {
                loaded.metadataScope = value
            } else if key == Self.metadataFallbackKey {
                loaded.permitsLibraryMetadataFallback = data == Data([1])
            } else if key == Self.inertEventsPrunedKey {
                loaded.inertEventsPruned = true
            }
        }
        return loaded
    }

    /// Deletes, once per store, the journalled events no tracker command can come from: the part-way playback saves
    /// `record` journalled before it stopped. The marker spares later opens asking den-core about every event again; a
    /// store this build opens empty gets it at once, since every event it journals from then on is deliverable. A
    /// failed write leaves the events as they were, to be pruned on a later open.
    private static func pruneInertEvents(_ loaded: inout LoadedState, in table: KeyValueTable) {
        guard !loaded.inertEventsPruned else { return }
        let inert = loaded.events.values.filter { (try? $0.pushes(current: $0.after))?.isEmpty == true }.map(\.id)
        do {
            try table.apply(put: [(inertEventsPrunedKey, Data([1]))], delete: inert.map(eventKey))
        } catch {
            DenLog.shared.error(.library, "episode journal: undeliverable events not pruned: \(DenLog.errorClass(error))")
            return
        }
        for id in inert { loaded.events[id] = nil }
        loaded.inertEventsPruned = true
    }

    private static func records(of loaded: LoadedState) -> [MediaIdentifier: SeriesRecord] {
        var byID: [MediaIdentifier: [EpisodeRow]] = [:]
        for row in loaded.rows.values { byID[MediaIdentifier(row.title.id, row.title.type), default: []].append(row) }
        let ids = Set(byID.keys).union(loaded.extras.keys).union(loaded.displays.keys).union(loaded.shapes.keys)
        return Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, SeriesRecord(rows: byID[id] ?? [], dismissedAt: loaded.extras[id]?.dismissedAt,
                              episodesResetAt: loaded.extras[id]?.episodesResetAt,
                              display: loaded.displays[id]?.item(id), shape: loaded.shapes[id]))
        })
    }

    /// What an earlier client kept in its own episode store, for `importLegacy`.
    public struct LegacyImport: Sendable {
        public var rows: [EpisodeRow] = []
        public var extras: [MediaIdentifier: TitleExtras] = [:]
        public var events: [TrackerEvent] = []
        public var displays: [MediaItem] = []
        public var shapes: [MediaIdentifier: SeriesShape] = [:]
        public init() {}
        public var isEmpty: Bool {
            rows.isEmpty && extras.isEmpty && events.isEmpty && displays.isEmpty && shapes.isEmpty
        }
    }

    /// Write an earlier client's episode store into this store's table at `path`, in one transaction, before the
    /// store is opened there. Each row merges with any row already held, and a later extra wins, so running it again
    /// over the same input changes nothing. Held display and shape are kept.
    public static func importLegacy(_ legacy: LegacyImport, path: String) throws {
        guard !legacy.isEmpty else { return }
        let target = try KeyValueTable(path: path, table: tableName, tracksRevision: true)
        let held = try load(from: target)
        var put: [(String, Data)] = []
        var merged: [String: EpisodeRow] = [:]
        for row in legacy.rows where row.title.type == .tv {
            let key = rowKey(MediaIdentifier(row.title.id, row.title.type), row.season, row.episode)
            let prior = merged[key] ?? held.rows[key]
            let next = try prior.map { try EpisodeRow.merge($0, row) } ?? row
            if next != held.rows[key] { merged[key] = next }
        }
        put += try merged.map { ($0.key, try encode($0.value)) }
        for (id, incoming) in legacy.extras {
            let prior = held.extras[id]
            let next = StoredExtra(dismissedAt: later(prior?.dismissedAt, incoming.dismissedAt),
                                   episodesResetAt: later(prior?.episodesResetAt, incoming.episodesResetAt))
            if next != prior { put.append((extraKey(id), try encode(next))) }
        }
        for event in legacy.events where held.events[event.id] == nil {
            put.append((eventKey(event.id), try encode(event)))
        }
        for item in legacy.displays where held.displays[item.identifier] == nil {
            put.append((displayKey(item.identifier), try encode(StoredDisplay(item))))
        }
        for (id, shape) in legacy.shapes where held.shapes[id] == nil {
            put.append((shapeKey(id), try encode(shape)))
        }
        guard !put.isEmpty else { return }
        try target.apply(put: put)
    }

    public static let tableName = "episode_projection"

    private static func encode<T: Encodable>(_ value: T) throws -> Data { try JSONEncoder().encode(value) }
    private static func rowKey(_ id: MediaIdentifier, _ season: Int, _ episode: Int) -> String {
        "row:\(id.mediaType.rawValue):\(id.id.rawValue):\(season):\(episode)"
    }
    private static func rowKey(_ row: EpisodeRow) -> String {
        rowKey(MediaIdentifier(row.title.id, row.title.type), row.season, row.episode)
    }
    private static func extraKey(_ id: MediaIdentifier) -> String { "extra:\(id.mediaType.rawValue):\(id.id.rawValue)" }
    private static func displayKey(_ id: MediaIdentifier) -> String { "display:\(id.mediaType.rawValue):\(id.id.rawValue)" }
    private static func shapeKey(_ id: MediaIdentifier) -> String { "shape:\(id.mediaType.rawValue):\(id.id.rawValue)" }
    private static func eventKey(_ id: String) -> String { "event:\(id)" }
    private static let metadataScopeKey = "metadata-authority"
    private static let metadataFallbackKey = "metadata-library-fallback"
    private static let inertEventsPrunedKey = "inert-events-pruned"
    private static func zeroRow(id: MediaIdentifier, season: Int, episode: Int) -> EpisodeRow {
        EpisodeRow(schema: TitleRow.currentSchema, title: WireTitle(type: id.mediaType, id: id.id.rawValue),
                   season: season, episode: episode, progress: WireProgress(value: 0, at: .zero, viewing: 0))
    }
    private static func id(from suffix: Substring) -> MediaIdentifier? {
        let parts = suffix.split(separator: ":")
        guard parts.count == 2, let type = MediaType(rawValue: String(parts[0])), let raw = Int(parts[1]) else { return nil }
        return MediaIdentifier(raw, type)
    }
    private static func later(_ lhs: Date?, _ rhs: Date?) -> Date? { [lhs, rhs].compactMap { $0 }.max() }
    private static func rowOrder(_ lhs: EpisodeRow, _ rhs: EpisodeRow) -> Bool {
        if lhs.progress.at != rhs.progress.at { return lhs.progress.at < rhs.progress.at }
        return coordOrder(EpisodeCoord(season: lhs.season, episode: lhs.episode),
                          EpisodeCoord(season: rhs.season, episode: rhs.episode))
    }
    private static func coordOrder(_ lhs: EpisodeCoord, _ rhs: EpisodeCoord) -> Bool {
        lhs.season != rhs.season ? lhs.season < rhs.season : lhs.episode < rhs.episode
    }
    private static func idOrder(_ lhs: MediaIdentifier, _ rhs: MediaIdentifier) -> Bool {
        lhs.mediaType.rawValue != rhs.mediaType.rawValue
            ? lhs.mediaType.rawValue < rhs.mediaType.rawValue : lhs.id.rawValue < rhs.id.rawValue
    }
}
// swiftlint:enable type_body_length

private extension SeriesProgress {
    static func airedCount(_ shape: EpisodeLibraryModel.SeriesShape) -> Int {
        airedEpisodes(seasons: shape.seasons, lastAired: shape.lastAired).count
    }
}
