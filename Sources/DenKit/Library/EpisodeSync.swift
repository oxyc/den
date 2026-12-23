import Foundation

/// One episode's watch state as a device holds it, for the record log's episode rows (den-spec
/// wire/library-v2.md §3).
public struct EpisodeState: Sendable, Equatable {
    /// Exact wire provenance, including the viewing counter. Projection-only stores must not invent it.
    public var wireRow: EpisodeRow?
    public var series: MediaIdentifier
    public var season: Int
    public var episode: Int
    /// The resume fraction and when it was set; nil when there is no mark. A watched bit known without a time
    /// (a tracker import) is 1 at the Unix epoch, so any real edit beats it.
    public var progress: Double?
    public var progressAt: Date?
    public var seconds: Double?
    public var playing: Bool?
    /// When the episode was explicitly un-watched, if it was.
    public var unwatchedAt: Date?

    public init(series: MediaIdentifier, season: Int, episode: Int, progress: Double? = nil, progressAt: Date? = nil,
                seconds: Double? = nil, playing: Bool? = nil, unwatchedAt: Date? = nil) {
        self.series = series
        self.season = season
        self.episode = episode
        self.progress = progress
        self.progressAt = progressAt
        self.seconds = seconds
        self.playing = playing
        self.unwatchedAt = unwatchedAt
    }

    /// A remote row as the state to merge: a reset (value 0) is an un-watch at its stamp.
    public init?(row: EpisodeRow) {
        guard row.title.type == .tv, row.progress.at != .zero || row.progress.value > 0 else { return nil }
        let at = TitleRow.date(row.progress.at.t)
        self.init(series: MediaIdentifier(row.title.id, row.title.type), season: row.season, episode: row.episode)
        wireRow = row
        if row.progress.value > 0 {
            progress = row.progress.value
            progressAt = at
            seconds = row.progress.seconds
            playing = row.progress.playing
        } else {
            unwatchedAt = at
        }
    }
}

/// Per-title state a device keeps outside its library records: when it was taken out of Continue Watching, and
/// when a series' episodes were all un-watched.
public struct TitleExtras: Sendable, Equatable {
    public var dismissedAt: Date?
    public var episodesResetAt: Date?

    public init(dismissedAt: Date? = nil, episodesResetAt: Date? = nil) {
        self.dismissedAt = dismissedAt
        self.episodesResetAt = episodesResetAt
    }

    /// What a title row says about these; nil when it says nothing.
    public init?(row: TitleRow) {
        let dismissed = row.dismissed.value ? TitleRow.date(row.dismissed.at.t) : nil
        let reset = row.episodesReset.map { TitleRow.date($0.t) }
        guard dismissed != nil || reset != nil else { return nil }
        self.init(dismissedAt: dismissed, episodesResetAt: reset)
    }
}

/// Where a device's episode progress lives, for the record log: the app's episode store, outside the library.
public protocol EpisodeProgressSyncing: Sendable {
    func trackerEvents() async throws -> [TrackerEvent]
    func episodeStates() async -> [EpisodeState]
    func titleExtras() async -> [MediaIdentifier: TitleExtras]
    /// Merge what the log holds; true when anything changed.
    func merge(episodes: [EpisodeState], extras: [MediaIdentifier: TitleExtras]) async -> Bool
    /// Moves whenever the states, extras or journalled events may have changed; nil when the store cannot tell.
    /// Read before them, so a write racing the read moves it past the value the reader keeps. No default, as
    /// `LibraryStore.revision()` has none.
    func revision() async -> Int?
    /// `revision()` as it holds across launches, as `LibraryStore.durableRevision()` does; nil when the store cannot
    /// promise that.
    func durableRevision() async -> Int?
}

public extension EpisodeProgressSyncing {
    func trackerEvents() async throws -> [TrackerEvent] { [] }
}

