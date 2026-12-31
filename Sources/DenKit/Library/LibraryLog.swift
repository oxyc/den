import Foundation
// swiftlint:disable file_length

/// The latest authenticated household `profiles` row this log has observed.
///
/// `invalid` is deliberately distinct from `absent`: a caller must not interpret a malformed replacement as a
/// legacy household and fall back to Owner. No case opens a profile library or activates profile mode.
public enum ProfileDirectoryState: Sendable, Equatable {
    case absent
    case valid(ProfileDirectory)
    case invalid
}

/// One coherent control-plane observation. The generation is part of the selection fence: a replacement store must
/// reopen a selected profile even when it happens to contain a byte-identical directory at the end of the pull.
public struct ProfileDirectorySnapshot: Sendable, Equatable {
    public let state: ProfileDirectoryState
    public let generation: String?

    public init(state: ProfileDirectoryState, generation: String?) {
        self.state = state
        self.generation = generation
    }
}

/// One setting as observed at the authenticated head of the same control pass as a profile-directory snapshot.
/// `unavailable` is fail-closed evidence that the addressed row could not be opened. An incomplete pass produces
/// no authenticated control observation at all.
public enum AuthenticatedSettingObservation: Sendable, Equatable {
    case unavailable
    case absent
    case value(ConfigValue)
}

/// One coherent authenticated control-plane observation. Consumers must not combine a profile snapshot from one
/// pass with settings restored from another cursor or generation.
public struct AuthenticatedLibraryControlObservation: Sendable, Equatable {
    public let profileDirectory: ProfileDirectorySnapshot
    public let setting: AuthenticatedSettingObservation

    public init(profileDirectory: ProfileDirectorySnapshot, setting: AuthenticatedSettingObservation) {
        self.profileDirectory = profileDirectory
        self.setting = setting
    }
}

/// One Kid's effective title approvals from the same authenticated reached-head control pass as its directory.
/// An unreadable, stale, deleted, or misattributed approval document is represented by an empty set.
public struct AuthenticatedKidTitleApprovals: Sendable, Equatable {
    public let profileDirectory: ProfileDirectorySnapshot
    public let kid: String
    public let allowed: Set<MediaIdentifier>

    public init(profileDirectory: ProfileDirectorySnapshot, kid: String, allowed: Set<MediaIdentifier>) {
        self.profileDirectory = profileDirectory
        self.kid = kid
        self.allowed = allowed
    }
}

/// One authenticated transport version of the household control row.
struct ProfileDirectoryUpdate {
    var seq: Int
    var v: String
    var state: ProfileDirectoryState
}

private struct RestoredProfileDirectory {
    var state = ProfileDirectoryState.absent
    var sequence = 0
    var unreadable = false
}

