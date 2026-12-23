import CryptoKit
import DenKit
import Foundation

/// One fixed-key profile activity runtime owned by a paired household session.
///
/// The profile key never crosses this module seam. Callers identify the runtime by its display-safe choice and
/// key version, while ``RemoteLibrarySync`` retains the exact authenticated key used to address the wire-v4 log.
@MainActor
final class PairedProfileActivityRuntime {
    let choice: PairedProfileChoice
    let keyVersion: Int
    let library: LibraryModel
    private(set) var episodes: EpisodeLibraryModel?
    let playbackSettings: PairedPlaybackSettings
    let metadata: PairedTitleMetadataResolver
    let directory: URL
    let isVisitor: Bool

    struct OpenedActivity {
        let episodes: EpisodeLibraryModel
        let sync: RemoteLibrarySync
    }

    private var sync: RemoteLibrarySync?
    private let openActivity: @MainActor () async throws -> OpenedActivity
    private let restoredCompatibility: @Sendable () async -> RemoteLibrarySync.Result?
    private var openingTask: Task<OpenedActivity, any Error>?
    private var writesAuthorized = false
    private(set) var isActive = true
    var onUpdateRequired: (@MainActor (_ minimum: Int?) -> Void)? {
        didSet { sync?.onUpdateRequired = onUpdateRequired }
    }

    init(choice: PairedProfileChoice, keyVersion: Int, library: LibraryModel,
         playbackSettings: PairedPlaybackSettings, metadata: PairedTitleMetadataResolver,
         directory: URL, episodes: EpisodeLibraryModel? = nil, isVisitor: Bool = false,
         restoredCompatibility: @escaping @Sendable () async -> RemoteLibrarySync.Result? = { nil },
         openActivity: @escaping @MainActor () async throws -> OpenedActivity) {
        self.choice = choice
        self.keyVersion = keyVersion
        self.library = library
        self.playbackSettings = playbackSettings
        self.metadata = metadata
        self.directory = directory
        self.episodes = episodes
        self.isVisitor = isVisitor
        self.restoredCompatibility = restoredCompatibility
        self.openActivity = openActivity
    }

    @discardableResult
    func synchronize(waitForDisplay: Bool = false) async -> RemoteLibrarySync.Result {
        if isVisitor {
            guard isActive, !Task.isCancelled else { return .inactive }
            await library.refresh(waitForDisplay: waitForDisplay)
            return .completed(changed: 0)
        }
        guard await finishOpening(), let sync, isActive, !Task.isCancelled else { return .inactive }
        playbackSettings.requireFreshAuthorization()
        return await sync.sync(waitForDisplay: waitForDisplay)
    }

    func flushForKeyRotation() async -> Bool {
        guard !isVisitor else { return false }
        guard await finishOpening(), let sync, isActive, !Task.isCancelled else { return false }
        playbackSettings.requireFreshAuthorization()
        return await sync.flushForKeyRotation()
    }

    func compatibilityRequirement() async -> RemoteLibrarySync.Result? {
        guard !isVisitor, isActive, !Task.isCancelled else { return nil }
        if let sync { return await sync.compatibilityRequirement() }
        return await restoredCompatibility()
    }

    func setWritesAuthorized(_ authorized: Bool) {
        writesAuthorized = authorized
        library.setRuntimeWritable(authorized)
        episodes?.setRuntimeWritable(authorized)
    }

    func openEpisodesForPresentation() async -> EpisodeLibraryModel? {
        guard await finishOpening(), isActive, !Task.isCancelled else { return nil }
        return episodes
    }

    func assistantConnections(now: Date = Date()) async -> AssistantConnections? {
        guard !isVisitor else { return nil }
        guard isActive, !Task.isCancelled else { return nil }
        guard let sync else { return nil }
        return await sync.authenticatedAssistantConnections(now: now)
    }

    func authenticatedRemotePlays() async -> RemotePlays? {
        guard !isVisitor else { return nil }
        guard isActive, !Task.isCancelled else { return nil }
        guard let sync else { return nil }
        return await sync.authenticatedRemotePlays()
    }

    func playbackReceiptLog() -> LibraryLog? {
        guard !isVisitor else { return nil }
        guard isActive, !Task.isCancelled else { return nil }
        return sync?.openLog()
    }