/// Where a device keeps its settings, for the record log's settings rows (§3) — the TV's UserDefaults and Keychain.
public protocol SettingsSyncing: Sendable {
    /// The settings this device manages, by row name. A cleared setting is present, as nil; one it doesn't
    /// manage is absent, and is left as the log has it.
    func settings() async -> [String: [String: ConfigValue?]]
    /// Settings another device changed, by row name; nil clears one.
    func apply(_ changes: [String: [String: ConfigValue?]]) async
    /// The same, with the stamp of the write that made each change, for a device that judges changes by the write
    /// they came in (a burst of removals in one write, as against many writes over time).
    func apply(_ changes: [String: [String: ConfigValue?]], stamps: [String: [String: WireStamp]]) async
    /// Applies a remote edit only when its durable local stores accept it. A false result leaves the log cursor
    /// before that edit so a later sync can retry it instead of publishing stale local state over the remote value.
    func applyDurably(_ changes: [String: [String: ConfigValue?]], stamps: [String: [String: WireStamp]]) async -> Bool
    /// Restore the complete settings snapshot already held by the local log cursor. In-memory bridges use this to
    /// recover unchanged open-group values after a relaunch without putting sensitive settings in `UserDefaults`.
    /// This is a projection restore, not a new remote edit; implementations that persist their state need no action.
    func hydrateSettings(_ snapshot: [String: [String: ConfigValue?]]) async
    /// What the build before managed, as "group/key" ("group/*" for an open group), for a log that has no record of
    /// it yet: settings managed now and not then take the value the log already holds (`LibraryLog`).
    var legacyManagedSettings: Set<String> { get }
    /// Settings ("group/key") whose `apply` weighs another device's value against this device's own — a parental
    /// limit that only tightens at once, a PIN that waits for the current one. Newly managed, they are handed the
    /// log's value whenever it differs, not only when this device holds nothing.
    var logFirstSettings: Set<String> { get }
    /// Called during the pull, before that same pass pushes settings. A profile-aware household bridge uses this
    /// to stop managing personal keys as soon as the authenticated directory is observed.
    func observeProfileDirectory(_ state: ProfileDirectoryState) async
    /// Called after each pull, before that same sync writes back, adopts and pushes. `reachedHead` says the pull read
    /// the whole log in one generation, and `held` names, per row, every setting the log holds a member for, a
    /// cleared one included. A profile that starts from the household's settings waits for a pull that reached the
    /// head and then seeds only what is not held: a member the log has is the profile's own decision.
    func pulled(reachedHead: Bool, held: [String: Set<String>]) async
}

public extension SettingsSyncing {
    func pulled(reachedHead: Bool, held: [String: Set<String>]) async {}
    var legacyManagedSettings: Set<String> { [] }
    var logFirstSettings: Set<String> { [] }
    func observeProfileDirectory(_ state: ProfileDirectoryState) async {}
    func hydrateSettings(_ snapshot: [String: [String: ConfigValue?]]) async {}

    func apply(_ changes: [String: [String: ConfigValue?]], stamps: [String: [String: WireStamp]]) async {
        await apply(changes)
    }

    func applyDurably(
        _ changes: [String: [String: ConfigValue?]], stamps: [String: [String: WireStamp]]
    ) async -> Bool {
        await apply(changes, stamps: stamps)
        return true
    }
}

extension SettingsRow {
    /// This device's settings as a row. `known` is the row as last read or written: a setting with the same value
    /// keeps its stamp, a changed one is stamped now (and after the stamp it replaces, whatever the clock says),
    /// and settings this device doesn't manage are carried as they were.
    public init(name: String, managed: [String: ConfigValue?], device: String, known: SettingsRow?, now: Date = Date()) {
        var values = known?.values ?? [:]
        let subtitleKeys = SubtitlePreferenceContract.keys
        let managesSubtitlePair = name == "prefs" && subtitleKeys.allSatisfy { managed.keys.contains($0) }
        let subtitlePairChanged = managesSubtitlePair && subtitleKeys.contains { key in
            guard case .some(let local) = managed[key] else { return false }
            let seen = known?.values[key]
            return seen?.value != local && !(seen == nil && local == nil)
        }
        if subtitlePairChanged {
            // The two members are one semantic register. Use a single stamp above both prior stamps even when
            // this device's clock is behind, so readers never observe a torn language/explicit-marker choice.
            let latest = subtitleKeys.compactMap { known?.values[$0]?.at.t }.max() ?? 0
            let stamp = WireStamp(t: Swift.max(TitleRow.milliseconds(now), latest + 1), c: 0, d: device)
            for key in subtitleKeys {
                guard case .some(let local) = managed[key] else { continue }
                values[key] = WireStamped(local, at: stamp)
            }
        }
        for (key, local) in managed {
            if subtitlePairChanged, subtitleKeys.contains(key) { continue }
            let seen = known?.values[key]
            if let seen, seen.value == local { continue }
            if seen == nil, local == nil { continue }   // never set anywhere
            let t = Swift.max(TitleRow.milliseconds(now), (seen?.at.t ?? 0) + 1)
            values[key] = WireStamped(local, at: WireStamp(t: t, c: 0, d: device))
        }
        self.init(schema: known?.schema ?? TitleRow.currentSchema, name: name, values: values,
                  unknown: known?.unknown ?? [:])
    }
}

