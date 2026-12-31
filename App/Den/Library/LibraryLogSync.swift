import CryptoKit
import DenKit
import DenLibraryClient
import Foundation
// swiftlint:disable file_length

/// Runs the library record log (Den Web epic P2) for the app: the library key from the iCloud Keychain — so the
/// user's Apple TVs share one library — a device id per installation, and when to sync: on every foreground,
/// and a few seconds after the library changes (`scheduleSync`).
@MainActor
// swiftlint:disable:next type_body_length
final class LibraryLogSync {
    typealias FixedRuntimeOpening = @MainActor (
        _ library: LibraryModel, _ key: Data, _ statePath: String, _ trackerFeed: LibraryLog.TrackerFeed
    ) async throws -> RemoteLibrarySync

    /// Standalone/test constructions retain the historical behavior. A `ProfileSession` explicitly toggles this
    /// when it attaches or leaves the active household slot.
    private var profileRuntimeActive = true
    var isProfileRuntimeActive: Bool { profileRuntimeActive }
    private var profileRuntimeGeneration: UInt64 = 0
    var compatibilityAuthorityGeneration: UInt64 { profileRuntimeGeneration }
    private let library: LibraryModel
    private let episodes: EpisodeProgressStore?
    private let settings: (any SettingsSyncing)?
    let http: any HTTPClient
    let secure: any SecureStore
    private let defaults: UserDefaults
    /// Settings may live in a profile-specific suite while sync cursors/device state remain in household defaults.
    /// Observe the former without moving any persistence keys out of the latter.
    private let notificationDefaults: UserDefaults
    /// Every writer in this process receives this installation-owned identity seam, even when its data lives in
    /// a profile-specific defaults suite. Aliases keep pre-migration local stamps out of remote tracker delivery.
    private let deviceIdentity: LibraryDeviceIdentityProvider
    /// nil is the household library, whose key lifecycle remains in Keychain. A persistent profile receives its
    /// owner-managed directory key here and can neither mint, join nor rotate a library on its own.
    private let fixedLibraryKey: String?
    /// Profile logs share the installation device id but keep every other local cursor/fence outside household
    /// defaults. The stable directory id is safe to use here; no key material is persisted in UserDefaults.
    private let persistenceNamespace: String?
    /// Wire 5 is a household topology capability, not a row encoding. Ordinary profile libraries remain v4.
    private let wireVersion: Int
    /// Fixed-key profile/companion logs use the same runtime as the iOS client. Household logs retain their
    /// Keychain lifecycle, move/recovery orchestration, and are therefore constructed directly below.
    private var fixedRuntime: RemoteLibrarySync?
    var managesHouseholdKeyLifecycle: Bool { fixedLibraryKey == nil }
    /// Where the log's state lives; nil turns syncing off (UI tests, previews).
    let statePath: String?
    private var log: LibraryLog?
    /// The open of `log` in flight, and the key it opens.
    private struct Opening {
        let key: String
        let generation: UInt64
        let id: UUID
        let task: Task<LibraryLog?, Never>
    }
    private var opening: Opening?
    /// Kept injectable so the production off-main SQLite boundary can be suspended deterministically in lifecycle
    /// tests. Fixed runtimes open inactive and gain model/write authority only after this host accepts their exact
    /// activation generation.
    private let openFixedRuntime: FixedRuntimeOpening
    /// The assistant queue's drainer for the library `logKey` names, kept so its pruning schedule survives a poll.
    private var assistant: (key: String, drainer: AssistantDrainer)?
    private var playbackReceipts: (key: String, drainer: PlaybackReceiptDrainer)?
    /// The reporters of this TV's Play on TV requests for the library `logKey` names, kept so the household queue,
    /// the assistant queue and the player a request is routed to share one reporter per request.
    private var playResultsCache: (key: String, results: PlayResults)?
    /// The same for the projection publisher.
    private var publisher: (key: String, publisher: AssistantPublisher)?
    #if DEBUG
    /// Deterministic production-view failure/recovery seam used only by the `--uitesting` app process.
    var assistantConnectionsFixture: (@MainActor () async -> AssistantConnections?)?
    #endif
    /// The key `log` was opened with. A different one in the Keychain — this TV's rekey, or another TV's through
    /// iCloud — is a different library.
    private var logKey: String?
    /// The key lookup in flight: concurrent callers share it rather than each recovering or minting one.
    private var resolving: Task<String?, Never>?
    private var resolvingGeneration: UInt64?
    /// A key reset or join is moving the library (`move`): a pending move is then this one, not one to settle.
    var isMoving = false
    /// After this TV reset the library key: where the recovery code (den-spec recovery-code §9) offers a
    /// new one, since the old code wrapped the old key.
    var onKeyReset: (@MainActor () -> Void)?
    private var scheduled: Task<Void, Never>?
#if DEBUG
    /// Deterministic app-test seam for the production debounce task. Production builds always use `Task.sleep`.
    var scheduledSleepForTesting: (@Sendable (Duration) async throws -> Void)?
    private(set) var deliveryRoundsForTesting = 0
    var hasScheduledWorkForTesting: Bool { scheduled != nil || syncAgain || pendingSince != nil }
#endif
    /// A fixed-key pass is owned here so leaving a profile cancels its old authority before it can push.
    private var fixedSyncTask: Task<Int, Never>?
    /// When the oldest change not yet synced was made.
    private var pendingSince: ContinuousClock.Instant?
    private var isSyncing = false
    /// A scheduled sync came due while one ran (`scheduleSync`).
    private var syncAgain = false
    /// Mirrors the exact current log's terminal 426 into this host so timers and auxiliary production roots cannot
    /// reopen work after the protocol actor has stopped its own routes. A different key or newer host starts fresh.
    private var compatibilityBlocked = false
    /// Launch waits on the first sync, so its steps are timed; later syncs aren't, or every poll would log a line.
    private var timedFirstSync = false
    /// The synced settings as last seen. Most writes to defaults are not preferences, and comparing against this
    /// is what tells the two apart without a full sync to find out.
    private var lastSyncedSettings: [String: [String: ConfigValue?]]?
    /// The devices that hold the library, which the settings bridge keeps in step with the log's `devices` group.
    var devices: LibraryDevices?
    /// Runs once at the start of each sync, before the log is read: work too slow for every settings read, such as
    /// checking a held server again.
    var beforeSync: (@MainActor () async -> Void)?
    /// Builds a provider transport from the credential held in sealed tracker settings.
    var tracker: (@MainActor (LibraryTrackerConnection) -> (any WatchTracker)?)?
    /// The library's format after each sync.
    var onFormat: (@MainActor (LibraryFormat, _ profiles: ProfileDirectoryState) -> Void)?
    /// The SIMKL list removals the removals latch holds after each sync, for Settings to list and approve (v3 §6).
    var onHeldRemovals: (@MainActor (HeldRemovals) -> Void)?
    /// What a recovery reconcile says once: a code changed or ended on another device, or a make here didn't finish.
    var onRecoveryNotice: (@MainActor (String) -> Void)?
    /// The log's generation changes the last recovery reconcile followed.
    private var recoveryGenerations = 0
    /// What other devices of this library are playing, as of the last sync (a player pauses for a newer one).
    private(set) var remotePlays = RemotePlays()
    /// Whether the last sync left work only another sync finishes: local rows not delivered (a failed push, a pull
    /// that didn't reach the head), or a tracker delivery pass that had work to see through. True until a sync has
    /// run, and while one that started never finished.
    private(set) var leftWork = true
    /// When the last sync finished, by `clock`.
    private var lastSyncedAt: ContinuousClock.Instant?
    /// The time, for the reconciliation poll's quiet interval; a test moves it.
    var clock: @MainActor () -> ContinuousClock.Instant = { .now }
    /// How long the reconciliation poll goes without a sync when nothing asks for one. What only time brings due —
    /// a lease another device stopped renewing (ten minutes), a refused start's recheck (ten), the daily recovery
    /// reconcile — is caught by this; everything else (another device's write, a local edit, a retry) asks for one.
    static let quietInterval = Duration.seconds(5 * 60)