    func revokeAssistantGrant(_ id: String, now: Date = Date()) async -> Bool {
        guard !isVisitor else { return false }
        guard isActive, !Task.isCancelled else { return false }
        guard let sync else { return false }
        return await sync.revokeAssistantGrant(id, now: now)
    }

    /// Fences in-flight transport and prevents a late result from publishing through the model.
    func deactivate() {
        guard isActive else { return }
        isActive = false
        openingTask?.cancel()
        library.onChange = nil
        episodes?.setRuntimeActive(false)
        playbackSettings.deactivate()
        metadata.deactivate()
        sync?.setActive(false)
    }

    /// Opens episode collections and their activity cursor only after the cached title library has been published.
    /// All callers join one owned task, so a control refresh cannot start a duplicate SQLite/log restore.
    private func finishOpening() async -> Bool {
        if isVisitor { return isActive && !Task.isCancelled }
        if sync != nil { return isActive && !Task.isCancelled }
        guard isActive, !Task.isCancelled else { return false }
        let task: Task<OpenedActivity, any Error>
        if let openingTask {
            task = openingTask
        } else {
            task = Task { @MainActor in try await openActivity() }
            openingTask = task
        }
        do {
            let opened = try await task.value
            guard isActive, !Task.isCancelled else {
                opened.sync.setActive(false)
                opened.episodes.setRuntimeActive(false)
                return false
            }
            episodes = opened.episodes
            episodes?.setRuntimeWritable(writesAuthorized)
            opened.sync.onUpdateRequired = onUpdateRequired
            guard isActive, !Task.isCancelled else {
                opened.sync.setActive(false)
                opened.episodes.setRuntimeActive(false)
                return false
            }
            sync = opened.sync
            openingTask = nil
            return true
        } catch {
            openingTask = nil
            return false
        }
    }
}

/// Visitor activity is durable only for one device-local visit. Tracker intent is discarded at the store boundary,
/// so no later caller can accidentally turn a local mutation into a household or provider write.
private struct PairedVisitorLibraryStore: LibraryStore {
    let base: any LibraryStore

    func item(_ id: MediaIdentifier) async -> LibraryRecord? { await base.item(id) }
    func upsert(_ item: LibraryRecord) async throws { try await base.upsert(item) }
    func allActive() async -> [LibraryRecord] { await base.allActive() }
    func activeRecords(unlessAt revision: Int?) async -> LibraryActiveRead {
        await base.activeRecords(unlessAt: revision)
    }
    func revision() async -> Int? { await base.revision() }
    func durableRevision() async -> Int? { await base.durableRevision() }
    func allIncludingTombstones() async -> [LibraryRecord] { await base.allIncludingTombstones() }
    func watchlist() async -> [LibraryRecord] { await base.watchlist() }
    func continueWatching() async -> [LibraryRecord] { await base.continueWatching() }
    func upsertAll(_ items: [LibraryRecord]) async throws -> Int { try await base.upsertAll(items) }
    func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws { try await base.upsert(item) }
    func trackerEvents() async throws -> [TrackerEvent] { [] }
}

/// Constructs profile activity runtimes below one already household-namespaced state directory.
///
/// `prepareDirectory` must be idempotent. It is invoked before opening storage and again after SQLite has created
/// its files so an iOS adapter can both create/exclude/protect the directory and protect late-created files.
@MainActor
struct PairedProfileActivityRuntimeFactory {
    enum OpenError: Error, Equatable {
        case invalidProfileID
        case unsupportedRole
    }

    typealias DirectoryPreparation = @MainActor (URL) throws -> Void

    private static let profilesDirectoryName = "Profiles"
    private static let activityDatabaseName = "library.sqlite"
    private static let logDatabaseName = "activity-log.sqlite"
    private static let episodesDatabaseName = "episodes.sqlite"
    private static let visitorsDirectoryName = "Visitors"
    private static let retiredDirectoryName = "Retired"
    /// Household topology is wire 5, but every independently keyed profile activity library remains wire 4.
    private static let profileWireVersion = 4

    private let householdDirectory: URL
    private let http: any HTTPClient
    private let edgeURL: URL
    private let deviceIdentity: LibraryDeviceIdentityProvider
    private let resolveDisplay: PairedLibrarySession.DisplayResolver?
    private let resolveDetail: PairedTitleMetadataResolver.DetailLookup?
    private let resolveMaturity: PairedTitleMetadataResolver.MaturityLookup?
    private let prepareDirectory: DirectoryPreparation