// swiftlint:disable type_body_length
/// Keeps the local library and den-edge's record log in step (Den Web epic P2; den-spec wire/library-v2.md).
///
/// A sync pulls the rows written since the last one and reconciles them into the store (and the episode
/// progress, when the device keeps it apart), then pushes every title and episode whose merge with the row it
/// last saw differs from that row. Each write names the sequence it was based on; when another device got there
/// first, the answer carries their row, which is merged in both directions — into the local state, and into the
/// next attempt. So no field-level decision lives here: the store's `LibraryReconciler`, the episode store's
/// merge and the rows' own merges make them.
///
/// What it remembers between syncs — how far into the log it has read, and each row's sequence and content as
/// last seen — lives in a `KeyValueTable`, so a relaunch neither re-downloads the log nor rewrites unchanged rows.
/// Settings rows are kept there sealed, as den-edge keeps them: they carry the user's API keys, tokens and addon
/// install URLs, and the file sits in Caches, unencrypted.
public actor LibraryLog {
    public typealias UpdateRequiredObserver = @Sendable (_ minimum: Int?) async -> Void
    /// A row's sequence and content as this device last read or wrote it.
    struct Known: Codable, Equatable {
        var seq: Int
        var row: WireRow
    }

    /// A settings row as the state file keeps it: its sequence, and its value sealed under the library key.
    struct SealedKnown: Codable {
        var seq: Int
        var v: String
    }

    private let store: any LibraryStore
    private let episodes: (any EpisodeProgressSyncing)?
    let settings: (any SettingsSyncing)?
    let client: LibraryLogClient
    let keys: LibraryWire.Keys
    let device: String
    let table: KeyValueTable
    private let trackerFeed: TrackerFeed?
    /// Delivers the first terminal refusal for this exact log to its owning runtime. The protocol actor stops its
    /// own routes synchronously; the observer lets production roots retire auxiliary work without waiting for a
    /// later ordinary sync.
    private var updateRequiredObserver: UpdateRequiredObserver?
    /// Process-lifetime only: a new app launch rechecks, but ordinary syncs do not spend another request.
    private var memberRegistered = false
    private(set) var head: Int
    private(set) var known: [String: Known] { didSet { knownRevision &+= 1 } }
    /// Moves whenever `known` does (`ActivityRevisions`, `auditProfileHousehold`).
    private(set) var knownRevision = 0
    /// Moves when a remembered row other than a settings row changes: the rows staging reads (`stageActivity`).
    /// Another device's heartbeat arrives on nearly every pull, and moving staging's revision for it walked the whole
    /// library and episode store on the next push.
    private var activityKnownRevision = 0
    /// The `knownRevision` the last household audit read.
    var auditedKnownRevision: Int?
    /// Read-only household control state. Profile selection remains dormant until a separately gated caller exists.
    public private(set) var profileDirectoryState: ProfileDirectoryState
    public var profileDirectorySnapshot: ProfileDirectorySnapshot {
        ProfileDirectorySnapshot(state: profileDirectoryState, generation: generation)
    }

    /// Reads a setting only from the latest pull that authenticated one existing generation through its head.
    /// A blocked exact row wins over an older readable copy retained in `known`.
    public func authenticatedControlObservation(group: String, key: String)
        -> AuthenticatedLibraryControlObservation? {
        guard lastSyncReachedHead, readToHead, !moved, !Task.isCancelled else { return nil }
        let settingRowKey = rowKey("set:\(group)")
        let setting: AuthenticatedSettingObservation
        if blocked[settingRowKey] != nil {
            setting = .unavailable
        } else if let row = known[settingRowKey]?.row.settings {
            guard row.name == group else {
                return AuthenticatedLibraryControlObservation(
                    profileDirectory: profileDirectorySnapshot, setting: .unavailable
                )
            }
            if let stamped = row.values[key], let value = stamped.value {
                setting = .value(value)
            } else {
                setting = .absent
            }
        } else {
            setting = .absent
        }
        return AuthenticatedLibraryControlObservation(profileDirectory: profileDirectorySnapshot, setting: setting)
    }

    /// Reads approvals only from a freshly authenticated pass. The validator in `approvedTitles` binds the
    /// document to this exact live Kid and directory; cursor-restored state alone is never sufficient.
    public func authenticatedKidTitleApprovals(kid: String) -> AuthenticatedKidTitleApprovals? {
        guard lastSyncReachedHead, readToHead, !moved, !Task.isCancelled else { return nil }
        let logicalName = KidTitleApprovals.logicalName(kid: kid)
        let allowed = blocked[rowKey(logicalName)] == nil ? approvedTitles(forKid: kid) : []
        return AuthenticatedKidTitleApprovals(
            profileDirectory: profileDirectorySnapshot, kid: kid, allowed: allowed
        )
    }
    /// Highest transport sequence observed for `profiles`, including an invalid replacement.
    private(set) var profileDirectorySequence: Int
    /// den-edge's store generation when this device last read it (den-spec library-v2 §2).
    private(set) var generation: String?
    /// True only when the latest `sync()` completed a pull to the authenticated head of one existing generation.
    /// This is process-lifetime evidence: callers must not treat a restored cursor as a fresh network observation.
    public private(set) var lastSyncReachedHead = false
    /// Whether the first `sync()` has run, the one whose steps are timed.
    private var timedFirstSync = false
    /// Highest wire minimum ever observed for this library. A restore must not make the client forget that
    /// the library crossed the v3 fence.
    public private(set) var wireMinimum: Int
    /// A 426 is terminal even when its body and redundant minimum header were stripped. The refusing client wire
    /// is persisted separately from the numeric high-water mark so this build asks no later route, while a newer
    /// compatible build gets one recovery pass and clears the latch only after reaching the same library head.
    public private(set) var updateRequired = false
    public private(set) var updateRequiredMinimum: Int?
    private var updateRequiredAtWire: Int?
    /// The settings this device has managed with this log ("group/key", "group/*" for an open group); nil before
    /// the first record of it.
    var managedSettings: Set<String>?
    /// Rows this build cannot read — a newer framing, or one that cannot be attributed to its name — by key, with the
    /// reason (library-v4 §4). No device delivers while one remains.
    var blocked: [String: String]
    /// Why this library is read-only. A pre-v4 restore remains untouched for an older build to convert.
    public internal(set) var switchFailure: String?
    /// A durable exclusive profile migration is holding the household mutation lock. Pulls remain available, but
    /// automatic writes stay paused until the migration/recovery coordinator explicitly clears this state.
    public internal(set) var profileSetupInProgress: Bool
    /// True only when the latest full sync reached the remote head and delivered every locally staged library row.
    /// Key rotation uses this stronger receipt before retiring an activity library; ordinary convergence may keep
    /// retrying after a best-effort pass instead.
    public private(set) var lastSyncDeliveredAllLocalState = false
    /// Delivery result of the most recent push phase. `sync()` combines it with its reached-head pull receipt.
    private var lastPushDeliveredAllLocalState = false
    /// den-edge answered `410 library_moved`: a key reset on another device deleted this library, and this TV pairs
    /// again to reach it. Nothing is read or written meanwhile.
    public internal(set) var moved = false
    /// When den-edge last refused to start this library (`403 new_libraries_closed`), or nil. Until a pull finds the
    /// log (another device writing it back) or `startRecheck` has passed, nothing is written to it, its membership
    /// isn't claimed and the TV says why (`LibraryFormat.startRefused`). A TV in this state sent the same refused
    /// batch, a 404 membership and a 403 recovery read on every library change, four rounds in seven seconds.
    public internal(set) var startRefusedAt: Date?
    /// How long a refused start waits before this TV asks den-edge again, as Den Web waits (`RECHECK_MS`).
    static let startRecheck: TimeInterval = 10 * 60
    /// Per tracker account, the epoch this device last settled under and its settles in it (`LibraryV4Delivery`).
    var deliveryCounters: [String: (epoch: Int, n: Int)] = [:]
    /// The accounts (by `set:deliver` row key) whose last delivery pass had work — sent, settled, lost a race or
    /// failed — so another pass is due to see it through. An idle pass, or one waiting out a lease, clears it.
    var deliveryFollowUp: Set<String> = []
    /// Whether a delivery pass is due again although nothing new arrived (`deliveryFollowUp`).
    public var deliveryNeedsAnotherPass: Bool { !deliveryFollowUp.isEmpty }
    /// Forget what earlier passes left due, before a round of passes over the accounts connected now: an account
    /// disconnected since is never passed over again to clear its own.
    public func startDeliveryRound() { deliveryFollowUp.removeAll() }
    /// Per episode (`season:tv:<id>:<season>:<episode>`), the time of the latest local edit den-core wrote nothing for
    /// — it refused it, or the document already said as much. Kept in the state table, so neither another push nor a
    /// relaunch asks again about the same edit (`stageV4`).
    var decidedEdits: [String: Int64] = [:]
    /// How many episode writes `stageV4` has asked den-core for in this process: a test's view of the boundary.
    var episodeWritesAsked = 0
    /// How many title and season documents staging has derived, and how many rows the tracker reconcile has folded,
    /// in this process: a test's view of how much of the library a sync re-derives.
    var stagesDerived = 0
    var rowsFolded = 0
    /// How many episode states `stageV4` has grouped into seasons in this process: a test's view that a push with
    /// no episode to stage does not walk the episode store.
    var episodeStatesStaged = 0
    /// How many rows this process has decoded: every remembered row once, as the log opens, then each row a pull
    /// brings. A test's view that a sync does not read the remembered rows again.
    var rowsDecoded = 0
    /// Set by a generation change (a switch or a restore): delivery first watches the new store for ten minutes, then
    /// takes every lease afresh (library-v4 §11). Kept in the state table so a relaunch doesn't skip the wait.
    var awaitingGeneration = false
    /// When this process started watching the new generation.
    var generationObservedAt: Date?
    /// The last pull read the log to its head: write-back (§11) and compaction (§4) wait for that.
    var readToHead = false
    /// When this process last tried a compaction, and why the guard refused it (§4).
    var compactedAt: Date?
    var compactionRefused: String?
    /// How many generation changes (a switch or a restore) this process has read: a recovery reconcile follows each,
    /// once the write-back is done (den-spec wire/recovery-code.md §7).
    public private(set) var generationChanges = 0
    /// This device's records of the assistant rows (den-spec wire/assistant-v1.md §6): the grants it has seen revoked
    /// and the requests it has applied. Kept in the state table, and across a generation change.
    var assistantRevoked: Set<String> = []
    var assistantApplied: [String: LocalApplied] = [:]
    /// `assistant_grants`' last answer for `assistantActivity`, with what it was asked about (`ActivityListing`).
    var activityListing: ActivityListing?
    var playbackReceiptsApplied: [String: LocalApplied] = [:]
    /// The newest household `kid-title-approvals:<kid>` document seen per Kid (profiles-v1 §5.1), kept in the state
    /// table beside the directory. Read-only here: only an owner-authorized operation writes one.
    var kidApprovals: [String: KidApprovalRecord] = [:]

    /// Where another device's edits go as tracker writes (`TrackerIntent`), and from when they count.
    public struct TrackerFeed: Sendable {
        public let since: Date
        public let send: @Sendable ([TrackerIntent]) async -> Void
        public var reconcileEvents: (@Sendable ([PendingPush]) async -> Void)?
        /// Whether reconciling is worth doing now. It folds every row this device can speak for, seconds on a large
        /// library, and its commands have nowhere to go with no tracker connected; the first sync after one connects
        /// reconciles in full. nil reconciles every time.
        public var wantsEvents: (@Sendable () async -> Bool)?

        public init(since: Date, send: @escaping @Sendable ([TrackerIntent]) async -> Void) {
            self.since = since
            self.send = send
        }
    }

    /// Settings groups a device manages every entry of (den-spec library-v2 §3): an entry it has never had is still
    /// applied, so an addon added (a signing key pinned, a device listed) on one device reaches the others.
    static let openGroups: Set<String> = [
        "plugins", "trust", "devices", Follows.followsRow, Follows.updatesRow, AddonContentState.rowName
    ]
    private static let headKey = "head"
    private static let generationKey = "generation"
    private static let wireMinimumKey = "wireMinimum"
    private static let updateRequiredKey = "updateRequired"
    private static let profileDirectoryKey = "profileDirectory"
    static let switchFailureKey = "v4SwitchFailure"
    static let profileSetupInProgressKey = "profileSetupInProgress"

    public struct PersistedUpdateRequirement: Sendable, Equatable {
        public let minimum: Int?

        public init(minimum: Int?) { self.minimum = minimum }
    }

    /// A startup presentation gate needs only this one durable fact, not the log's rows, episode store or network
    /// authority. Point-reading it preserves the cached-Home launch boundary while preventing an old receipt from
    /// painting over a compatibility refusal left by the preceding process.
    public static func persistedUpdateRequirement(statePath: String, keys: LibraryWire.Keys) throws
        -> PersistedUpdateRequirement? {
        let table = try KeyValueTable(path: statePath, table: "library_log_\(keys.id)")
        guard let stored = try table.read(updateRequiredKey) else { return nil }
        let fields = String(decoding: stored, as: UTF8.self).split(separator: " ")
        guard fields.first.flatMap({ Int($0) }) != nil else { return nil }
        return PersistedUpdateRequirement(minimum: fields.dropFirst().first.flatMap { Int($0) })
    }
    static let managedSettingsKey = "managedSettings"
    private static let rowPrefix = "row:"
    private static let sealedPrefix = "sealed:"
    static let blockedPrefix = "blocked:"
    static let counterPrefix = "counter:"
    static let decidedPrefix = "decided:"
    static let awaitingGenerationKey = "awaitingGeneration"
    static let approvalsPrefix = "approvals:"
    public static let preV4BackupError =
        "This backup predates Library v4. Restore it with a build that can convert Library v3 first."
    /// Conflict rounds per sync. A row that keeps losing is simply tried again next sync.
    static let rounds = 3
    /// The date a title row is stamped from when the TV has no record for it, only a dismissal or a reset.
    private static let noRecord = Date(timeIntervalSince1970: 0)

    /// Staged rows that disagreed with the row as last seen, reported per push. Each one costs a boundary merge.
    private var stagedDiffering = 0
    private var stagedSample: String?
    /// How many rows the last push withheld from a profile-aware household, and how many profile rows its last audit
    /// found there: each is logged when it changes (`LibraryLog+ProfileHousehold`).
    var lastWithheld = 0
    var lastAudited = 0
    /// The policy's verdict per event, with the row it was judged against. Only the computation is remembered:
    /// every event still reaches `reconcile`, because an id missing from that array is read as superseded.
    var commandVerdicts: [String: (row: WireRow, commands: [SyncCore.Command])] = [:]
    /// What one row name's reconcile is folded from (`reconciledRows`).
    struct ReconcileInputs: Equatable {
        var known: WireRow?
        var events: [String: WireRow] = [:]
        var record: LibraryRecord?
        var episode: EpisodeState?
    }
    /// The last reconcile's row per name, with the inputs it was folded from. Process-lifetime only, like the
    /// verdicts: a relaunch folds everything once.
    private var reconciledFolds: [String: (inputs: ReconcileInputs, row: WireRow?)] = [:]
    /// The last reconcile's events and the pushes it handed the feed. A reconcile whose events and folded rows are
    /// what they were hands over the same pushes without deriving them again.
    private var lastReconcile: (events: [String: TrackerEvent], pushes: [PendingPush])?
    /// What the last full reconcile read, and what the last push's activity staging read when it staged nothing.
    /// A pass whose inputs are at these revisions reads nothing: the reconcile hands over `lastReconcile`'s pushes,
    /// and staging stages nothing again (`ActivityRevisions`).
    private var reconciledAt: ActivityRevisions?
    /// The pushes the last full reconcile handed the feed, as handed.
    private var lastHanded: [PendingPush]?
    private var quietStagingAt: ActivityRevisions?
    /// `quietStagingAt` as a later launch can trust it: the stores' durable revisions the last staging that staged
    /// nothing read, saved in the state table. It holds only while the remembered title and season rows are the ones
    /// it was saved against, so every write of one deletes it (`remember`, `adopt`), and a launch that could not read
    /// every remembered row back ignores it. Without it the first push after every launch staged the whole library: the activation's
    /// 2–3.5 s on the owner's phone.
    private var savedQuietStaging: DurableRevisions?
    private static let quietStagingKey = "quietStaging"
    /// How many times staging and the reconcile read the whole library: a test's view that a quiet sync reads none.
    var libraryPasses = 0

    /// Everything a pass over the whole library reads, as revisions: the remembered rows, the library store (its
    /// records and journal) and the episode store (its states, extras and journal). Both passes are pure functions
    /// of these, so equal revisions mean the pass would find what it found last time.
    struct ActivityRevisions: Equatable {
        var known: Int
        var store: Int
        var episodes: Int?
        var wireMinimum: Int
    }

    /// The revisions now; nil when a store cannot tell, which makes every pass a full one. `known` is read before
    /// any await, and each store's revision before its contents are, so a change racing a pass moves past them.
    /// `staging`: only the rows staging reads count (`activityKnownRevision`); the reconcile also reads the
    /// `tracker-event:` settings rows, so for it every remembered row does.
    private func activityRevisions(staging: Bool = false) async -> ActivityRevisions? {
        let known = staging ? activityKnownRevision : knownRevision
        let wire = wireMinimum
        guard let store = await store.revision() else { return nil }
        var episodeRevision: Int?
        if let episodes {
            guard let revision = await episodes.revision() else { return nil }
            episodeRevision = revision
        }
        return ActivityRevisions(known: known, store: store, episodes: episodeRevision, wireMinimum: wire)
    }

    /// What staging reads, as revisions that survive relaunch, less the remembered rows (`savedQuietStaging`).
    struct DurableRevisions: Equatable {
        var store: Int
        var episodes: Int?
        var wireMinimum: Int

        var stored: Data { Data("\(store) \(episodes.map(String.init) ?? "-") \(wireMinimum)".utf8) }

        init(store: Int, episodes: Int?, wireMinimum: Int) {
            self.store = store
            self.episodes = episodes
            self.wireMinimum = wireMinimum
        }

        init?(stored: Data) {
            let parts = String(decoding: stored, as: UTF8.self).split(separator: " ").map(String.init)
            guard parts.count == 3, let store = Int(parts[0]), let wire = Int(parts[2]) else { return nil }
            let episodes = Int(parts[1])
            guard episodes != nil || parts[1] == "-" else { return nil }
            self.init(store: store, episodes: episodes, wireMinimum: wire)
        }
    }

    /// nil when either store cannot promise its revision across launches.
    private func durableRevisions() async -> DurableRevisions? {
        let wire = wireMinimum
        guard let store = await store.durableRevision() else { return nil }
        var episodeRevision: Int?
        if let episodes {
            guard let revision = await episodes.durableRevision() else { return nil }
            episodeRevision = revision
        }
        return DurableRevisions(store: store, episodes: episodeRevision, wireMinimum: wire)
    }

    /// Save, or with nil delete, the quiet staging a later launch may trust.
    private func saveQuietStaging(_ revisions: DurableRevisions?) {
        guard revisions != savedQuietStaging else { return }
        do {
            if let revisions {
                try table.apply(put: [(key: Self.quietStagingKey, value: revisions.stored)])
            } else {
                try table.apply(put: [], delete: [Self.quietStagingKey])
            }
            savedQuietStaging = revisions
        } catch {
            // Unsaved, the next launch stages the library once: slower, never wrong. A stale one left behind is
            // still checked against the stores' revisions, which a write since has moved.
            DenLog.shared.error(.library, "library log: quiet staging not saved: \(DenLog.errorClass(error))")
            savedQuietStaging = nil
        }
    }
    /// Each row's catch-up pushes, with the row they were derived from (`baselinePushes(for:)`).
    private var baselines: [String: (row: WireRow, pushes: [PendingPush])] = [:]
    /// The journalled event each remembered `tracker-event:` row holds, by row key, with the row it was read from.
    private var knownEvents: [String: (row: WireRow, event: TrackerEvent?)] = [:]
    /// Row keys by name: an HMAC and a hex encoding each, asked for every title and season on every push.
    private var rowKeys: [String: String] = [:]
    /// The remembered documents as den-core holds them, with the writes a push has staged on them and not yet had
    /// answered (`HeldDocuments`).
    let held: HeldDocuments
    /// The documents a push has staged in `held` and den-edge has not yet taken: held as the log remembers them again
    /// when the push ends (`restoreHeld`).
    var staged: Set<String> = []
    /// Composed documents staged and not yet held (`holdComposed`).
    var composedStaged: [LibraryDocument] = []
    /// Film documents a push staged a `watchlist_remove` on, whose status den-core decided (`takeDecidedRemovals`).
    var removalsStaged: Set<String> = []
    /// Moves whenever a remembered document does, so an answer derived from all of them can be kept until then.
    private(set) var documentsRevision = 0
    /// Moves whenever a settings row an assistant projection reads (the read and grants rows, `set:prefs`) or this
    /// device's revoked set changes. With `documentsRevision`, what a projection is built from (`assistantActivity`).
    var projectionRowsRevision = 0
    static let projectionRowNames: Set<String> = [assistantReadRow, assistantGrantsRow, "prefs"]
    /// The last `pending_targets_v4` answer, with what it was asked (`pendingTargets`).
    var lastPending: PendingAnswer?
    struct PendingAnswer {
        var revision: Int
        var deliver: JSONValue
        /// The time this answer was evaluated. A clock step backwards can make a previously believed stamp future
        /// again, so it cannot reuse an answer made later.
        var evaluatedAt: Date
        /// When a stamp or play more than a day ahead stops being so (`reconsider_at`), if any.
        var validUntil: Date?
        var pending: SyncCore.PendingV4
    }
    /// What staging each title or season document was last derived from, by row key, when it staged nothing. Staging
    /// is a pure function of these and the edits den-core already decided (which only grow until a generation change
    /// clears them, and this with them), so the same inputs stage nothing again and are not derived again.
    var unchangedStages: [String: StageInputs] = [:]
    struct StageInputs: Equatable {
        var record: LibraryRecord?
        var extras: TitleExtras?
        var states: [EpisodeState] = []
        var title: LibraryDocument?
        var seen: WireRow?
    }
    /// A foreign lease must remain unchanged for ten minutes before this process may supersede it.
    var v3LeaseObservations: [String: (seq: Int, at: Date)] = [:]
    /// What other devices of this library are playing, from the positions this process has read of them.
    public private(set) var remotePlays = RemotePlays()
    private var restoredRemotePlaysFromKnown = false
    /// Current and pre-migration ids belonging to this installation. Only the current `device` is used to write;
    /// the aliases prevent historical local rows from being replayed as remote tracker actions.
    let localDeviceIDs: Set<String>

    /// `init`, run off the caller's thread: it reads and decodes every row the state table holds, 0.7 s for a whole
    /// library on an Apple TV, which on the main actor froze the screen it was opened behind.
    public static func opening(store: any LibraryStore, episodes: (any EpisodeProgressSyncing)? = nil,
                               settings: (any SettingsSyncing)? = nil, client: LibraryLogClient,
                               keys: LibraryWire.Keys, device: String, localDeviceIDs: Set<String> = [],
                               statePath: String, trackerFeed: TrackerFeed? = nil,
                               updateRequiredObserver: UpdateRequiredObserver? = nil) async throws -> LibraryLog {
        try await Task.detached(priority: .userInitiated) {
            try LibraryLog(store: store, episodes: episodes, settings: settings, client: client, keys: keys,
                           device: device, localDeviceIDs: localDeviceIDs, statePath: statePath,
                           trackerFeed: trackerFeed, updateRequiredObserver: updateRequiredObserver)
        }.value
    }

    // swiftlint:disable function_body_length cyclomatic_complexity
    /// `statePath` is the SQLite file for what this device has seen of the log (":memory:" in tests). Each library
    /// keeps its own table there, so a TV that moves to a new library key — its own rekey, or another TV's through
    /// the iCloud Keychain — starts that log from nothing instead of trusting what it saw of the old one.
    public init(store: any LibraryStore, episodes: (any EpisodeProgressSyncing)? = nil,
                settings: (any SettingsSyncing)? = nil, client: LibraryLogClient,
                keys: LibraryWire.Keys, device: String, localDeviceIDs: Set<String> = [],
                statePath: String, trackerFeed: TrackerFeed? = nil,
                updateRequiredObserver: UpdateRequiredObserver? = nil) throws {
        self.store = store
        self.episodes = episodes
        self.settings = settings
        self.client = client
        self.keys = keys
        self.device = device
        // Older episode writes used the literal `local` before their defaults suite had minted an id. That value
        // was not installation-unique, so it cannot safely be attributed to a remote device during tracker replay.
        self.localDeviceIDs = localDeviceIDs.union([device, "local"])
        self.trackerFeed = trackerFeed
        self.updateRequiredObserver = updateRequiredObserver
        let table = try KeyValueTable(path: statePath, table: "library_log_\(keys.id)")
        self.table = table
        var head = 0
        var known: [String: Known] = [:]
        var generation: String?
        var wireMinimum = LibraryDocument.format
        var updateRequiredAtWire: Int?
        var updateRequiredMinimum: Int?
        let stored = table.all()
        let restoredProfileDirectory = Self.restoreProfileDirectory(stored[Self.profileDirectoryKey], keys: keys)
        let profileDirectoryState = restoredProfileDirectory.state
        let profileDirectorySequence = restoredProfileDirectory.sequence
        var unreadable = 0
        if restoredProfileDirectory.unreadable { unreadable += 1 }
        var plainSettings: [(String, Known)] = []
        var composedDocuments: [(String, Known)] = []
        var restoredApprovals: [String: KidApprovalRecord] = [:]
        let decoder = JSONDecoder()   // one for every remembered row, not one each
        for (key, value) in stored {
            if key == Self.headKey {
                head = Int(String(decoding: value, as: UTF8.self)) ?? 0
            } else if key == Self.generationKey {
                generation = String(decoding: value, as: UTF8.self)
            } else if key == Self.wireMinimumKey {
                wireMinimum = Int(String(decoding: value, as: UTF8.self)) ?? 2
            } else if key == Self.updateRequiredKey {
                let fields = String(decoding: value, as: UTF8.self).split(separator: " ")
                let refusedWire = fields.first.flatMap { Int($0) }
                let minimum = fields.dropFirst().first.flatMap { Int($0) }
                // A minimum that wire already met came from a short-lived client on an older one, not from this build:
                // it isn't restored, and if den-edge does refuse this build, the next pull latches it again.
                if let refusedWire, refusedWire < minimum ?? .max {
                    updateRequiredAtWire = refusedWire
                    updateRequiredMinimum = minimum
                }
            } else if key == Self.profileDirectoryKey {
                continue
            } else if key.hasPrefix(Self.approvalsPrefix) {
                if let record = Self.restoreApprovals(key: key, value: value, keys: keys) {
                    restoredApprovals[String(key.dropFirst(Self.approvalsPrefix.count))] = record
                } else {
                    unreadable += 1
                }
            } else if key.hasPrefix(Self.sealedPrefix) {
                let k = String(key.dropFirst(Self.sealedPrefix.count))
                if let sealed = try? decoder.decode(SealedKnown.self, from: value),
                   let row = try? LibraryWire.openRow(k: k, v: sealed.v, keys: keys) {
                    known[k] = Known(seq: sealed.seq, row: row)
                } else {
                    unreadable += 1
                }
            } else if key.hasPrefix(Self.rowPrefix) {
                if let row = Self.restoreKnown(value) {
                    let k = String(key.dropFirst(Self.rowPrefix.count))
                    known[k] = row
                    if row.row.settings != nil { plainSettings.append((k, row)) }
                    if let document = row.row.document, document.text == nil { composedDocuments.append((k, row)) }
                } else {
                    unreadable += 1
                }
            }
        }
        try Self.seal(plainSettings, in: table, keys: keys)
        // Documents an older build kept as decoded JSON, kept as text from now on: read without parsing them.
        if !composedDocuments.isEmpty {
            try table.apply(put: try composedDocuments.map { try Self.stored($0.0, $0.1, keys: keys) })
        }
        let documents = known.compactMap { k, seen in seen.row.document.map { (k, $0) } }
        let held = HeldDocuments()
        self.held = held
        let refused = held.upsert(try documents.map { try $0.1.jsonText() })
        if !refused.isEmpty {
            DenLog.shared.error(.library, "library log: den-core can't read \(refused.count) remembered documents "
                + "(\(refused.prefix(3).map { documents[$0].1.name })) — reading the log again")
            for index in refused { known[documents[index].0] = nil }
            unreadable += refused.count
        }
        if unreadable > 0 {
            // Forgetting a row only costs a conflict round on its next write; reading from 0 fetches it again.
            DenLog.shared.error(.library, "library log: \(unreadable) remembered rows no longer decode — reading the log again")
            head = 0
        }
        self.head = head
        self.known = known
        // Saved against every remembered row; a launch that dropped some of them is not where it was saved.
        savedQuietStaging = unreadable == 0 ? stored[Self.quietStagingKey].flatMap(DurableRevisions.init(stored:)) : nil
        rowsDecoded = known.count
        self.profileDirectoryState = profileDirectoryState
        self.profileDirectorySequence = profileDirectorySequence
        self.kidApprovals = restoredApprovals
        self.generation = generation; self.wireMinimum = wireMinimum
        self.updateRequiredAtWire = updateRequiredAtWire
        self.updateRequiredMinimum = updateRequiredMinimum
        self.updateRequired = updateRequiredAtWire != nil
        self.managedSettings = Self.managedSettings(in: stored)
        let v4 = Self.v4State(in: stored)   // blocked rows: a re-read from 0 finds them again
        self.blocked = head == 0 ? [:] : v4.blocked
        self.switchFailure = wireMinimum < LibraryDocument.format ? Self.preV4BackupError : v4.switchFailure
        profileSetupInProgress = stored[Self.profileSetupInProgressKey] != nil
        self.deliveryCounters = v4.counters
        self.decidedEdits = v4.decided
        self.awaitingGeneration = stored[Self.awaitingGenerationKey] != nil
        (self.assistantRevoked, self.assistantApplied) = Self.assistantRecords(in: stored)
        self.playbackReceiptsApplied = Self.playbackReceiptRecords(in: stored)
    }
    // swiftlint:enable function_body_length cyclomatic_complexity

    /// Pull, then push. Returns how many local records changed, so the caller knows to re-publish.
    @discardableResult
    // swiftlint:disable:next cyclomatic_complexity
    public func sync() async -> Int {
        // A library that moved away asks nothing more: this TV pairs again, which opens another log.
        guard !moved, !Task.isCancelled else { return 0 }
        // The same incompatible build must not keep asking library, assistant or companion routes. A build whose
        // wire version advanced gets one exact recovery pass; another 426 records the new version and closes again.
        if updateRequestBlocked { return 0 }
        // The first sync after launch holds the app's first screen, so its steps are timed; later ones aren't.
        var laps: Perf.Laps? = timedFirstSync ? nil : Perf.Laps("launch: log sync")
        timedFirstSync = true
        defer { laps?.finish() }
        lastSyncReachedHead = false
        lastSyncDeliveredAllLocalState = false
        let pass = await pullPass()
        laps?.lap("pull (\(pass.changed) changed)")
        lastSyncReachedHead = pass.reachedHead
        let pulled = pass.changed
        guard !moved, !Task.isCancelled else { return pulled }
        if updateRequestBlocked { return pulled }
        if pass.reachedHead, updateRequired { try? clearUpdateRequired() }
        await settings?.hydrateSettings(settingsSnapshot())
        guard !Task.isCancelled else { return pulled }
        await settings?.observeProfileDirectory(profileDirectoryState)
        guard !Task.isCancelled else { return pulled }
        await settings?.pulled(reachedHead: pass.reachedHead, held: heldSettings())
        guard !Task.isCancelled else { return pulled }
        await adoptNewlyManagedSettings()
        laps?.lap("settings")
        guard !Task.isCancelled else { return pulled }
        // Local state is what is staged, so nothing is lost by waiting: the next attempt stages it all again.
        let pushed = startRefused ? 0 : await push(laps: &laps)
        laps?.lap("push send (\(pushed))")
        lastSyncDeliveredAllLocalState = pass.reachedHead && !startRefused && lastPushDeliveredAllLocalState
        guard !Task.isCancelled else { return pulled + pushed }
        // A batch can be the first route to answer 426. Do not follow it with member registration or tracker work.
        if updateRequestBlocked { return pulled + pushed }
        if pass.reachedHead { auditProfileHousehold() }
        // A first push may have created the server log, so register afterward rather than spending a guaranteed
        // 404 before it. Existing libraries migrate on this same sync as well. One den-edge refused to start has no
        // log to be a member of.
        do {
            if !memberRegistered, !startRefused {
                let registered = try await client.registerMember(generation: generation ?? "0")
                try Task.checkCancellation()
                memberRegistered = registered
            }
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await rememberUpdateRequired(minimum)
            DenLog.shared.error(.library, "library log requires a newer wire; member registration stopped")
        } catch {
            if !(error is CancellationError) {
                DenLog.shared.error(.library, "library member registration failed: \(DenLog.errorClass(error))")
            }
        }
        laps?.lap("audit + register")
        guard !Task.isCancelled else { return pulled + pushed }
        if updateRequestBlocked { return pulled + pushed }
        await reconcileTrackerEvents()
        laps?.lap("tracker events")
        return pulled + pushed
    }

    /// Every settings value at the saved cursor, including tombstones. Supplying the complete sealed projection on
    /// every pass lets memory-only clients relaunch at the head without waiting for another device to edit the row.
    private func settingsSnapshot() -> [String: [String: ConfigValue?]] {
        var snapshot: [String: [String: ConfigValue?]] = [:]
        for seen in known.values {
            guard let row = seen.row.settings else { continue }
            snapshot[row.name] = row.values.mapValues(\.value)
        }
        return snapshot
    }

    /// Every setting the log holds a member for, by row, a cleared one included.
    private func heldSettings() -> [String: Set<String>] {
        var held: [String: Set<String>] = [:]
        for seen in known.values {
            if let row = seen.row.settings { held[row.name, default: []].formUnion(row.values.keys) }
        }
        return held
    }

    /// Read everything written since the last pull and reconcile it into the local state.
    func pull() async -> Int {
        await pullPass().changed
    }

    // swiftlint:disable function_body_length
    /// One pull: how many records it changed, and whether it read den-edge's log to its head in one generation. The
    /// count is also 0 when den-edge could not be read, so a reader that must know the difference asks for both.
    func pullPass() async -> (changed: Int, reachedHead: Bool) {
        if updateRequestBlocked { return (0, false) }
        var changed = 0
        readToHead = false
        var reachedHead = false
        let generationsBefore = generationChanges
        var missing = false
        do {
            var more = true
            while more {
                let page = try await client.changes(since: head, generation: generation ?? "0")
                try Task.checkCancellation()
                try rememberWireMinimum(page.wireMinimum)
                if try adopt(page.generation) { continue }   // another store: read it from the start
                missing = page.missing
                if page.missing, head == 0, known.isEmpty {
                    // Nobody has written this library: it starts at v4, and its first batch says so (§12).
                    try rememberWireMinimum(LibraryDocument.format)
                }
                let opened = open(page.entries)
                try rememberBlocked(opened.blocking)
                try rememberPreV4Restore(opened.preV4)
                if let directory = opened.profileDirectory,
                   try rememberProfileDirectory(directory) {
                    changed += 1
                    await settings?.observeProfileDirectory(directory.state)
                }
                try rememberApprovals(opened.approvals)
                if let trackerFeed, trackerFeed.reconcileEvents == nil {
                    let intents = opened.rows.flatMap { k, seen in
                        TrackerIntent.from(before: known[k]?.row, after: seen.row,
                                           localDevices: localDeviceIDs, since: trackerFeed.since)
                    }
                    if !intents.isEmpty { await trackerFeed.send(intents) }
                    try Task.checkCancellation()
                }
                try Task.checkCancellation()
                changed += try await apply(opened.rows.map(\.1.row))
                try Task.checkCancellation()
                more = page.more && !page.entries.isEmpty
                let next = more ? (page.entries.last?.seq ?? page.head) : page.head
                try remember(opened.rows, head: Swift.max(head, next))
            }
            readToHead = true
            // The log is there (another device wrote it, or den-edge opened to new libraries): a refused start is over.
            if !missing, startRefusedAt != nil {
                startRefusedAt = nil
                DenLog.shared.info(.library, "library log: den-edge holds this library now; writes resume")
            }
            // A generation change met here is read from zero; a reader that must act on a current row waits for the
            // next pull (recovery-code §7).
            reachedHead = !missing && generationChanges == generationsBefore
        } catch LibraryLogClient.LogError.generationChanged(let answered) {
            _ = try? adopt(answered)
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await rememberUpdateRequired(minimum)
            DenLog.shared.error(.library, "library log requires a newer wire; local writes remain queued")
        } catch {
            pullFailed(error)
        }
        return (changed, reachedHead)
    }
    // swiftlint:enable function_body_length

    private func rememberPreV4Restore(_ found: Bool) throws {
        guard found else { return }
        try rememberSwitchFailure(Self.preV4BackupError)
    }

    /// A pull that didn't finish: the library moved away (`410`), or a failure to log.
    private func pullFailed(_ error: any Error) {
        if case LibraryLogClient.LogError.libraryMoved = error {
            if !moved { DenLog.shared.notice(.library, "library log: the library moved to a new key — pair this TV again") }
            moved = true
        } else if !(error is CancellationError) {
            DenLog.shared.error(.library, "library log pull failed: \(DenLog.errorClass(error))")
        }
    }

    /// Ask den-edge to hold a read until something is written after what this device has read, for up to `wait`
    /// seconds (library-v2 §2). `.changed` when there is something for a pull: rows past the head as it stands once
    /// the answer arrives — so this device's own writes made meanwhile don't count — or another generation, or a
    /// library that moved (the pull records it, and no read is held for it after). A library nobody has written, or
    /// one already moved away, is `.unheld`: den-edge doesn't hold it. A failed request is `.failed`, logged.
    /// Reads nothing into the local state; a pull does that.
    public func waitForChanges(wait: Int) async -> HeldPoll.Outcome {
        guard !moved, !updateRequestBlocked else { return .unheld }
        do {
            let page = try await client.changes(since: head, limit: 1, generation: generation ?? "0", wait: wait)
            guard !page.missing else { return .unheld }
            let news = page.head > head || page.generation.map { $0 != generation } ?? false
            return news ? .changed : .quiet
        } catch is CancellationError where Task.isCancelled {
            return .cancelled
        } catch LibraryLogClient.LogError.generationChanged, LibraryLogClient.LogError.libraryMoved {
            return .changed
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await rememberUpdateRequired(minimum)
            return .failed
        } catch {
            // A request cancelled under a task that wasn't is a failed read, not the end of the poll.
            DenLog.shared.error(.library, "library change poll failed: \(DenLog.errorClass(error))")
            return .failed
        }
    }

    /// Authenticate that den-edge currently holds the exact stamped value this actor remembers writing. This is
    /// stronger than a completed background sync: ordinary push errors are retained for retry and intentionally
    /// swallowed. Starting just before the remembered sequence bounds the receipt read while still detecting a
    /// later replacement of the same row. Every page is drained against one exact generation and head; otherwise a
    /// replacement beyond the first 500 entries, or a write racing the receipt, could be missed. The whole
    /// `WireStamped` comparison binds both value and logical clock.
    public func confirmSettingDelivery(group: String, key: String, expected: ConfigValue?) async -> Bool {
        let rowKey = rowKey("set:\(group)")
        guard !updateRequestBlocked, readToHead, let generation, let remembered = known[rowKey],
              let stamped = remembered.row.settings?.values[key], stamped.value == expected else { return false }
        do {
            var cursor = max(0, remembered.seq - 1)
            var receiptHead: Int?
            var authoritative: WireStamped<ConfigValue?>?
            while true {
                let page = try await client.changes(since: cursor, generation: generation)
                let target = SettingReceiptTarget(generation: generation, head: receiptHead, cursor: cursor,
                                                  rowKey: rowKey, group: group, settingKey: key)
                guard let checked = checkedReceiptPage(page, target: target) else { return false }
                receiptHead = page.head
                if checked.observed { authoritative = checked.stamped }
                guard let next = checked.next else { return authoritative == stamped }
                cursor = next
            }
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await rememberUpdateRequired(minimum)
            return false
        } catch {
            if !(error is CancellationError) {
                DenLog.shared.error(.library, "library setting delivery receipt unavailable")
            }
            return false
        }
    }

    private struct CheckedReceiptPage {
        var next: Int?
        var observed = false
        var stamped: WireStamped<ConfigValue?>?
    }

    private struct SettingReceiptTarget {
        var generation: String
        var head: Int?
        var cursor: Int
        var rowKey: String
        var group: String
        var settingKey: String
    }

    /// Validate ordering and the fixed receipt snapshot while extracting this page's last target-row value.
    private func checkedReceiptPage(_ page: LibraryLogClient.Changes,
                                    target: SettingReceiptTarget) -> CheckedReceiptPage? {
        guard !page.missing, page.generation == target.generation,
              target.head == nil || page.head == target.head, page.head >= target.cursor else { return nil }
        var checked = CheckedReceiptPage()
        var last = target.cursor
        for entry in page.entries {
            guard entry.seq > last, entry.seq <= page.head else { return nil }
            last = entry.seq
            guard entry.k == target.rowKey else { continue }
            guard case .row(.settings(let remote)) = LibraryWire.openEntry(k: entry.k, v: entry.v, keys: keys),
                  remote.name == target.group else { return nil }
            checked.observed = true
            checked.stamped = remote.values[target.settingKey]
        }
        if page.more {
            guard last > target.cursor, last < page.head else { return nil }
            checked.next = last
        }
        return checked
    }

    /// `films`: a film's status and resume writes, applied after every title is staged (`applyStaged`).
    private func stage(title record: LibraryRecord, extras: TitleExtras?, into pending: inout [String: WireRow],
                       films: inout [StagedWrite]) {
        let v4 = wireMinimum >= LibraryDocument.format
        let k = rowKey("\(v4 ? "title" : "rec"):\(record.id.mediaType.rawValue):\(record.id.id.rawValue)")
        let inputs = StageInputs(record: record, extras: extras, seen: known[k]?.row)
        guard unchangedStages[k] != inputs else { return }
        stagesDerived += 1
        stageDerived(title: record, extras: extras, key: k, into: &pending, films: &films)
        // A film write that changes the document clears this again (`applyStaged`).
        unchangedStages[k] = pending[k] == nil ? inputs : nil
    }

    private func stageDerived(title record: LibraryRecord, extras: TitleExtras?, key k: String,
                              into pending: inout [String: WireRow], films: inout [StagedWrite]) {
        guard wireMinimum >= LibraryDocument.format else {
            let row = TitleRow(record: record, device: device, known: known[k]?.row.title, extras: extras)
            stage(.title(row), key: k, into: &pending)
            return
        }
        let seen = known[k]?.row.document
        let heldRow = seen?.titleRow
        let row = TitleRow(record: record, device: device, known: heldRow, extras: extras)
        do {
            // A film's status and resume are `apply_write`'s, kept in step with its `watch`; the rest are the TV's.
            let film = record.id.mediaType == .movie
            let document = try LibraryDocument.title(row, over: seen, excluding: film ? ["status", "resume"] : [])
            stage(.document(document), key: k, into: &pending)
            if case .document(let composed)? = pending[k] { composedStaged.append(composed) }
            if film { films += try filmWrites(row, held: heldRow) }
        } catch {
            DenLog.shared.error(.library, "library v4: title document outcome=stage_failed")
        }
    }

    /// The documents this build composed and staged since the last call, held in one batch so the writes staged after
    /// them apply over them.
    func holdComposed() {
        guard !composedStaged.isEmpty else { return }
        let documents = composedStaged
        composedStaged = []
        let texts = documents.compactMap { try? $0.jsonText() }
        let refused = Set(texts.count == documents.count ? held.upsert(texts) : Array(documents.indices))
        for (index, document) in documents.enumerated() {
            if refused.contains(index) {
                DenLog.shared.error(.library, "library v4: staged document outcome=core_refused")
            } else {
                staged.insert(document.name)
            }
        }
    }

    /// Queue `local` merged over the row as last seen, when that changes it. A newer client's row is read, never
    /// rewritten.
    func stage(_ local: WireRow, key k: String, into pending: inout [String: WireRow]) {
        let seen = known[k]?.row
        if let seen, seen.schema > local.schema { return }
        // Every row that differs from the row as last seen costs a merge across the Rust boundary, and this runs
        // over the whole library on every sync. A device idling at thousands of merges a minute is re-deriving
        // rows that did not move, so count them and keep one example of WHICH field disagrees.
        if let seen, seen != local {
            stagedDiffering += 1
            if stagedSample == nil { stagedSample = "\(k.prefix(12)) \(Self.difference(seen, local))" }
        }
        do {
            let target = try seen.flatMap { try WireRow.merge($0, local) } ?? local
            if target != seen { pending[k] = target }
        } catch { DenLog.shared.error(.library, "Library merge rejected; retaining local and remote state") }
    }

    /// A row read from the log, with any stamp from the future demoted (den-spec §4) — and said so, since it means
    /// a device with a wrong clock or a key holder writing bogus stamps.
    func believable(_ row: WireRow, seq: Int) -> WireRow {
        let believed = row.demotingFutureStamps()
        if believed != row { DenLog.shared.error(.library, "library log: row \(seq) is stamped in the future — not believed") }
        return believed
    }

    func rowKey(_ name: String) -> String {
        if let k = rowKeys[name] { return k }
        let k = LibraryWire.hex(LibraryWire.rowMac(name, keys: keys))
        rowKeys[name] = k
        return k
    }

    /// Whether den-edge answered from another store than this device last read — restored from a backup, or lost and
    /// started over (den-spec library-v2 §2). Its sequence numbers then say nothing about what this device read, so
    /// all of that goes: the pull reads from 0, and the push writes this device's rows back, merging with whatever
    /// the store kept. The first generation seen is only remembered.
    /// `compacted`: the keys a compaction just removed, remembered in the same transaction as the change (§4).
    func adopt(_ answered: String?, compacted: Set<String> = []) throws -> Bool {
        let remembered = compacted.map { (key: Self.compactedPrefix + $0, value: Data()) }
        guard let answered, answered != generation else {
            if !remembered.isEmpty { try table.apply(put: remembered) }
            return false
        }
        let changed = generation != nil
        if changed {
            DenLog.shared.info(.library, "library log: den-edge's store changed — reading it from the start")
            // One transaction, so a crash can't leave the table half reset. Current-format local state is staged
            // again against the replacement store; migration-era row carry-forward is deliberately gone.
            var put = table.all().filter { $0.key.hasPrefix(Self.compactedPrefix) }
                .map { (key: $0.key, value: $0.value) } + remembered
            put += deliveryCounters.map {
                (key: Self.counterPrefix + $0.key, value: Data("\($0.value.epoch) \($0.value.n)".utf8))
            }
            put += table.all().filter { $0.key.hasPrefix(Self.removalsSentPrefix) }.map { (key: $0.key, value: $0.value) }
            // The assistant records only ever grow: a store that lost a revocation must not make this device forget it.
            put += table.all().filter {
                $0.key.hasPrefix(Self.assistantRevokedPrefix)
                    || $0.key.hasPrefix(Self.assistantAppliedPrefix)
                    || $0.key.hasPrefix(Self.playbackReceiptAppliedPrefix)
            }
                .map { (key: $0.key, value: $0.value) }
            put.append((key: Self.awaitingGenerationKey, value: Data("1".utf8)))
            put.append((key: Self.wireMinimumKey, value: Data(String(wireMinimum).utf8)))
            if let refusedWire = updateRequiredAtWire {
                let minimum = updateRequiredMinimum.map(String.init) ?? "-"
                put.append((key: Self.updateRequiredKey, value: Data("\(refusedWire) \(minimum)".utf8)))
            }
            put.append((key: Self.generationKey, value: Data(answered.utf8)))
            let kept = Set(put.map(\.key))
            try table.apply(put: put, delete: table.all().keys.filter { !kept.contains($0) })
            known = [:]
            activityKnownRevision &+= 1
            savedQuietStaging = nil   // its row went with the rest
            held.reset()
            staged = []
            documentsRevision += 1
            remotePlays = RemotePlays()
            restoredRemotePlaysFromKnown = false
            profileDirectoryState = .absent
            profileDirectorySequence = 0
            kidApprovals = [:]
            head = 0
            blocked = [:]
            switchFailure = nil
            awaitingGeneration = true
            generationObservedAt = nil
            // Another store may lack what the last one held, so every local edit is judged against it afresh.
            decidedEdits = [:]
            unchangedStages = [:]
            // Membership lives in that store too. Its generation changing invalidates an earlier successful PUT.
            memberRegistered = false
            generationChanges += 1
        }
        try table.apply(put: [(key: Self.generationKey, value: Data(answered.utf8))])
        generation = answered
        return changed
    }

    func rememberWireMinimum(_ answered: Int?) throws {
        guard let answered, answered > wireMinimum else { return }
        wireMinimum = answered
        try table.apply(put: [(key: Self.wireMinimumKey, value: Data(String(answered).utf8))])
    }

    /// Promotes a compatibility refusal observed by any production route owned by this library. Some profile
    /// administration operations use short-lived clients instead of this actor's client; their owner records the
    /// refusal here so the same durable latch and runtime-retirement observer remain authoritative.
    public func rememberUpdateRequired(_ minimum: Int?) async {
        let newlyBlocked = !updateRequestBlocked
        let rememberedMinimum = minimum.map { max(updateRequiredMinimum ?? $0, $0) } ?? updateRequiredMinimum
        let advancesWireMinimum = minimum.map { $0 > wireMinimum } ?? false
        // The current process must stop even if durable state is unavailable; persistence is then best-effort.
        updateRequired = true
        updateRequiredAtWire = client.wireVersion
        updateRequiredMinimum = rememberedMinimum
        if let minimum { wireMinimum = max(wireMinimum, minimum) }
        var put = [(key: Self.updateRequiredKey,
                    value: Data("\(client.wireVersion) \(rememberedMinimum.map(String.init) ?? "-")".utf8))]
        if let minimum, advancesWireMinimum {
            put.append((key: Self.wireMinimumKey, value: Data(String(minimum).utf8)))
        }
        try? table.apply(put: put)
        if newlyBlocked { await updateRequiredObserver?(rememberedMinimum) }
    }

    /// Installs the production owner's retirement hook after a runtime has been constructed. An already-restored
    /// terminal latch is delivered immediately, so no caller can publish the runtime between restore and its first
    /// ordinary sync.
    public func observeUpdateRequired(_ observer: UpdateRequiredObserver?) async {
        updateRequiredObserver = observer
        if updateRequestBlocked { await observer?(updateRequiredMinimum) }
    }

    public var updateRequestBlocked: Bool {
        guard let refusedWire = updateRequiredAtWire else { return false }
        return client.wireVersion <= refusedWire
            || updateRequiredMinimum.map { client.wireVersion < $0 } == true
    }

    private func clearUpdateRequired() throws {
        try table.apply(put: [], delete: [Self.updateRequiredKey])
        updateRequired = false
        updateRequiredAtWire = nil
        updateRequiredMinimum = nil
    }

    /// `keepHeld`: rows whose document `held` keeps as it is: this push's own, or another device's merged into it.
    private func remember(_ rows: [(String, Known)], forget: [String] = [], head newHead: Int,
                          keepHeld: Set<String> = []) throws {
        var put = try rows.map { try Self.stored($0.0, $0.1, keys: keys) }
        put.append((key: Self.headKey, value: Data(String(newHead).utf8)))
        // A saved quiet staging was judged against the title and season rows, so it goes in the same transaction as
        // any change to one. Settings rows (device heartbeats, preferences) are not staged from: another device's
        // heartbeat arrives on nearly every pull, and dropping the save for it would stage the library every launch.
        let unquiet = rows.contains { $0.1.row.settings == nil } || forget.contains { known[$0]?.row.settings == nil }
            ? [Self.quietStagingKey] : []
        try table.apply(put: put, delete: forget.flatMap { [Self.rowPrefix + $0, Self.sealedPrefix + $0] } + unquiet)
        if !unquiet.isEmpty {
            savedQuietStaging = nil
            activityKnownRevision &+= 1
        }
        let touched = rows.map(\.0) + forget
        if rows.contains(where: { $0.1.row.document != nil }) || touched.contains(where: { known[$0]?.row.document != nil }) {
            documentsRevision += 1
        }
        func readByProjection(_ row: WireRow?) -> Bool {
            row?.settings.map { Self.projectionRowNames.contains($0.name) } ?? false
        }
        if rows.contains(where: { readByProjection($0.1.row) && known[$0.0]?.row != $0.1.row })
            || forget.contains(where: { readByProjection(known[$0]?.row) }) {
            projectionRowsRevision += 1
        }
        for k in forget { if let name = known[k]?.row.document?.name { held.remove(name) } }
        for (k, row) in rows { known[k] = row }
        for k in forget { known[k] = nil }
        // A document den-core holds is held as it was read or written; one this build composed is held now.
        let composed = rows.filter { !keepHeld.contains($0.0) }.compactMap { $0.1.row.document }
            .filter { $0.text == nil }
        if !composed.isEmpty {
            let refused = held.upsert(try composed.map { try $0.jsonText() })
            for index in refused {
                DenLog.shared.error(.library, "library v4: den-core can't hold \(composed[index].name)")
            }
        }
        head = newHead
    }

    /// Retain control state before applying unrelated activity from the same page. A failing activity store must not
    /// leave an older, more permissive directory active; the unchanged log head makes that activity retry normally.
    private func rememberProfileDirectory(_ update: ProfileDirectoryUpdate) throws -> Bool {
        guard update.seq > profileDirectorySequence else { return false }
        let sealed = SealedKnown(seq: update.seq, v: update.v)
        try table.apply(put: [(key: Self.profileDirectoryKey, value: try JSONEncoder().encode(sealed))])
        let changed = update.state != profileDirectoryState
        profileDirectorySequence = update.seq
        profileDirectoryState = update.state
        return changed
    }

    /// A lease or receipt is compare-and-set state: never merge a stale write. The caller re-observes and
    /// re-decides after any conflict or generation change.
    func writeV3Exact(_ row: WireRow, basedOn base: Int, diagnostics: DenLog = .shared) async throws -> Bool {
        guard !updateRequestBlocked else { return false }
        var row = row
        if profileAwareHousehold {
            guard let scoped = householdScoped(row, diagnostics: diagnostics) else {
                diagnostics.notice(.library, "library log: profile-owned row not written to the household")
                return false
            }
            row = scoped
        }
        let sealed = try LibraryWire.seal(row, keys: keys)
        let result: LibraryLogClient.Batch
        do {
            result = try await client.batch([.init(k: sealed.k, base: base, v: sealed.v)],
                                            generation: generation ?? "0")
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await rememberUpdateRequired(minimum)
            return false
        }
        try rememberWireMinimum(result.wireMinimum)
        guard try !adopt(result.generation), result.conflicts.isEmpty,
              let applied = result.applied.first else { return false }
        let ownWritesOnly = result.head == head + 1
        try remember([(sealed.k, Known(seq: applied.seq, row: row))],
                     head: ownWritesOnly ? result.head : head)
        return true
    }

    /// Settings rows an older build kept in the clear: sealed now, and the plain copies overwritten.
    private static func seal(_ plainSettings: [(String, Known)], in table: KeyValueTable, keys: LibraryWire.Keys) throws {
        guard !plainSettings.isEmpty else { return }
        try table.apply(put: plainSettings.map { try stored($0.0, $0.1, keys: keys) },
                        delete: plainSettings.map { rowPrefix + $0.0 })
        try table.truncateLog()
    }

    /// A remembered row as the state file keeps it: a settings row sealed, a document as `Known` with its name ahead of
    /// its JSON text (`restoreKnown`), any other as it is.
    private static func stored(_ k: String, _ seen: Known, keys: LibraryWire.Keys) throws -> (key: String, value: Data) {
        if let document = seen.row.document {
            let name = String(decoding: try JSONEncoder().encode(document.name), as: UTF8.self)
            let header = #"{"seq":\#(seen.seq),"name":\#(name),"newer":\#(document.isNewer),"row":"#
            return (key: rowPrefix + k, value: Data((header + (try document.jsonText()) + "}").utf8))
        }
        guard seen.row.settings != nil else { return (key: rowPrefix + k, value: try JSONEncoder().encode(seen)) }
        let sealed = try LibraryWire.seal(seen.row, keys: keys)
        return (key: sealedPrefix + k, value: try JSONEncoder().encode(SealedKnown(seq: seen.seq, v: sealed.v)))
    }
}
// swiftlint:enable type_body_length