    private static let debounce = Duration.seconds(5)
    /// Caps a continuous burst of unrelated writes. Playback itself saves once per 30 s now, so an ordinary
    /// periodic position waits only for the five-second debounce; first play, pause and resume bypass it.
    private static let maxWait = Duration.seconds(15)

    init(library: LibraryModel, episodes: EpisodeProgressStore? = nil, settings: (any SettingsSyncing)? = nil,
         http: any HTTPClient, statePath: String?,
         secure: any SecureStore = AppSecrets.secureStore, defaults: UserDefaults = .standard,
         notificationDefaults: UserDefaults? = nil,
         deviceIdentity: LibraryDeviceIdentityProvider? = nil,
         fixedLibraryKey: Data? = nil, persistenceNamespace: String? = nil,
         wireVersion: Int = LibraryLogClient.wireVersion,
         fixedRuntimeOpening: FixedRuntimeOpening? = nil) {
        self.library = library
        self.episodes = episodes
        self.settings = settings
        self.http = http
        self.statePath = statePath
        self.secure = secure
        self.defaults = defaults
        self.notificationDefaults = notificationDefaults ?? defaults
        let resolvedDeviceIdentity = deviceIdentity ?? { LibraryDeviceIdentity.resolution(in: defaults) }
        self.deviceIdentity = resolvedDeviceIdentity
        self.fixedLibraryKey = fixedLibraryKey?.base64EncodedString()
        self.persistenceNamespace = persistenceNamespace
        self.wireVersion = wireVersion
        self.openFixedRuntime = fixedRuntimeOpening ?? { library, key, statePath, trackerFeed in
            try await RemoteLibrarySync.open(
                library: library, http: http, edgeURL: DenEdge.baseURL(), libraryKey: key,
                deviceIdentity: resolvedDeviceIdentity, statePath: statePath,
                episodes: episodes.map(EpisodeProgressLogBridge.init), settings: settings,
                trackerFeed: trackerFeed, wireVersion: wireVersion, initiallyActive: false
            )
        }
        // A preference changed (here, or applied from iCloud) goes out like a library change. Most writes to
        // defaults aren't preferences, though — an episode mark persisting itself, a dismissal, a cache note —
        // and scheduling on all of them meant a device that writes defaults every few seconds never stopped
        // syncing, each pass staging the whole library. Only the keys the settings are read from are looked at
        // (`SettingsLogBridge.observedDefaultsKeys`), with no Keychain read; the settings themselves (about nine
        // Keychain reads) are read only when one of those moved. UserDefaults has no per-key change hook that works
        // for these dotted names (KVO reads a dot as a key path), so the general notification is filtered here.
        // A synced secret written through the app's secret store is the other way a setting changes.
        guard settings != nil, statePath != nil else { return }
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
                                               object: self.notificationDefaults,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncedDefaultsMayHaveChanged() }
        }
        NotificationCenter.default.addObserver(forName: CachingSecureStore.didChange, object: secure as AnyObject,
                                               queue: .main) { [weak self] note in
            guard let key = note.userInfo?["key"] as? SecretKey, SettingsLogBridge.observedSecrets.contains(key)
            else { return }
            MainActor.assumeIsolated { self?.scheduleSyncIfSettingsChanged() }
        }
    }

    /// The observed keys' values as last seen. nil before the first write, which is then checked in full.
    private var lastObservedDefaults: NSDictionary?
    /// How many times `settings()` was read to find out whether a setting changed: a test's view of the cost.
    private(set) var settingsChecks = 0

    private func syncedDefaultsMayHaveChanged() {
        guard profileRuntimeActive, settings != nil, statePath != nil else { return }
        var values: [String: Any] = [:]
        for key in SettingsLogBridge.observedDefaultsKeys { values[key] = notificationDefaults.object(forKey: key) }
        let snapshot = values as NSDictionary
        if let lastObservedDefaults, lastObservedDefaults.isEqual(snapshot) { return }
        lastObservedDefaults = snapshot
        scheduleSyncIfSettingsChanged()
    }

    func setProfileRuntimeActive(_ active: Bool) {
        if profileRuntimeActive, !active { profileRuntimeGeneration &+= 1 }
        profileRuntimeActive = active
        fixedRuntime?.setActive(active)
        guard !active else { return }
        opening?.task.cancel()
        opening = nil
        fixedSyncTask?.cancel()
        fixedSyncTask = nil
        resolving?.cancel()
        resolving = nil
        resolvingGeneration = nil
        scheduled?.cancel()
        scheduled = nil
        pendingSince = nil
    }