    init(householdDirectory: URL, http: any HTTPClient, edgeURL: URL,
         deviceIdentity: @escaping LibraryDeviceIdentityProvider,
         resolveDisplay: PairedLibrarySession.DisplayResolver? = nil,
         resolveDetail: PairedTitleMetadataResolver.DetailLookup? = nil,
         resolveMaturity: PairedTitleMetadataResolver.MaturityLookup? = nil,
         prepareDirectory: @escaping DirectoryPreparation = { directory in
             try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
         }) {
        self.householdDirectory = householdDirectory
        self.http = http
        self.edgeURL = edgeURL
        self.deviceIdentity = deviceIdentity
        self.resolveDisplay = resolveDisplay
        self.resolveDetail = resolveDetail
        self.resolveMaturity = resolveMaturity
        self.prepareDirectory = prepareDirectory
    }

    /// A title's own maturity, asked in this profile's region read from its own settings per request, so a switch
    /// never judges a Kid's title under the previous profile's region (Den Web names the region the same way).
    private func maturity(in settings: PairedPlaybackSettings) -> PairedTitleMetadataResolver.MaturityLookup? {
        guard let lookup = resolveMaturity else { return nil }
        return { @Sendable (id: MediaIdentifier, policy: PairedTitleMetadataResolver.Policy) async in
            await lookup(id, policy.inRegion(settings.watchRegion ?? Locale.current.region?.identifier))
        }
    }

    func open(_ entry: ProfileDirectory.Entry) async throws -> PairedProfileActivityRuntime {
        guard Self.isCanonicalProfileID(entry.id.rawValue) else { throw OpenError.invalidProfileID }
        guard let choice = PairedProfileChoice(entry: entry) else { throw OpenError.unsupportedRole }

        let directory = profileDirectory(for: entry.id)
        try prepareDirectory(directory)
        let playbackSettings = PairedPlaybackSettings(scope: .profile)
        let metadata = PairedTitleMetadataResolver(
            detail: resolveDetail, item: resolveDisplay, maturity: maturity(in: playbackSettings)
        )
        // Resolve actor-isolated configuration before crossing to the detached SQLite opens.
        let activityPath = directory.appendingPathComponent(Self.activityDatabaseName).path
        let logPath = directory.appendingPathComponent(Self.logDatabaseName).path
        let episodesPath = directory.appendingPathComponent(Self.episodesDatabaseName).path
        let identity = deviceIdentity()
        let activityKeys = LibraryWire.Keys(libraryKey: SymmetricKey(data: entry.library.key))
        let openedStore = try await Task.detached(priority: .userInitiated) {
            try SQLiteLibraryStore(path: activityPath)
        }.value
        let model = LibraryModel(store: openedStore, deviceIdentity: deviceIdentity)
        metadata.present(model)
        return PairedProfileActivityRuntime(
            choice: choice, keyVersion: entry.library.keyVersion, library: model,
            playbackSettings: playbackSettings, metadata: metadata,
            directory: directory,
            restoredCompatibility: {
                let requirement = await Task.detached(priority: .userInitiated) {
                    try? LibraryLog.persistedUpdateRequirement(statePath: logPath, keys: activityKeys)
                }.value
                return requirement.map { RemoteLibrarySync.Result.updateRequired(minimum: $0.minimum) }
            },
            openActivity: {
                // A cached launch opens this from a utility task after first content; an explicit profile choice
                // carries userInitiated priority. Preserve the caller's intent instead of promoting every SQLite
                // restore into competition with the first Home render.
                let episodes = try await Task.detached(priority: Task.currentPriority) {
                    try EpisodeLibraryModel(path: episodesPath, deviceID: identity.id)
                }.value
                let remote = try await RemoteLibrarySync.open(
                    library: model, http: http, edgeURL: edgeURL, libraryKey: entry.library.key,
                    deviceIdentity: deviceIdentity,
                    statePath: logPath, episodes: episodes,
                    settings: playbackSettings,
                    wireVersion: Self.profileWireVersion
                )
                do {
                    try prepareDirectory(directory)
                } catch {
                    remote.setActive(false)
                    throw error
                }
                return PairedProfileActivityRuntime.OpenedActivity(episodes: episodes, sync: remote)
            }
        )
    }