private extension LibraryLog {
    /// A remembered row as `JSONDecoder` reads `Known`. Nearly every row is a v4 document, kept as its name and JSON
    /// text ahead of it (`stored`): read without parsing the document, which den-core reads once for the whole library.
    /// One an older build kept is parsed whole (`JSONValue.parse`); any other row is decoded as before.
    static func restoreKnown(_ data: Data) -> Known? {
        if let document = restoreDocument(data) { return document }
        if case .object(let stored)? = try? JSONValue.parse(data), stored.count == 2,
           let seq = stored["seq"]?.number, seq == seq.rounded(), let seqInt = Int(exactly: seq),
           case .object(let body)? = stored["row"], ["title", "season", "delivery"].contains(body["kind"]?.string) {
            return (try? LibraryDocument(body: body)).map { Known(seq: seqInt, row: .document($0)) }
        }
        return try? JSONDecoder().decode(Known.self, from: data)
    }

    /// `{"seq":…,"name":…,"newer":…,"row":<document>}` as `stored` writes it: the header decoded, the document's text
    /// taken as it is. Nil for any other row.
    private static func restoreDocument(_ data: Data) -> Known? {
        struct Header: Decodable { let seq: Int; let name: String; let newer: Bool }
        let marker = Data(#","row":"#.utf8)
        guard data.starts(with: Data(#"{"seq":"#.utf8)), data.last == UInt8(ascii: "}"),
              let split = data.range(of: marker) else { return nil }
        // A name is a JSON string, so the first `,"row":` outside one ends the header.
        var header = data[data.startIndex..<split.lowerBound]
        header.append(UInt8(ascii: "}"))
        guard let read = try? JSONDecoder().decode(Header.self, from: header) else { return nil }
        let text = String(decoding: data[split.upperBound..<(data.endIndex - 1)], as: UTF8.self)
        return Known(seq: read.seq, row: .document(LibraryDocument(name: read.name, text: text, isNewer: read.newer)))
    }

    static func restoreProfileDirectory(_ data: Data?, keys: LibraryWire.Keys) -> RestoredProfileDirectory {
        guard let data, let sealed = try? JSONDecoder().decode(SealedKnown.self, from: data) else {
            return RestoredProfileDirectory(unreadable: data != nil)
        }
        let k = LibraryWire.hex(LibraryWire.rowMac("profiles", keys: keys))
        switch LibraryWire.openEntry(k: k, v: sealed.v, keys: keys) {
        case .profileDirectory(let directory):
            return RestoredProfileDirectory(state: .valid(directory), sequence: sealed.seq)
        case .invalidProfileDirectory:
            return RestoredProfileDirectory(state: .invalid, sequence: sealed.seq)
        default:
            return RestoredProfileDirectory(unreadable: true)
        }
    }
}

// MARK: - Pushing local state, and taking in what other devices wrote
//
// An extension, not the actor's body — `private` is file-scoped, so the log's widest operations sit beside
// their own helpers without opening up the storage they share.
extension LibraryLog {
    /// Turn every journalled event and every local record into the tracker commands they still imply, and
    /// hand them to the feed. Runs after a pull and a push, so it judges against freshly merged state.
    private func reconcileTrackerEvents() async {
        // A profile-aware household holds no tracker state (profiles-v1 §2): each profile delivers from its own
        // library. The store behind the household log is the legacy Owner graph that the split left behind, so
        // reconciling it folded a whole library on every launch for commands nothing should send.
        guard !profileAwareHousehold, let reconcile = trackerFeed?.reconcileEvents else { return }
        if let wanted = trackerFeed?.wantsEvents, !(await wanted()) { return }
        // The commands are a pure function of what `ActivityRevisions` covers: at the revisions of the last full
        // reconcile they are its commands, so nothing is read and nothing is folded or asked again.
        let revisions = await activityRevisions()
        // The very array handed over last time, so the outbox knows it at a glance (`PushOutbox.reconcileEvents`); its
        // commands are all known to it, so when they were queued says nothing new.
        if let revisions, revisions == reconciledAt, let handed = lastHanded {
            await reconcile(handed)
            return
        }
        libraryPasses += 1
        do {
            var events = Dictionary(eventsInKnownRows().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for event in try await store.trackerEvents() { events[event.id] = event }
            for event in try await episodes?.trackerEvents() ?? [] { events[event.id] = event }
            let (current, refolded) = try await reconciledRows(events: events)
            let now = Date()
            var pushes: [PendingPush]
            if !refolded, let last = lastReconcile, last.events == events {
                // Nothing the pushes are derived from moved: they are last time's, queued now.
                pushes = last.pushes
            } else {
                // Asking the policy per event per reconcile was 1,244 boundary crossings a minute on an idle
                // device, and the outbox drops most of the answers on arrival because it already knows the id.
                pushes = try events.values.flatMap { event -> [PendingPush] in
                    guard let row = current[event.after.name] else { return [] }
                    return try commands(for: event, row: row).map { $0.pending(now: now) }
                }
                commandVerdicts = commandVerdicts.filter { events[$0.key] != nil }
                pushes += baselinePushes(from: current, excluding: Set(pushes.map(\.axisKey)))
                lastReconcile = (events, pushes)
            }
            for index in pushes.indices { pushes[index].enqueuedAt = now }
            reconciledAt = revisions
            lastHanded = pushes
            await reconcile(pushes)
        } catch { DenLog.shared.error(.library, "tracker journal could not be read; retaining backlog: \(DenLog.errorClass(error))") }
    }

    /// The journalled events the remembered rows carry. Each is decoded once per row as it was read, not on every
    /// reconcile: decoding every `tracker-event:` row again was a large share of a sync's CPU.
    private func eventsInKnownRows() -> [TrackerEvent] {
        var read: [String: (row: WireRow, event: TrackerEvent?)] = [:]
        for (k, seen) in known {
            guard case .settings(let settings) = seen.row, settings.name.hasPrefix("tracker-event:") else { continue }
            if let remembered = knownEvents[k], remembered.row == seen.row {
                read[k] = remembered
            } else {
                read[k] = (seen.row, TrackerEvent.from(seen.row))
            }
        }
        knownEvents = read
        return read.values.compactMap(\.event)
    }

    /// Every row's catch-up commands, less the axes an explicit event already speaks for. Only the rows that moved
    /// since the last reconcile are derived again.
    private func baselinePushes(from current: [String: WireRow], excluding explicitAxes: Set<String>) -> [PendingPush] {
        var derived: [String: (row: WireRow, pushes: [PendingPush])] = [:]
        for (name, row) in current {
            if let remembered = baselines[name], remembered.row == row {
                derived[name] = remembered
            } else {
                derived[name] = (row, Self.baselinePushes(for: row))
            }
        }
        baselines = derived
        return derived.values.flatMap(\.pushes).filter { !explicitAxes.contains($0.axisKey) }
    }

    /// Every row this device can speak for: what the log knew, what the journal's events say, the library's
    /// own records (tombstones included), and the episode store's states.
    ///
    /// Each name's row is a fold of its own inputs alone, and the fold is pure, so a name whose inputs are what they
    /// were last time keeps last time's row (`reconciledFolds`). Refolding every name ran each journalled event
    /// through den-core again on every sync: work proportional to the watch history, twice a minute.
    /// `refolded` says whether any name's row was folded afresh or dropped: false means `current` is last time's.
    private func reconciledRows(events: [String: TrackerEvent]) async throws
        -> (current: [String: WireRow], refolded: Bool) {
        var inputs: [String: ReconcileInputs] = [:]
        for seen in known.values where inputs[seen.row.name] == nil {
            inputs[seen.row.name] = ReconcileInputs(known: seen.row)
        }
        for event in events.values { inputs[event.after.name, default: ReconcileInputs()].events[event.id] = event.after }
        for record in await store.allIncludingTombstones() {
            inputs["rec:\(record.id.mediaType.rawValue):\(record.id.id.rawValue)", default: ReconcileInputs()].record = record
        }
        for state in await episodes?.episodeStates() ?? [] {
            let name = "ep:\(state.series.mediaType.rawValue):\(state.series.id.rawValue):\(state.season):\(state.episode)"
            inputs[name, default: ReconcileInputs()].episode = state
        }
        var current: [String: WireRow] = [:]
        var folds: [String: (inputs: ReconcileInputs, row: WireRow?)] = [:]
        var refolded = inputs.count != reconciledFolds.count
        for (name, input) in inputs {
            let row: WireRow?
            if let remembered = reconciledFolds[name], remembered.inputs == input {
                row = remembered.row
            } else {
                row = try fold(input)
                rowsFolded += 1
                refolded = true
            }
            folds[name] = (input, row)
            current[name] = row
        }
        reconciledFolds = folds
        return (current, refolded)
    }

    /// One name's row: what the log knew, then the journal's events, the library's record, the episode's state.
    private func fold(_ input: ReconcileInputs) throws -> WireRow? {
        var row = input.known
        for after in input.events.values { row = try row.flatMap { try WireRow.merge($0, after) } ?? after }
        if let record = input.record {
            let title = WireRow.title(TitleRow(record: record, device: device, known: row?.title))
            row = try row.flatMap { try WireRow.merge($0, title) } ?? title
        }
        if let state = input.episode, let episode = try EpisodeRow(state: state, device: device, known: row?.episode) {
            row = try row.flatMap { try WireRow.merge($0, .episode(episode)) } ?? .episode(episode)
        }
        return row
    }

    // Profile setup adds one fail-closed transport state to the existing write-state switch.
    // swiftlint:disable cyclomatic_complexity
    /// Write every title and episode whose merge with its last-seen row is news. Returns how many local records
    /// the conflict answers changed.
    func push() async -> Int {
        var untimed: Perf.Laps?
        return await push(laps: &untimed)
    }

    /// `laps` gains the staging step, so a launch line tells reading the local library from sending it.
    func push(laps: inout Perf.Laps?) async -> Int { // swiftlint:disable:this function_body_length
        lastPushDeliveredAllLocalState = false
        guard !updateRequestBlocked else { return 0 }
        if profileSetupInProgress {
            DenLog.shared.info(.library, "profile setup is in progress; household writes remain queued")
            return 0
        }
        if let switchFailure {
            // §10 step 3: an unconverted library stays read-only until the switch commits.
            DenLog.shared.info(.library, "library log: read-only until the v4 switch commits (\(switchFailure))")
            return 0
        }
        var pending: [String: WireRow] = [:]
        await stageLocalState(into: &pending)
        laps?.lap("push stage (\(pending.count))")
        var changed = 0
        var merged = Set<String>()
        var failed = false
        do {
            for _ in 0..<Self.rounds where !pending.isEmpty {
                changed += try await write(pending.keys.sorted(), pending: &pending, merged: &merged)
            }
        } catch LibraryLogClient.LogError.generationChanged(let answered) {
            failed = true
            _ = try? adopt(answered)
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            failed = true
            await rememberUpdateRequired(minimum)
            DenLog.shared.error(.library, "library log requires a newer wire; local writes remain queued")
        } catch LibraryLogClient.LogError.rewriteInProgress {
            failed = true
            DenLog.shared.info(.library, "library rewrite is in progress; local writes remain queued")
        } catch LibraryLogClient.LogError.profileSetupInProgress {
            failed = true
            try? rememberProfileSetupInProgress(true)
            DenLog.shared.info(.library, "profile setup is in progress; local writes remain queued")
        } catch LibraryLogClient.LogError.newLibrariesClosed { // `batch` recorded it
            failed = true
        } catch {
            failed = true
            if !(error is CancellationError) { DenLog.shared.error(.library, "library log push failed: \(DenLog.errorClass(error))") }
        }
        // What den-edge didn't take is staged again by the next push, over the documents as the log remembers them.
        for name in staged { restoreHeld(name) }
        staged = []
        removalsStaged = []
        if stagedDiffering > 0 {
            DenLog.shared.debug(.library, "library log: \(stagedDiffering) staged rows differed from last seen"
                + (stagedSample.map { " — e.g. \($0)" } ?? ""))
        }
        stagedDiffering = 0
        stagedSample = nil
        if !pending.isEmpty { DenLog.shared.info(.library, "library log: \(pending.count) rows left for the next sync") }
        lastPushDeliveredAllLocalState = !failed && pending.isEmpty
        return changed
    }
    // swiftlint:enable cyclomatic_complexity

    /// den-edge refused to start this library within `startRecheck`, and no pull has found it since.
    var startRefused: Bool {
        startRefusedAt.map { Date().timeIntervalSince($0) < Self.startRecheck } ?? false
    }

    /// den-edge will not start this library: writes wait for the log to appear, or for `startRecheck`.
    func refusedStart() {
        startRefusedAt = Date()
        DenLog.shared.error(.library, "library log: den-edge holds no log for this library and won't start one "
            + "(new_libraries_closed); writes wait \(Int(Self.startRecheck / 60)) min, or until another device writes it")
    }

    /// Called only after the matching migration commit, verified restore or safe abort has released den-edge's lock.
    /// An ordinary read cannot prove release, so it never clears this latch by itself.
    public func clearProfileSetupInProgress() throws {
        try rememberProfileSetupInProgress(false)
    }

    private func rememberProfileSetupInProgress(_ value: Bool) throws {
        profileSetupInProgress = value
        if value {
            try table.apply(put: [(key: Self.profileSetupInProgressKey, value: Data([1]))])
        } else {
            try table.apply(put: [], delete: [Self.profileSetupInProgressKey])
        }
    }

    func write(_ chunk: [String], pending: inout [String: WireRow], merged: inout Set<String>) async throws -> Int {
        withholdProfileRows(chunk, from: &pending)
        var writes: [LibraryLogClient.Write] = []
        for k in chunk {
            guard let row = pending[k] else { continue }
            do {
                // A merge of another device's version may use the full 256 KiB; this device's own write may not (§4).
                let sealed = try LibraryWire.seal(row, keys: keys, write: !merged.contains(k))
                writes.append(LibraryLogClient.Write(k: sealed.k, base: known[k]?.seq ?? 0, v: sealed.v))
            } catch LibraryWire.WireError.tooLarge(let name) {
                DenLog.shared.error(.library, "library v4: \(name) is full — this write is not sent")
                pending[k] = nil
            }
        }
        var changed = 0
        for batch in try LibraryLogClient.rewriteBatches(writes) {
            try Task.checkCancellation()
            changed += try await send(batch, pending: &pending, merged: &merged)
            if pending.isEmpty { break }
        }
        return changed
    }

    /// den-edge's answer to one batch. Every write of this log is sent here, so a refused start is recorded here too.
    private func batch(_ writes: [LibraryLogClient.Write]) async throws -> LibraryLogClient.Batch {
        if updateRequestBlocked {
            throw LibraryLogClient.LogError.upgradeRequired(minimum: updateRequiredMinimum)
        }
        do {
            return try await client.batch(writes, generation: generation ?? "0",
                                          wireMinimum: wireMinimum >= LibraryDocument.format ? LibraryDocument.format : nil)
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await rememberUpdateRequired(minimum)
            throw LibraryLogClient.LogError.upgradeRequired(minimum: minimum)
        } catch LibraryLogClient.LogError.newLibrariesClosed {
            refusedStart()
            throw LibraryLogClient.LogError.newLibrariesClosed
        }
    }

    private func send(_ writes: [LibraryLogClient.Write], pending: inout [String: WireRow],
                      merged: inout Set<String>) async throws -> Int {
        let result = try await batch(writes)
        try Task.checkCancellation()
        try rememberWireMinimum(result.wireMinimum)
        if try adopt(result.generation) {
            // The store changed under this sync. The next one reads it from the start and writes these again.
            pending.removeAll()
            return 0
        }
        var remembered: [(String, Known)] = []
        // Rows whose document `held` already holds as remembered: ours as staged and taken, or theirs merged into ours.
        var keepHeld: Set<String> = []
        for applied in result.applied {
            guard let row = pending.removeValue(forKey: applied.k) else { continue }
            if let name = row.document?.name, staged.remove(name) != nil { keepHeld.insert(applied.k) }
            remembered.append((applied.k, Known(seq: applied.seq, row: row)))
        }
        var changed = await takeDecidedRemovals(remembered.compactMap { $0.1.row.document })
        var forgotten: [String] = []
        var theirs: [WireRow] = []
        for conflict in result.conflicts {
            guard let ours = pending[conflict.k] else { continue }
            // Another device wrote it first. Their row becomes the base, ours merges on top of it for the next
            // round, and their newer fields land here too.
            if conflict.omitted == true {
                // Past den-edge's conflict budget: the next pull reads their row, and the next sync merges onto it.
                pending[conflict.k] = nil
                continue
            }
            guard let v = conflict.v else {
                // No row at all: what this device remembered belongs to a log that was reset.
                forgotten.append(conflict.k)
                continue
            }
            guard case .row(let opened) = LibraryWire.openEntry(k: conflict.k, v: v, keys: keys) else {
                DenLog.shared.error(.library, "library log: the row at \(conflict.k) doesn't open — not overwriting it")
                pending[conflict.k] = nil
                continue
            }
            let row = believable(opened, seq: conflict.seq)
            remembered.append((conflict.k, Known(seq: conflict.seq, row: row)))
            if case .document(let document) = row, let name = ours.document?.name, staged.contains(name) {
                // Ours is held: their version merges into it there, and the merge is what goes next round.
                pending[conflict.k] = try mergeHeld(document, into: ours)
                keepHeld.insert(conflict.k)
            } else {
                pending[conflict.k] = try WireRow.merge(row, ours)
            }
            merged.insert(conflict.k)
            theirs.append(row)
        }
        // Their rows are applied before they're remembered: a settings merge needs the row as it was before.
        changed += try await apply(theirs)
        try Task.checkCancellation()
        // This device's own writes needn't come back through the next pull — unless another device wrote in
        // between, whose rows the next pull must still fetch.
        let ownWritesOnly = result.head == head + result.applied.count
        try remember(remembered, forget: forgotten, head: ownWritesOnly ? result.head : head, keepHeld: keepHeld)
        return changed
    }

    /// den-core decides a watchlist removal at the stamp this TV wrote `none` at: `watched` for a film that still shows
    /// a play. A pull never reads this device's own write back, and the next push sees no newer stamp, so once den-edge
    /// has taken the document its status is taken into the library here, at that same stamp (a tie the decided status
    /// wins, `LibraryReconciler`). `taken`: the documents den-edge just took. Returns how many records it changed.
    private func takeDecidedRemovals(_ taken: [LibraryDocument]) async -> Int {
        var changed = 0
        for document in taken where removalsStaged.remove(document.name) != nil {
            guard let title = document.titleRow else { continue }
            let id = MediaIdentifier(title.title.id, title.title.type)
            guard var record = await store.item(id), record.status.value != title.status.value else { continue }
            record.status = Stamped(title.status.value, at: record.status.at)
            do {
                try await store.upsert(record)
                changed += 1
            } catch {
                DenLog.shared.error(.library, "library v4: decided status outcome=persistence_failed")
            }
        }
        return changed
    }

    /// Another device's version of a document this push staged, merged into the held one (`doc_merge`): the merge to
    /// send, ours as staged when theirs adds nothing, nil when the merge is over the cap.
    private func mergeHeld(_ theirs: LibraryDocument, into ours: WireRow) throws -> WireRow? {
        let merged = try held.merge(try theirs.jsonText())
        if merged.tooLarge.contains(theirs.name) {
            DenLog.shared.error(.library, "library v4: \(theirs.name) is full — this write is not sent")
            return nil
        }
        guard let plaintext = merged.documents.first(where: { $0.name == theirs.name })?.plaintext else { return ours }
        guard let text = held.text(theirs.name) else { return nil }
        return .document(LibraryDocument(name: theirs.name, text: text, plaintext: plaintext))
    }

    /// Episode progress in current-format season documents.
    private func stageEpisodes(_ states: [EpisodeState], into pending: inout [String: WireRow]) {
        stageV4(states.filter { $0.series.mediaType == .tv }, into: &pending)
    }

    /// This device's own state: library records (tombstones included), per-title extras, episode progress,
    /// and the settings it manages.
    private func stageLocalState(into pending: inout [String: WireRow]) async {
        // A profile-aware household holds no title or episode activity (profiles-v1 §2): staging the whole local
        // library only for `write` to refuse every row of it would cost a den-core call per title on every sync.
        // Staging is a pure function of what `ActivityRevisions` covers, so inputs at the revisions of a staging that
        // staged nothing stage nothing again, and are not read.
        if !profileAwareHousehold {
            let revisions = await activityRevisions(staging: true)
            let durable = await durableRevisions()
            if quietStagingAt == nil, let durable, durable == savedQuietStaging {
                // A staging an earlier launch found quiet, over the same remembered rows and stores at the same
                // revisions: staging again would find nothing again.
                quietStagingAt = revisions
            } else if revisions == nil || revisions != quietStagingAt {
                libraryPasses += 1
                let before = pending.count
                await stageActivity(into: &pending)
                let quiet = pending.count == before
                quietStagingAt = quiet ? revisions : nil
                saveQuietStaging(quiet ? durable : nil)
            }
        }
        for (name, values) in await settings?.settings() ?? [:] {
            var managed = values
            if name == "keys" { managed.removeValue(forKey: "simkl") }
            let k = rowKey("set:\(name)")
            let row = SettingsRow(name: name, managed: managed, device: device, known: known[k]?.row.settings)
            // A group with nothing set anywhere stays unwritten.
            if !row.values.isEmpty || known[k] != nil { stage(.settings(row), key: k, into: &pending) }
        }
        // Requests applied here go out with the effects they had, in the same push (assistant-v1 §6 *Performing*).
        if let row = unsentAssistantApplied() { stage(.settings(row), key: rowKey("set:\(Self.assistantAppliedRow)"), into: &pending) }
        if let row = unsentPlaybackReceiptsApplied() {
            stage(.settings(row), key: rowKey("set:\(Self.playbackReceiptAppliedRow)"), into: &pending)
        }
    }

    /// The library's records (tombstones included), per-title extras and episode progress.
    private func stageActivity(into pending: inout [String: WireRow]) async {
        let extras = await episodes?.titleExtras() ?? [:]
        var titled = Set<MediaIdentifier>()
        var films: [StagedWrite] = []
        for record in await store.allIncludingTombstones() where record.id.mediaType != .person {
            titled.insert(record.id)
            stage(title: record, extras: extras[record.id], into: &pending, films: &films)
        }
        // A title the TV has no record for can still have been dismissed, or had its episodes reset.
        for (id, extra) in extras where !titled.contains(id) && id.mediaType != .person {
            stage(title: LibraryRecord(id: id, addedAt: Self.noRecord, at: Self.noRecord), extras: extra,
                  into: &pending, films: &films)
        }
        let outcomes = applyStaged(films, into: &pending)
        for (write, outcome) in zip(films, outcomes) where outcome == "changed" {
            if let name = Self.removalDocument(write.decided) { removalsStaged.insert(name) }
        }
        stageEpisodes(await episodes?.episodeStates() ?? [], into: &pending)
    }

    /// What a batch of incoming rows means for each local store.
    private struct Incoming {
        var records: [LibraryRecord] = []
        var states: [EpisodeState] = []
        var extras: [MediaIdentifier: TitleExtras] = [:]
        var settings: [SettingsRow] = []
        /// Positions part-way through a title or episode that another device wrote.
        var positions: [RemotePlays.Position] = []
    }

    /// Reconcile rows another device wrote into this one's library, episode progress and settings. Called
    /// before the rows are remembered, so `known` still holds each row as this device last saw it.
    private func apply(_ rows: [WireRow]) async throws -> Int {
        let incoming = await classify(rows)
        remotePlays.saw(incoming.positions)
        var changed = try await store.upsertAll(incoming.records)
        if let episodes, !incoming.states.isEmpty || !incoming.extras.isEmpty,
           await episodes.merge(episodes: incoming.states, extras: incoming.extras) { changed += 1 }
        if try await applySettings(incoming.settings) { changed += 1 }
        return changed
    }

    /// Rebuild process-local live/control evidence from the sealed cursor once after relaunch. A reached-head sync
    /// may legitimately return no unchanged rows, so relying only on that pass would lose a safely paused target.
    public func remotePlaySnapshot() async -> RemotePlays {
        guard !restoredRemotePlaysFromKnown else { return remotePlays }
        remotePlays.saw(remotePositions(in: known.values.map(\.row)))
        restoredRemotePlaysFromKnown = true
        return remotePlays
    }

    /// The positions `classify` finds in `rows`, in the same order, without the rest of what it derives: no library
    /// lookup per title, and no den-core season projection for a season none of whose episodes is part-way through.
    /// Classifying every remembered row was 0.7 s of the Apple TV's CPU at launch, for the few positions it keeps.
    private func remotePositions(in rows: [WireRow]) -> [RemotePlays.Position] {
        let titles = Dictionary(rows.compactMap { $0.document }.filter { $0.kind == "title" }.map { ($0.name, $0) },
                                uniquingKeysWith: { _, newer in newer })
        var incoming = Incoming()
        for row in rows {
            switch row {
            case .title(let title):
                guard title.title.type != .person else { continue }
                if let position = remotePosition(title.resume, title: title.title) { incoming.positions.append(position) }
            case .episode(let episode):
                if let position = remotePosition(
                    episode.progress, title: episode.title, season: episode.season, episode: episode.episode
                ) { incoming.positions.append(position) }
            case .document(let document):
                remotePositions(in: document, titles: titles, into: &incoming)
            case .settings, .watch, .receipt:
                continue
            }
        }
        return incoming.positions
    }

    /// A title or season document's share of `remotePositions`.
    private func remotePositions(in document: LibraryDocument, titles: [String: LibraryDocument],
                                 into incoming: inout Incoming) {
        // A position is a resume strictly between 0 and 1 (`remotePosition`). A title's is its `resume` field, and
        // den-core's season state takes an episode's resume from its register's own `progress`, so a document that
        // holds no such value has no position to find.
        func partWay(_ progress: JSONValue?) -> Bool {
            guard let value = progress?.object?["value"]?.number else { return false }
            return value > 0 && value < 1
        }
        // A held document none of whose `"value":` numbers is strictly between 0 and 1 has no position, and is not
        // parsed to find that out: a first read after launch would otherwise parse every film for its `0.0`.
        if let text = document.text, !Self.holdsFraction(text) { return }
        if document.kind == "title" {
            guard partWay(document.body["resume"]), let title = document.titleRow, title.title.type != .person,
                  let position = remotePosition(title.resume, title: title.title) else { return }
            incoming.positions.append(position)
        } else if document.kind == "season", let title = document.title, let season = document.season,
                  document.body["episodes"]?.object?.values.contains(where: { partWay($0.object?["progress"]) }) == true {
            let titleName = "title:tv:\(title.id)"
            project(season: document, of: title, number: season,
                    title: titles[titleName] ?? known[rowKey(titleName)]?.row.document, into: &incoming)
        }
    }

    /// Whether any number written after a `"value":` in `text` is strictly between 0 and 1.
    /// A byte scan: it runs over every remembered document's text on the first read after launch.
    private static func holdsFraction(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            let key = Array(#""value":"#.utf8)
            func numeric(_ byte: UInt8) -> Bool {
                (0x30...0x39).contains(byte) || byte == 0x2E || byte == 0x65 || byte == 0x45 || byte == 0x2B || byte == 0x2D
            }
            var index = 0
            while index + key.count <= bytes.count {
                guard bytes[index] == key[0], (1..<key.count).allSatisfy({ bytes[index + $0] == key[$0] }) else {
                    index += 1
                    continue
                }
                let start = index + key.count
                var end = start
                while end < bytes.count, numeric(bytes[end]) { end += 1 }
                let token = UnsafeBufferPointer(rebasing: bytes[start..<end])
                if token.contains(0x65) || token.contains(0x45) {
                    // An exponent: read it as a number.
                    if let value = Double(String(decoding: token, as: UTF8.self)), value > 0, value < 1 { return true }
                } else if token.count > 2, token[0] == 0x30, token[1] == 0x2E,
                          token.dropFirst(2).contains(where: { (0x31...0x39).contains($0) }) {
                    // `0.` and a digit other than 0: strictly between 0 and 1.
                    return true
                }
                index = end
            }
            return false
        }
    }

    /// Sort incoming rows by which local store they belong to.
    private func classify(_ rows: [WireRow]) async -> Incoming {
        var incoming = Incoming()
        // A season's state reads its series' resets, so the batch's own title documents come first.
        let titles = Dictionary(rows.compactMap { $0.document }.filter { $0.kind == "title" }.map { ($0.name, $0) },
                                uniquingKeysWith: { _, newer in newer })
        for row in rows {
            switch row {
            case .title(let title):
                await absorb(title, into: &incoming)
            case .episode(let episode):
                if let state = EpisodeState(row: episode) { incoming.states.append(state) }
                if let position = remotePosition(
                    episode.progress, title: episode.title,
                    season: episode.season, episode: episode.episode
                ) { incoming.positions.append(position) }
            case .settings(let settingsRow):
                await absorb(settingsRow, from: row, into: &incoming)
            case .watch, .receipt:
                break
            case .document(let document):
                await absorb(document, titles: titles, into: &incoming)
            }
        }
        return incoming
    }

    /// A v4 document's library state: a title's `rec` fields, or a season's episodes. Delivery receipts hold none.
    private func absorb(_ document: LibraryDocument, titles: [String: LibraryDocument],
                        into incoming: inout Incoming) async {
        if document.kind == "title", let title = document.titleRow {
            await absorb(title, into: &incoming)
        } else if document.kind == "season", let title = document.title, let season = document.season {
            let titleName = "title:tv:\(title.id)"
            project(season: document, of: title, number: season,
                    title: titles[titleName] ?? known[rowKey(titleName)]?.row.document, into: &incoming)
        }
    }

    private func absorb(_ title: TitleRow, into incoming: inout Incoming) async {
        guard title.title.type != .person else { return }
        let id = MediaIdentifier(title.title.id, title.title.type)
        if let record = LibraryRecord.from(title, local: await store.item(id)) { incoming.records.append(record) }
        if let extra = TitleExtras(row: title) { incoming.extras[id] = extra }
        if let position = remotePosition(title.resume, title: title.title) { incoming.positions.append(position) }
    }

    /// `resume` as a position another device wrote while playing: part-way in, and stamped by that device. A title
    /// marked seen or reset writes 1 or 0, which no player is in the middle of.
    private func remotePosition(_ resume: WireProgress, title: WireTitle,
                                season: Int? = nil, episode: Int? = nil) -> RemotePlays.Position? {
        guard resume.at.d != device, resume.value > 0, resume.value < 1 else { return nil }
        return RemotePlays.Position(
            device: resume.at.d, at: TitleRow.date(resume.at.t),
            identifier: MediaIdentifier(title.id, title.type), season: season, episode: episode,
            fraction: resume.value, seconds: resume.seconds, playing: resume.playing
        )
    }

    /// A season document's episodes as the episode store keeps them (library-v4 §7).
    private func project(season document: LibraryDocument, of title: WireTitle, number season: Int,
                         title titleDocument: LibraryDocument?, into incoming: inout Incoming) {
        guard title.type == .tv else { return }
        var positions: [RemotePlays.Position] = []
        defer { incoming.positions += positions }
        do {
            incoming.states += try Self.projectedSeason(document, titleDocument: titleDocument,
                                                        now: Date()) { titleJSON, seasonJSON, now in
                let states = try SyncCore.seasonState(title: titleJSON, season: seasonJSON, now: now)
                positions += states.compactMap { number, state -> RemotePlays.Position? in
                    guard let episode = Int(number), let resume = state.resume else { return nil }
                    return remotePosition(resume, title: title, season: season, episode: episode)
                }
                return states
            }
        } catch {
            DenLog.shared.error(.library, "library v4: season projection outcome=core_failed")
        }
    }

    /// The production season adapter with its shared-core boundary injectable so tests can count the real call site.
    static func projectedSeason(_ document: LibraryDocument, titleDocument: LibraryDocument?, now: Date,
                                project: (JSONValue?, JSONValue?, Date) throws -> [String: SyncCore.EpisodeProjection])
        throws -> [EpisodeState] {
        guard let title = document.title, let season = document.season,
              title.type == .tv, let episodes = document.body["episodes"]?.object else { return [] }
        let states = try project(titleDocument?.json, document.json, now)
        var projected: [EpisodeState] = []
        for number in episodes.keys {
            guard let episode = Int(number), let state = states[number] else { continue }
            func stampTime(_ value: JSONValue?) -> Int64 {
                Int64(value?.array?.first?.number ?? 0)
            }
            let register = episodes[number]?.object
            let inactiveAt = max(stampTime(register?["cleared"]?.array?.dropFirst().first),
                                 max(stampTime(document.body["seasonReset"]),
                                     stampTime(titleDocument?.body["episodesReset"])))
            projected.append(Self.projected(state, series: title.id, season: season, episode: episode,
                                             inactiveAt: inactiveAt))
        }
        return projected
    }

    private static func projected(_ state: SyncCore.EpisodeProjection, series: Int, season: Int,
                                  episode: Int, inactiveAt: Int64) -> EpisodeState {
        let at = state.resume?.at.t ?? state.watchedAt ?? 0
        var projected = EpisodeState(series: MediaIdentifier(series, .tv), season: season, episode: episode)
        if let resume = state.resume {
            projected.progress = resume.value; projected.progressAt = TitleRow.date(resume.at.t)
            projected.seconds = resume.seconds
        } else if state.watched {
            projected.progress = 1; projected.progressAt = TitleRow.date(at)
        } else if inactiveAt > 0 {
            projected.unwatchedAt = TitleRow.date(inactiveAt)
        }
        return projected
    }

    /// A settings row that is really a journalled event carries state, not settings: recover the projection
    /// first, so a writer that stopped between writes doesn't lose it.
    private func absorb(_ settingsRow: SettingsRow, from row: WireRow, into incoming: inout Incoming) async {
        // Ignore retired legacy library-v4 download queue / lease rows after the durable-jobs cutover.
        if settingsRow.name.hasPrefix("download:") || settingsRow.name == "download-lease" {
            return
        }
        guard let event = TrackerEvent.from(row) else { incoming.settings.append(settingsRow); return }
        switch event.after {
        case .title(let title):
            let id = MediaIdentifier(title.title.id, title.title.type)
            if let record = LibraryRecord.from(title, local: await store.item(id)) { incoming.records.append(record) }
        case .episode(let episode):
            if let state = EpisodeState(row: episode) { incoming.states.append(state) }
        case .settings, .watch, .receipt, .document: break
        }
    }
}