#if DEBUG
    func retireTestFixtureWork() async {
        let openingTask = opening?.task
        let resolvingTask = resolving
        let scheduledTask = scheduled
        let fixedTask = fixedSyncTask
        openingTask?.cancel()
        setProfileRuntimeActive(false)
        if let openingTask { _ = await openingTask.value }
        if let resolvingTask { _ = await resolvingTask.value }
        if let scheduledTask { await scheduledTask.value }
        if let fixedTask { _ = await fixedTask.value }
    }
#endif

    /// The library key to sync with: the one this TV holds; else a new library — but only on a TV that has never
    /// synced one. A TV with log state and no key lost its copy, and starting over would fork the library, so it
    /// waits for a key instead: another TV of the account brings it back through the Keychain, or this one joins a
    /// library (`join`). A failed Keychain read never mints: that would orphan the real key too.
    ///
    /// One lookup at a time: callers arriving while one runs share its answer.
    func resolveLibraryKey() async -> String? {
        let generation = profileRuntimeGeneration
        guard isCurrent(generation) else { return nil }
        if let resolving, resolvingGeneration == generation { return await resolving.value }
        let lookup = Task { await resolveOnce() }
        resolving = lookup
        resolvingGeneration = generation
        defer {
            if resolvingGeneration == generation {
                resolving = nil
                resolvingGeneration = nil
            }
        }
        let value = await lookup.value
        return isCurrent(generation) ? value : nil
    }

    private func resolveOnce() async -> String? {
        if let fixedLibraryKey { return fixedLibraryKey }
        switch secure.read(.libraryKey) {
        case .value(let key): return key
        case .failed:
            DenLog.shared.error(.library, "library key: the Keychain read failed — not syncing until it reads")
            return nil
        case .missing:
            DenLog.shared.info(.library, "library key: none in the Keychain")
        }
        if hadLibrary {
            DenLog.shared.error(.library, "library key missing on a TV that has synced — not starting a new library")
            return nil
        }
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString()
        return secure.set(key, for: .libraryKey) ? key : nil
    }

    func sync(waitForDisplay: Bool = false) async {
        let generation = profileRuntimeGeneration
        // The log syncs through den-edge; a build with no server keeps the library on this device alone.
        guard isCurrent(generation), DenEdge.isConfigured() else { return }
        var laps: Perf.Laps? = timedFirstSync ? nil : Perf.Laps("launch: household sync")
        timedFirstSync = true
        defer { laps?.finish() }
        await settlePendingHouseholdMove()
        laps?.lap("settle move")
        guard isCurrent(generation), !isSyncing, let log = await openLog(), isCurrent(generation) else { return }
        laps?.lap("open log")
        if await log.updateRequestBlocked {
            await enterUpdateRequired(log)
            return
        }
        isSyncing = true
        defer { syncFinished() }
        leftWork = true
        let recoveringUpdate = await log.updateRequired
        if !recoveringUpdate { await beforeSync?() }
        laps?.lap("before sync")
        guard isCurrent(generation) else { return }
        let pass = fixedRuntime == nil ? nil : Task { await log.sync() }
        fixedSyncTask = pass
        defer { fixedSyncTask = nil }
        var changed: Int
        if let pass {
            changed = await withTaskCancellationHandler {
                await pass.value
            } onCancel: {
                pass.cancel()
            }
        } else {
            changed = await log.sync()
        }
        laps?.lap("log sync (\(changed) changed)")
        guard isCurrent(generation) else { return }
        if await log.updateRequired {
            // The log's observer has already retired this host if the refusal came during this pass.
            if !compatibilityBlocked { await enterUpdateRequired(log) }
            return
        }
        compatibilityBlocked = false
        remotePlays = await log.remotePlaySnapshot()
        if await log.compactUnreadable() { changed += 1 }
        laps?.lap("remote plays + compact")
        // One time for both: the held removals read the documents the delivery pass read, and when it wrote none,
        // den-core's answer for the pass is theirs too (`LibraryLog.pendingTargets`).
        let now = Date()
        await deliver(log, now: now)
        laps?.lap("deliver")
        await publishHeldRemovals(log, now: now)
        onFormat?(await log.format(instanceWire: wireVersion), await log.profileDirectoryState)
        laps?.lap("removals + format")
        if changed > 0 { await library.refresh(waitForDisplay: waitForDisplay) }
        laps?.lap("library refresh")
        await reconcileHouseholdRecovery(log)
        laps?.lap("recovery")
        guard isCurrent(generation) else { return }
        let delivered = await log.lastSyncDeliveredAllLocalState
        let deliveryDue = await log.deliveryNeedsAnotherPass
        leftWork = await !log.moved && (!delivered || deliveryDue)
        lastSyncedAt = clock()
    }

    /// Whether the reconciliation poll should sync after a held read that found nothing new: this log left work for
    /// another sync, or none has run for `quietInterval`. While the player is up only left work counts — what time
    /// alone brings due waits for the player to close.
    func reconciliationDue(playing: Bool) -> Bool {
        guard !compatibilityBlocked, statePath != nil, !PlaybackFlags.librarySyncDisabled else { return false }
        if leftWork { return true }
        guard !playing, let lastSyncedAt else { return !playing }
        return clock() - lastSyncedAt >= Self.quietInterval
    }

    /// Push settings, then authenticate the exact stamped household value from den-edge. `sync()` intentionally
    /// swallows transport failures for ordinary background retry; this explicit gate must instead return false
    /// while the write is queued, ambiguous, conflicted, or only local.
    func syncAndConfirmPIN(_ stored: String) async -> Bool {
        guard ParentalControls.isHash(stored) else { return false }
        await sync()
        return await confirmPIN(stored)
    }

    func confirmPIN(_ stored: String) async -> Bool {
        guard ParentalControls.isHash(stored) else { return false }
        guard let log = await openLog() else { return false }
        return await log.confirmSettingDelivery(group: "keys", key: "parentalPIN", expected: .string(stored))
    }

    private func settlePendingHouseholdMove() async {
        guard managesHouseholdKeyLifecycle else { return }
        await settlePendingMove()
    }

    private func reconcileHouseholdRecovery(_ log: LibraryLog) async {
        guard managesHouseholdKeyLifecycle else { return }
        // A library den-edge refused to start has no recovery entries, and this TV no membership to read them with:
        // the read is a 403 on every sync until a pull finds the log.
        guard await log.startRefusedAt == nil else { return }
        await reconcileRecovery(log)
    }

    /// Retire only work owned by this host. The encrypted rows and queued local edits remain in `LibraryLog`; a
    /// newer build may reopen the same state and use its one authenticated recovery pass.
    private func enterUpdateRequired(_ log: LibraryLog) async {
        compatibilityBlocked = true
        scheduled?.cancel()
        scheduled = nil
        pendingSince = nil
        syncAgain = false
        leftWork = false
        assistant = nil
        playbackReceipts = nil
        publisher = nil
        remotePlays = RemotePlays()
        onHeldRemovals?(HeldRemovals())
        onFormat?(await log.format(instanceWire: wireVersion), await log.profileDirectoryState)
    }

    /// den-edge's recovery entries made to match the library (den-spec wire/recovery-code.md §7): at launch at most
    /// once a day, and after a generation change once this sync wrote the library back. Settings › Linked devices ›
    /// Recovery code reconciles again when it opens.
    private func reconcileRecovery(_ log: LibraryLog) async {
        let generations = await log.generationChanges
        guard let keeper = await recoveryKeeper(),
              generations != recoveryGenerations || keeper.dueAtLaunch() else { return }
        // A reconcile that did nothing (den-edge or the log not read to its head) leaves both triggers armed. A refused
        // member proof is an answer, not an outage: asked again on every sync it was a 403 every few seconds during
        // playback. It disarms both, so the next ask waits for a generation change, a different library key (a new
        // proof, whose day is its own) or the next day.
        guard let status = await keeper.reconcile() else {
            if keeper.refused != nil {
                recoveryGenerations = generations
                keeper.markReconciled()
            }
            return
        }
        recoveryGenerations = generations
        keeper.markReconciled()
        for notice in status.notices { onRecoveryNotice?(notice) }
    }

    /// The recovery code of the library this TV holds; nil with none open.
    func recoveryKeeper() async -> RecoveryKeeper? {
        guard !compatibilityBlocked, managesHouseholdKeyLifecycle else { return nil }
        guard let log = await openLog(), let key = logKey, let raw = Data(base64Encoded: key), raw.count == 32 else {
            return nil
        }
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: raw))
        return RecoveryKeeper(rows: log, client: RecoveryClient(http: http, baseURL: DenEdge.baseURL(), keys: keys),
                              libraryID: keys.id, device: deviceID, defaults: defaults)
    }

    /// Drains the assistant requests queued for the library this TV holds; nil with none open. On a
    /// household split into profiles this is the household's sync and `lists` Owner's: the household's queue, opened
    /// with its connection rows, applied to Owner's library and recorded in its applied row (den-spec assistant-v1 §15,
    /// profiles-v1 §4 and §6.1).
    func assistantDrainer(lists: LibraryLogSync? = nil, authority: String? = nil,
                          isCurrent: @escaping @MainActor () -> Bool = { true }) async -> AssistantDrainer? {
        guard !compatibilityBlocked, !PlaybackFlags.librarySyncDisabled, let log = await openLog(), let key = logKey,
              let raw = Data(base64Encoded: key), raw.count == 32 else { return nil }
        guard let (rows, rowsKey) = await assistantRows(log, key: key, lists: lists),
              let episodes = lists?.episodes ?? episodes else { return nil }
        let cacheKey = authority.map { rowsKey + ":" + $0 } ?? rowsKey
        if let assistant, assistant.key == cacheKey { return assistant.drainer }
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: raw))
        let drainer = AssistantDrainer(client: AssistantClient(http: http, baseURL: DenEdge.baseURL(), keys: keys),
                                       rows: rows,
                                       effects: AssistantTapPath(library: lists?.library ?? library, episodes: episodes,
                                                                 isCurrent: isCurrent),
                                       libraryID: keys.id, device: deviceID)
        assistant = (cacheKey, drainer)
        return drainer
    }

    /// Managed playback may finish after its browser page has gone. The household receipt is opened here, while
    /// its ordinary progress effect and replay row belong to Owner on a split household.
    func playbackReceiptDrainer(lists: LibraryLogSync? = nil, authority: String? = nil,
                                isCurrent: @escaping @MainActor () -> Bool = { true }) async
        -> PlaybackReceiptDrainer? {
        guard !compatibilityBlocked, !PlaybackFlags.librarySyncDisabled, let log = await openLog(), let key = logKey,
              let raw = Data(base64Encoded: key), raw.count == 32,
              let episodes = lists?.episodes ?? episodes else { return nil }
        let rows: any PlaybackReceiptRows
        var cacheKey = key
        if let lists {
            guard let owner = await lists.openLog(), let ownerKey = lists.logKey else { return nil }
            rows = SplitHouseholdPlaybackReceiptRows(household: log, owner: owner)
            cacheKey += ":" + ownerKey
        } else {
            rows = log
        }
        if let authority { cacheKey += ":" + authority }
        if let playbackReceipts, playbackReceipts.key == cacheKey { return playbackReceipts.drainer }
        guard await log.ensurePlaybackReceiptDropbox(http: http, baseURL: DenEdge.baseURL()) else { return nil }
        let effects = PlaybackReceiptTapPath(library: lists?.library ?? library, episodes: episodes)
        let drainer = await log.playbackReceiptDrainer(
            http: http, baseURL: DenEdge.baseURL(), rows: rows, effects: effects, isCurrent: isCurrent
        )
        playbackReceipts = (cacheKey, drainer)
        return drainer
    }

    func drainPlaybackReceipts(lists: LibraryLogSync? = nil, authority: String? = nil,
                               isCurrent: @escaping @MainActor () -> Bool = { true },
                               retry: Bool = false) async -> PlaybackReceiptDrainOutcome {
        guard let drainer = await playbackReceiptDrainer(
            lists: lists, authority: authority, isCurrent: isCurrent
        ) else { return isCurrent() ? .pending(.dropbox) : .cancelled }
        return await drainer.drainOutcome(retry: retry)
    }

    /// Where this TV's Play on TV requests report what became of them (den-spec play-results-v1), posted with the
    /// library's member proof; nil with no library open.
    func playResults() -> PlayResults? {
        guard !compatibilityBlocked, !PlaybackFlags.librarySyncDisabled, let key = logKey,
              let raw = Data(base64Encoded: key), raw.count == 32 else { return nil }
        if let playResultsCache, playResultsCache.key == key { return playResultsCache.results }
        let client = AssistantClient(http: http, baseURL: DenEdge.baseURL(),
                                     keys: LibraryWire.Keys(libraryKey: SymmetricKey(data: raw)))
        let results = PlayResults(post: { address, sealed in await client.postPlayResult(address: address, sealed: sealed) })
        playResultsCache = (key, results)
        return results
    }

    /// Drains the TV's own queue of assistant requests, the ones that play (den-spec assistant-v1 §16); nil with no
    /// library open. `effects` plays them, `lane` is this TV's own lane (§16 *TV lanes*), `awakeSince` is when Den last
    /// came to the foreground. `lists`: Owner's sync on a split household, as for `assistantDrainer`.
    func assistantTVDrainer(effects: any AssistantEffects, lane: @escaping () -> AssistantLane?,
                            awakeSince: @escaping () -> Date, lists: LibraryLogSync? = nil) async -> AssistantDrainer? {
        guard !compatibilityBlocked, !PlaybackFlags.librarySyncDisabled, let log = await openLog(), let key = logKey,
              let raw = Data(base64Encoded: key), raw.count == 32,
              let (rows, _) = await assistantRows(log, key: key, lists: lists) else { return nil }
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: raw))
        return AssistantDrainer(client: AssistantClient(http: http, baseURL: DenEdge.baseURL(), keys: keys),
                                rows: rows, effects: effects, libraryID: keys.id, device: deviceID, queue: .tv,
                                lane: lane, awakeSince: awakeSince, results: playResults())
    }

    /// The rows a drain checks against: this log's, or with `lists` the household's connections and Owner's applied
    /// row; and what names that pair, for the kept drainer.
    private func assistantRows(_ log: LibraryLog, key: String,
                               lists: LibraryLogSync?) async -> (any AssistantRows, String)? {
        guard let lists else { return (log, key) }
        guard let owner = await lists.openLog(), let ownerKey = lists.logKey else { return nil }
        return (SplitHouseholdAssistantRows(household: log, owner: owner), key + ":" + ownerKey)
    }

    /// Publishes the library's lists for the assistants that may read them; nil with none open. Kept,
    /// so what it last published survives a poll. On a household split into profiles this is the household's sync and
    /// `lists` Owner's: the connections are the household's rows, the lists Owner's (den-spec assistant-v1 §15).
    func assistantPublisher(lists: LibraryLogSync? = nil) async -> AssistantPublisher? {
        guard !compatibilityBlocked, !PlaybackFlags.librarySyncDisabled, let log = await openLog(), let key = logKey,
              let raw = Data(base64Encoded: key), raw.count == 32 else { return nil }
        var source: any AssistantProjectionSource = log
        var cacheKey = key
        if let lists {
            guard let owner = await lists.openLog(), let ownerKey = lists.logKey else { return nil }
            source = SplitHouseholdProjectionSource(household: log, owner: owner)
            cacheKey += ":" + ownerKey
        }
        guard let episodes = lists?.episodes ?? episodes else { return nil }
        if let publisher, publisher.key == cacheKey { return publisher.publisher }
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: raw))
        let created = AssistantPublisher(client: AssistantClient(http: http, baseURL: DenEdge.baseURL(), keys: keys),
                                         source: source, libraryID: keys.id, layouts: { episodes.projectionLayoutSource() })
        publisher = (cacheKey, created)
        return created
    }

    /// The assistants connected to this library, from its sealed grants and read rows (Settings › Assistants); nil
    /// with none open.
    func assistantConnections() async -> AssistantConnections? {
        #if DEBUG
        if let assistantConnectionsFixture { return await assistantConnectionsFixture() }
        #endif
        guard !compatibilityBlocked, !PlaybackFlags.librarySyncDisabled, let log = await openLog() else { return nil }
        return await log.assistantConnections(now: Date())
    }

    /// Revoke an assistant's grant: this TV refuses it at once, and the library row goes out to the other devices.
    func revokeAssistantGrant(_ grant: String) async -> Bool {
        guard !compatibilityBlocked, let log = await openLog() else { return false }
        let revoked = await log.revokeAssistantGrant(grant, now: Date())
        scheduleSync()
        return revoked
    }

    /// Until another device writes to the library, for up to `wait` seconds (`LibraryLog.waitForChanges`). With no
    /// library to sync nothing is asked: `.unheld`.
    func waitForChanges(wait: Int) async -> HeldPoll.Outcome {
        guard !compatibilityBlocked, !PlaybackFlags.librarySyncDisabled,
              let log = await openLog() else { return .unheld }
        return await log.waitForChanges(wait: wait)
    }

    /// One delivery pass per connected tracker account. A read-only library delivers nothing.
    private func deliver(_ log: LibraryLog, now: Date) async {
#if DEBUG
        deliveryRoundsForTesting += 1
#endif
        await log.startDeliveryRound()
        // A profile-aware household holds no tracker accounts or receipts: each profile delivers from its own library.
        guard let tracker, await log.switchFailure == nil, await !log.profileAwareHousehold else { return }
        for connection in await log.trackerConnections() {
            guard let transport = tracker(connection) else { continue }
            _ = await log.deliverV4(provider: connection.provider, account: connection.account,
                                    tracker: transport, device: deviceID, now: now)
        }
    }

    private func publishHeldRemovals(_ log: LibraryLog, now: Date = Date()) async {
        guard let onHeldRemovals else { return }
        guard let connection = await log.trackerConnections().first(where: { $0.provider == TrackerID.simkl.rawValue }) else {
            onHeldRemovals(HeldRemovals())
            return
        }
        onHeldRemovals(await log.heldRemovals(provider: connection.provider, account: connection.account, now: now))
    }

    /// A person approved the held SIMKL removals they were shown: written to the library by compare-and-set, then a
    /// sync so the next pass decides them. False when the row changed meanwhile; the list is read again.
    func approveHeldRemovals(_ held: HeldRemovals) async -> Bool {
        guard let log = await openLog(),
              let connection = await log.trackerConnections().first(where: { $0.provider == TrackerID.simkl.rawValue })
        else { return false }
        let approved = await log.approveRemovals(provider: connection.provider, account: connection.account, held)
        if !approved { await publishHeldRemovals(log) }
        scheduleSync()
        return approved
    }

    /// Moves the library to a new key, so a device unlinked earlier, which still holds the old
    /// key, has nothing left to read or write: every document, delivery receipt and setting goes up to the new key's
    /// log, then the old log is deleted (`move`). Paired devices lose the library with it and pair again; other TVs on
    /// this iCloud account follow through the Keychain once it's done. False when nothing moved.
    func rekey() async -> Bool {
        guard managesHouseholdKeyLifecycle, statePath != nil,
              case .value(let old) = secure.read(.libraryKey), Data(base64Encoded: old)?.count == 32
        else { return false }
        await sync()
        guard let source = await openLog(), case .absent = await source.profileDirectoryState else {
            DenLog.shared.notice(.library, "legacy key reset refused: the household is profile-aware")
            return false
        }
        let fresh = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString()
        guard await move(from: old, to: fresh, joining: false) else { return false }
        onKeyReset?()
        DenLog.shared.info(.library, "library moved to a new key")
        return true
    }

    /// Moves this TV into another device's library (#12 phase 2), given the key its pairing handed over: every document,
    /// receipt and setting of this TV's library is merged into the joined one, and this TV's old log is deleted, as a
    /// rekey's is (`move`). A TV with no library yet just takes the joined one. Other TVs on this iCloud account
    /// follow through the Keychain. False when the Keychain can't be read or nothing moved.
    func join(libraryKey: Data) async -> Bool {
        guard managesHouseholdKeyLifecycle, statePath != nil, libraryKey.count == 32 else { return false }
        let joined = libraryKey.base64EncodedString()
        switch secure.read(.libraryKey) {
        case .value(let old):
            guard joined != old else { return true }
            await sync()
            let log = await openLog()
            let (moved, startRefused) = (await log?.moved == true, await log?.startRefusedAt != nil)
            if moved || startRefused {
                // A reset on another device moved the library away, or den-edge never started it: there is nothing on
                // den-edge to carry or end. This TV's own titles go up with the joined library's first sync, or stay here
                // when that is a household with profiles, which holds none.
                guard adopt(joined, restoring: old) else { return false }
                await sync()
            } else {
                guard await move(from: old, to: joined, joining: true) else { return false }
            }
        case .missing:
            guard adopt(joined, restoring: nil) else { return false }
            await sync()
        case .failed:
            DenLog.shared.error(.library, "join: the Keychain read failed — not switching libraries")
            return false
        }
        DenLog.shared.info(.library, "joined another device's library")
        return true
    }

    /// Stores `key` as the library key. It must read back before an old log goes — a key that didn't stick would
    /// strand the library — so one that doesn't puts `previous` back.
    func adopt(_ key: String, restoring previous: String?) -> Bool {
        guard managesHouseholdKeyLifecycle else { return false }
        if secure.set(key, for: .libraryKey), case .value(let stored) = secure.read(.libraryKey), stored == key { return true }
        DenLog.shared.error(.library, "library key: the new key didn't read back from the Keychain — keeping the old one")
        secure.set(previous, for: .libraryKey)
        return false
    }

    /// Each change pushes the sync back, so a burst of edits goes up as one batch — but never by more than a
    /// minute: a playing movie saves its progress every few seconds, and would otherwise hold every change back
    /// until it stopped.
    /// Schedule a sync only when a setting that actually syncs has changed.
    ///
    /// The defaults observer fires on every write, and almost none of them are preferences. Library and episode
    /// edits reach the sync through their own `onChange` hooks, so ignoring the rest loses nothing — while
    /// acting on all of them kept a full library sync running every few seconds on an idle device.
    private func scheduleSyncIfSettingsChanged() {
        guard profileRuntimeActive, let settings, statePath != nil else { return }
        let generation = profileRuntimeGeneration
        settingsChecks += 1
        Task { [weak self] in
            let current = await settings.settings()
            guard let self, self.isCurrent(generation) else { return }
            guard let last = lastSyncedSettings else {
                // No baseline yet, and this write may itself be the change: take one and sync once.
                lastSyncedSettings = current
                scheduleSync()
                return
            }
            guard last != current else { return }
            lastSyncedSettings = current
            scheduleSync()
        }
    }

    /// `immediately` skips the debounce: a play, pause or resume is one write another device is waiting to show.
    func scheduleSync(immediately: Bool = false) {
        guard profileRuntimeActive, !compatibilityBlocked,
              !PlaybackFlags.librarySyncDisabled, statePath != nil else { return }
        let generation = profileRuntimeGeneration
        let now = ContinuousClock.now
        let first = pendingSince ?? now
        pendingSince = first
        scheduled?.cancel()
        let wait = immediately ? .zero : min(Self.debounce, max(.zero, first + Self.maxWait - now))
#if DEBUG
        let scheduledSleepForTesting = scheduledSleepForTesting
#endif
        scheduled = Task { [weak self] in
#if DEBUG
            if let scheduledSleepForTesting {
                try? await scheduledSleepForTesting(wait)
            } else {
                try? await Task.sleep(for: wait)
            }
#else
            try? await Task.sleep(for: wait)
#endif
            guard self?.isCurrent(generation) == true else { return }
            self?.pendingSince = nil
            // Hand the timer off before syncing. This task both waits AND runs the sync, so while it was
            // still held in `scheduled` the next `scheduleSync()` cancelled the sync's own in-flight
            // request — and the sync's inputs are what schedule it: a progress write and the UserDefaults
            // change it causes both land here. A playing title therefore cancelled its own push over and
            // over (seen as `pull failed: unreachable`, actually URLError -999), starving it indefinitely.
            // From here the work is running, not waiting, and `isSyncing` already prevents overlap.
            self?.scheduled = nil
            // A sync already running may have staged its rows before this write: run once more after it, rather
            // than leave a play or pause waiting for the next trigger.
            guard self?.isSyncing != true else { self?.syncAgain = true; return }
            await self?.sync()
        }
    }