    func openVisitor(id: UUID, owner: ProfileDirectory.Entry,
                     requireExisting: Bool = false) async throws -> PairedProfileActivityRuntime {
        let directory = visitorDirectory(for: id)
        if requireExisting, !FileManager.default.fileExists(atPath: directory.path) {
            throw OpenError.invalidProfileID
        }
        try prepareDirectory(directory)
        let playbackSettings = PairedPlaybackSettings(scope: .profile)
        let metadata = PairedTitleMetadataResolver(
            detail: resolveDetail, item: resolveDisplay, maturity: maturity(in: playbackSettings)
        )
        let activityPath = directory.appendingPathComponent(Self.activityDatabaseName).path
        let episodesPath = directory.appendingPathComponent(Self.episodesDatabaseName).path
        let identity = deviceIdentity()
        async let openedStore = Task.detached(priority: .userInitiated) {
            try SQLiteLibraryStore(path: activityPath)
        }.value
        async let openedEpisodes = Task.detached(priority: .userInitiated) {
            try EpisodeLibraryModel(path: episodesPath, deviceID: identity.id)
        }.value
        let (store, episodes) = try await (openedStore, openedEpisodes)
        try prepareDirectory(directory)
        let library = LibraryModel(
            store: PairedVisitorLibraryStore(base: store), deviceIdentity: deviceIdentity
        )
        metadata.present(library)
        let runtime = PairedProfileActivityRuntime(
            choice: .visitor(id: id, owner: owner), keyVersion: 0, library: library,
            playbackSettings: playbackSettings, metadata: metadata,
            directory: directory,
            episodes: episodes, isVisitor: true,
            openActivity: { throw OpenError.unsupportedRole }
        )
        runtime.setWritesAuthorized(true)
        return runtime
    }

    func visitorDirectory(for id: UUID) -> URL {
        householdDirectory
            .appendingPathComponent(Self.visitorsDirectoryName, isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    }

    struct RetiredVisitor {
        let active: URL
        let retired: URL
    }

    func retireVisitor(_ id: UUID, receipt: UUID) throws -> RetiredVisitor {
        let active = visitorDirectory(for: id)
        guard FileManager.default.fileExists(atPath: active.path) else { throw OpenError.invalidProfileID }
        let retiredRoot = householdDirectory
            .appendingPathComponent(Self.visitorsDirectoryName, isDirectory: true)
            .appendingPathComponent(Self.retiredDirectoryName, isDirectory: true)
        try prepareDirectory(retiredRoot)
        let retired = retiredRoot.appendingPathComponent(receipt.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.moveItem(at: active, to: retired)
        return RetiredVisitor(active: active, retired: retired)
    }

    func visitorExists(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: visitorDirectory(for: id).path)
    }

    func removeVisitor(_ id: UUID) throws {
        let directory = visitorDirectory(for: id)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func retiredVisitor(id: UUID, receipt: UUID) -> RetiredVisitor? {
        let active = visitorDirectory(for: id)
        let retired = householdDirectory
            .appendingPathComponent(Self.visitorsDirectoryName, isDirectory: true)
            .appendingPathComponent(Self.retiredDirectoryName, isDirectory: true)
            .appendingPathComponent(receipt.uuidString.lowercased(), isDirectory: true)
        return FileManager.default.fileExists(atPath: retired.path)
            ? RetiredVisitor(active: active, retired: retired) : nil
    }

    func restoreVisitor(_ retired: RetiredVisitor) -> Bool {
        do {
            try FileManager.default.moveItem(at: retired.retired, to: retired.active)
            return true
        } catch {
            DenLog.shared.error(.library, "could not restore staged Visitor activity: \(DenLog.errorClass(error))")
            return false
        }
    }

    func removeRetiredVisitor(_ retired: RetiredVisitor) throws {
        try FileManager.default.removeItem(at: retired.retired)
    }

    func removeRetiredVisitors() throws {
        let retired = householdDirectory
            .appendingPathComponent(Self.visitorsDirectoryName, isDirectory: true)
            .appendingPathComponent(Self.retiredDirectoryName, isDirectory: true)
        if FileManager.default.fileExists(atPath: retired.path) {
            try FileManager.default.removeItem(at: retired)
        }
    }

    func profileDirectory(for id: ProfileDirectory.ProfileID) -> URL {
        householdDirectory
            .appendingPathComponent(Self.profilesDirectoryName, isDirectory: true)
            .appendingPathComponent(id.rawValue, isDirectory: true)
    }

    private static func isCanonicalProfileID(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }
}