extension EpisodeRow {
    /// Builds one local episode edit with the wire's canonical timestamp and viewing-counter rules.
    ///
    /// A caller-supplied date is an explicit historical intent and never replaces an equally-newer row. A live
    /// edit advances beyond the known stamp even when the device clock is behind. Explicit unwatch and replaying a
    /// completed episode both advance `viewing`, preventing an older completed viewing from winning a later merge.
    public init?(title: MediaIdentifier, season: Int, episode: Int, progress value: Double,
                 seconds: Double? = nil, playing: Bool? = nil, at: Date = Date(), preservingNewer: Bool,
                 device: String, known: EpisodeRow?, reassertsUnchanged: Bool = false) {
        guard title.mediaType == .tv, season >= 0, episode > 0 else { return nil }
        let prior = known ?? EpisodeRow(
            schema: TitleRow.currentSchema, title: WireTitle(type: title.mediaType, id: title.id.rawValue),
            season: season, episode: episode, progress: WireProgress(value: 0, at: .zero, viewing: 0)
        )
        guard reassertsUnchanged || prior.progress.value != value || prior.progress.seconds != seconds
                || prior.progress.playing != playing else { return nil }
        let requested = TitleRow.milliseconds(at)
        if preservingNewer, prior.progress.at.t >= requested { return nil }
        let timestamp = preservingNewer ? requested : max(requested, prior.progress.at.t + 1)
        let replay = prior.progress.value >= LibraryRecord.watchedThreshold
            && value < LibraryRecord.watchedThreshold && value > 0
        let viewing = prior.progress.viewing + ((value == 0 || replay) ? 1 : 0)
        self.init(
            schema: prior.schema, title: prior.title, season: season, episode: episode,
            progress: WireProgress(
                value: value, at: WireStamp(t: timestamp, c: 0, d: device), viewing: viewing, seconds: seconds,
                playing: playing
            ),
            unknown: prior.unknown
        )
    }

    /// A device's episode state as a row, or nil when it has nothing to say. `known` is the row as this device
    /// last saw it: an unchanged state keeps its stamp, and the viewing counter comes from it — an un-watch, or
    /// playing a finished episode again, starts a new viewing so the old progress can't outvote it.
    public init?(state: EpisodeState, device: String, known: EpisodeRow?) throws {
        // Only a series has episodes (library v2 §3). den-core refuses any other episode row, and Den Web stopped
        // opening the whole library over one: SIMKL lists episodes under an anime film, which arrived here as
        // episode states of a film.
        guard state.series.mediaType == .tv else { return nil }
        let known = try state.wireRow.map { local in try known.map { try EpisodeRow.merge($0, local) } ?? local } ?? known
        let seen = known?.progress
        let viewing = seen?.viewing ?? 0
        let stamp = { (date: Date) in WireStamp(t: TitleRow.milliseconds(date), c: 0, d: device) }
        let progress: WireProgress
        if let unwatched = state.unwatchedAt, state.progressAt.map({ unwatched >= $0 }) ?? true {
            if let seen, seen.value == 0, seen.at.t == TitleRow.milliseconds(unwatched) {
                progress = seen
            } else {
                progress = WireProgress(value: 0, at: stamp(unwatched), viewing: viewing + 1)
            }
        } else if let value = state.progress, let at = state.progressAt {
            let t = TitleRow.milliseconds(at)
            // A watched bit with no time of its own — a tracker's, or one read back from the log — says only
            // "this was watched". Once the row already says that, the bit has nothing to add. Re-deriving it
            // at the epoch built a row that disagreed with the log's real stamp on every push, so it crossed
            // the Rust boundary to be merged, lost to the newer stamp, and was never written: on one device
            // 492 episodes did that twice a minute, forever.
            if t == 0, let seen, seen.value >= LibraryRecord.watchedThreshold {
                progress = seen
            } else if let seen, seen.value == value, seen.seconds == state.seconds,
                      seen.playing == state.playing, seen.at.t == t {
                progress = seen
            } else {
                let replay = (seen?.value ?? 0) >= LibraryRecord.watchedThreshold
                    && value < LibraryRecord.watchedThreshold && t > (seen?.at.t ?? 0)
                progress = WireProgress(value: value, at: stamp(at), viewing: replay ? viewing + 1 : viewing,
                                        seconds: state.seconds, playing: state.playing)
            }
        } else {
            return nil
        }
        self.init(schema: known?.schema ?? TitleRow.currentSchema,
                  title: WireTitle(type: state.series.mediaType, id: state.series.id.rawValue),
                  season: state.season, episode: state.episode, progress: progress, unknown: known?.unknown ?? [:])
    }
}