#if DEBUG
    /// Waits for the currently scheduled timer to hand off to the sync path. Unlike the quiescence helper below,
    /// this returns while an already-running sync is still held, so a test can prove the overlap rerun is armed.
    func scheduledTimerFiredForTesting() async {
        await scheduled?.value
    }

    /// Joins every task spawned by the production scheduler, including the immediate rerun requested by an
    /// overlapping save. Tests use this instead of waiting for a wall-clock deadline.
    func scheduledSyncFinishedForTesting() async {
        while let task = scheduled {
            await task.value
        }
        while isSyncing || syncAgain {
            await Task.yield()
            if let task = scheduled { await task.value }
        }
        if let task = scheduled { await task.value }
    }
#endif

    private func syncFinished() {
        isSyncing = false
        guard syncAgain else { return }
        syncAgain = false
        scheduleSync(immediately: true)
    }

    func openLog() async -> LibraryLog? {
        let generation = profileRuntimeGeneration
        guard isCurrent(generation), let statePath,
              let base64 = await resolveLibraryKey(), isCurrent(generation),
              let raw = Data(base64Encoded: base64),
              raw.count == 32 else { return nil }
        if let log, logKey == base64 { return log }
        // Opening reads the whole state table off the main actor, so callers can arrive while it runs: they share
        // the one open rather than each opening the same table.
        if let opening, opening.key == base64, opening.generation == generation {
            return await opening.task.value
        }
        log = nil
        compatibilityBlocked = false
        let id = UUID()
        let task = Task {
            await self.open(raw: raw, base64: base64, statePath: statePath, generation: generation)
        }
        opening = Opening(key: base64, generation: generation, id: id, task: task)
        defer { if opening?.id == id { opening = nil } }
        return await task.value
    }

    /// A short-lived profile administration client shares this household authority but not its protocol actor.
    /// Promote its terminal compatibility answer before returning the operation failure to the UI.
    func rememberUpdateRequired(_ minimum: Int?, for expectedLibraryID: String? = nil,
                                generation expectedGeneration: UInt64? = nil) async {
        guard expectedGeneration == nil || profileRuntimeGeneration == expectedGeneration else { return }
        // A minimum this host already speaks refused only the older wire that client used: updating changes nothing.
        if let minimum, minimum <= wireVersion { return }
        guard let log = await openLog() else { return }
        guard expectedLibraryID == nil || log.libraryID == expectedLibraryID else { return }
        await log.rememberUpdateRequired(minimum)
    }

    private func open(raw: Data, base64: String, statePath: String, generation: UInt64) async -> LibraryLog? {
        do {
            guard isCurrent(generation) else { return nil }
            let library = self.library
            var feed = LibraryLog.TrackerFeed(since: trackerPushSince) { intents in await library.pushFromLog(intents) }
            feed.reconcileEvents = { pushes in await library.pushOutbox?.reconcileEvents(pushes) }
            feed.wantsEvents = { await library.pushOutbox?.hasConnectedTracker ?? false }
            let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: raw))
            let opened: LibraryLog?
            if fixedLibraryKey != nil {
                let runtime = try await openFixedRuntime(library, raw, statePath, feed)
                // It was deliberately constructed inactive, so discarding it must not touch the shared model:
                // a newer activation may already own that model by the time this cancellation-ignoring open lands.
                guard isCurrent(generation) else { return nil }
                fixedRuntime = runtime
                runtime.onUpdateRequired = { [weak self, weak runtime] _ in
                    guard let runtime else { return }
                    self?.receiveUpdateRequired(from: runtime, generation: generation)
                }
                runtime.setActive(true)
                opened = runtime.openLog()
            } else {
                let client = LibraryLogClient(http: http, baseURL: DenEdge.baseURL(), keys: keys,
                                              wireVersion: wireVersion)
                opened = try await LibraryLog.opening(
                    store: library.store, episodes: episodes.map(EpisodeProgressLogBridge.init),
                    settings: settings, client: client, keys: keys, device: deviceID,
                    localDeviceIDs: deviceIdentity().localIDs, statePath: statePath, trackerFeed: feed)
                guard isCurrent(generation) else { return nil }
            }
            log = opened
            logKey = base64
            if fixedRuntime == nil, let opened {
                await opened.observeUpdateRequired { [weak self, weak opened] _ in
                    guard let opened else { return }
                    await self?.receiveUpdateRequired(from: opened, generation: generation)
                }
            }
            defaults.set(keys.id, forKey: namespaced(Self.libraryIDKey))
            guard isCurrent(generation) else { return nil }
            return opened
        } catch {
            if !Task.isCancelled {
                DenLog.shared.error(.library, "library log state unavailable — not syncing: \(error)")
            }
        }
        return nil
    }

    private func receiveUpdateRequired(from source: RemoteLibrarySync, generation: UInt64) {
        guard isCurrent(generation), fixedRuntime === source else { return }
        compatibilityBlocked = true
        scheduled?.cancel()
        scheduled = nil
        pendingSince = nil
        syncAgain = false
        leftWork = false
        assistant = nil
        playbackReceipts = nil
        publisher = nil
        remotePlays = RemotePlays()
        onHeldRemovals?(HeldRemovals())
        onFormat?(.init(version: wireVersion, updateRequired: true), .absent)
    }

    private func receiveUpdateRequired(from source: LibraryLog, generation: UInt64) async {
        guard isCurrent(generation), log === source else { return }
        await enterUpdateRequired(source)
    }

    /// The household control-plane projection after the latest completed pull. Persistent profile logs normally
    /// answer `.absent`; callers use this on the separately retained household sync before opening any profile key.
    func currentProfileDirectorySnapshot() async -> ProfileDirectorySnapshot {
        guard let log = await openLog() else { return ProfileDirectorySnapshot(state: .absent, generation: nil) }
        return await log.profileDirectorySnapshot
    }

    /// The titles an Owner approved for one Kid, as the household control log last delivered them and den-core
    /// validated them against the live directory. Empty when the log is unavailable: no evidence is no approval.
    func approvedTitles(forKid kid: String) async -> Set<MediaIdentifier> {
        guard let log = await openLog() else { return [] }
        return await log.approvedTitles(forKid: kid)
    }

    /// One Kid's approvals only when the latest transport pass reached the authenticated head. Callers compare the
    /// accompanying directory snapshot before replacing live presentation authority.
    func authenticatedKidTitleApprovals(forKid kid: String) async -> AuthenticatedKidTitleApprovals? {
        guard let log = await openLog() else { return nil }
        return await log.authenticatedKidTitleApprovals(kid: kid)
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        profileRuntimeActive && profileRuntimeGeneration == generation && !Task.isCancelled
    }

    /// When this TV began sending other devices' edits to the trackers: only later edits go, so the log's history
    /// isn't replayed into the trackers.
    private var trackerPushSince: Date {
        let key = namespaced(Self.trackerPushSinceKey)
        if let stored = defaults.object(forKey: key) as? Date { return stored }
        let now = Date()
        defaults.set(now, forKey: key)
        return now
    }

    private static let trackerPushSinceKey = "den.libraryLog.trackerPushSince"

    /// The id of the library this TV last opened. Not secret, and in UserDefaults rather than beside the log state
    /// in Caches, which tvOS may purge: a purge must never let a TV that lost its key start a second library.
    private static let libraryIDKey = "den.libraryLog.libraryID"

    /// Whether this TV has ever opened a library: its id remembered, or log state on disk.
    private var hadLibrary: Bool {
        if defaults.string(forKey: namespaced(Self.libraryIDKey)) != nil { return true }
        guard let statePath else { return false }
        return FileManager.default.fileExists(atPath: statePath)
    }

    /// 16 random hex characters, made once per installation: the tie-break between two devices' edits.
    var deviceID: String {
        deviceIdentity().id
    }

    var localDeviceIDs: Set<String> { deviceIdentity().localIDs }

    private func namespaced(_ key: String) -> String {
        persistenceNamespace.map { "\(key).profile.\($0)" } ?? key
    }

    /// The log's state file, beside the library database: in Application Support, else in Caches, as the library
    /// store does. The Apple TV refuses Application Support, and with no path the log never synced at all. A purge
    /// of Caches costs only a re-read of the log.
    static func statePath() -> String? {
        let candidates: [(name: String, directory: FileManager.SearchPathDirectory)] =
            [("Application Support", .applicationSupportDirectory), ("Caches", .cachesDirectory)]
        for candidate in candidates {
            do {
                return try FileManager.default.url(for: candidate.directory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
                    .appendingPathComponent("den-library-log.sqlite").path
            } catch {
                DenLog.shared.notice(.library, "no \(candidate.name) directory for the library log: \(error)")
            }
        }
        DenLog.shared.error(.library, "the library log has nowhere to keep its state — it won't sync")
        return nil
    }
}

extension LibraryLogSync {
    /// Compatibility name retained for app tests and settings code while ownership lives in DenKit.
    typealias PendingMove = LegacyLibraryMove

    /// A move is held (`libraryKeyHeld`): its outcome is unknown, and its key is kept on this TV.
    var heldMove: Bool {
        managesHouseholdKeyLifecycle
            ? (LegacyLibraryMoveJournal(secure: secure).held().map { !$0.isEmpty } ?? true)
            : false
    }

    /// The held moves, oldest first; nil when they can't be read, and are then left in place, never overwritten: they
    /// may hold the only key to a library.
    static func held(_ secure: any SecureStore) -> [PendingMove]? {
        LegacyLibraryMoveJournal(secure: secure).held()
    }

    /// Keep `moves` as the held ones (none clears them). False when they couldn't be kept.
    @discardableResult
    static func keepHeld(_ moves: [PendingMove], in secure: any SecureStore) -> Bool {
        LegacyLibraryMoveJournal(secure: secure).keepHeld(moves)
    }

    static func pending(_ secure: any SecureStore) -> PendingMove? {
        LegacyLibraryMoveJournal(secure: secure).pending()
    }

    /// Keep `pending`, or clear it with nil. False when it couldn't be kept, and a move must then not start.
    @discardableResult
    static func keep(_ pending: PendingMove?, in secure: any SecureStore) -> Bool {
        LegacyLibraryMoveJournal(secure: secure).keepPending(pending)
    }
}
