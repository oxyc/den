import CryptoKit
import DenKit
import Foundation

/// A fixed-key library-log runtime for companion clients and profile libraries.
///
/// Key creation, rotation, and recovery deliberately stay outside this type. A caller must supply the exact
/// 32-byte key received from its household/profile authority and an explicit den-edge origin. `LibraryLog` remains
/// the single protocol implementation, including profile-household withholding and the terminal moved latch.
@MainActor
public final class RemoteLibrarySync {
    @MainActor
    private final class UpdateRequiredRelay {
        weak var runtime: RemoteLibrarySync?

        func publish(_ minimum: Int?) { runtime?.receiveUpdateRequired(minimum) }
    }
    public enum ConfigurationError: Error, Equatable {
        case invalidLibraryKey
    }

    public enum Result: Sendable, Equatable {
        case completed(changed: Int)
        case updateRequired(minimum: Int?)
        case moved
        case inactive
        case busy
    }

    /// The profile control row from this process's latest authenticated pull. A saved cursor alone is not enough:
    /// callers use nil to stay fail-closed while offline or while a generation replacement is still being drained.
    public func authenticatedProfileDirectory() async -> ProfileDirectorySnapshot? {
        let started = generation
        guard isCurrent(started), let revision = authenticatedRevision, revision == passRevision,
              await log.lastSyncReachedHead else { return nil }
        let snapshot = await log.profileDirectorySnapshot
        guard isCurrent(started), authenticatedRevision == revision,
              revision == passRevision else { return nil }
        return snapshot
    }

    /// The locally restored, sealed directory cursor. This is deliberately internal and named `restored`: it is
    /// not fresh authority. PairedLibrarySession may compare it with its own sealed presentation receipt to draw an
    /// exact profile read-only while the fresh authenticated pass is in flight.
    func restoredProfileDirectory() async -> ProfileDirectorySnapshot {
        await log.profileDirectorySnapshot
    }

    /// A profile snapshot and one control setting from exactly the same fresh reached-head pass.
    public func authenticatedControlObservation(group: String, key: String) async
        -> AuthenticatedLibraryControlObservation? {
        let started = generation
        guard isCurrent(started), let revision = authenticatedRevision,
              revision == passRevision else { return nil }
        let observation = await log.authenticatedControlObservation(group: group, key: key)
        guard isCurrent(started), authenticatedRevision == revision,
              revision == passRevision else { return nil }
        return observation
    }

    /// One Kid's effective approvals from this runtime's latest authenticated reached-head pass.
    public func authenticatedKidTitleApprovals(kid: String) async -> AuthenticatedKidTitleApprovals? {
        let started = generation
        guard isCurrent(started), let revision = authenticatedRevision,
              revision == passRevision else { return nil }
        let observation = await log.authenticatedKidTitleApprovals(kid: kid)
        guard isCurrent(started), authenticatedRevision == revision,
              revision == passRevision else { return nil }
        return observation
    }

    private let library: LibraryModel
    private let log: LibraryLog
    private var active: Bool
    private var generation: UInt64 = 0
    private var syncing = false
    private var inFlight: Task<Int, Never>?
    private var passRevision: UInt64 = 0
    private var authenticatedRevision: UInt64?
    private var observedUpdateRequirement: Int??
    /// The owner supplies this after construction. A refusal observed while opening is retained and delivered when
    /// the owner attaches, rather than requiring another sync to rediscover the terminal state.
    public var onUpdateRequired: (@MainActor (_ minimum: Int?) -> Void)? {
        didSet {
            if case .some(let minimum) = observedUpdateRequirement { onUpdateRequired?(minimum) }
        }
    }

    /// Opens local cursor state but performs no network request. An invalid key fails before any runtime is made.
    public convenience init(library: LibraryModel, http: any HTTPClient, edgeURL: URL, libraryKey: Data,
                            deviceIdentity: LibraryDeviceIdentityProvider,
                            statePath: String, episodes: (any EpisodeProgressSyncing)? = nil,
                            settings: (any SettingsSyncing)? = nil,
                            trackerFeed: LibraryLog.TrackerFeed? = nil,
                            wireVersion: Int = LibraryLogClient.wireVersion) throws {
        guard libraryKey.count == 32 else { throw ConfigurationError.invalidLibraryKey }
        let identity = deviceIdentity()
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: libraryKey))
        let relay = UpdateRequiredRelay()
        self.init(library: library, log: try LibraryLog(
            store: library.store,
            episodes: episodes,
            settings: settings,
            client: LibraryLogClient(http: http, baseURL: edgeURL, keys: keys, wireVersion: wireVersion),
            keys: keys,
            device: identity.id,
            localDeviceIDs: identity.localIDs,
            statePath: statePath,
            trackerFeed: trackerFeed,
            updateRequiredObserver: { minimum in await relay.publish(minimum) }
        ))
        relay.runtime = self
        Task { @MainActor [weak self, relay] in
            guard let self, await self.log.updateRequestBlocked else { return }
            relay.publish(await self.log.updateRequiredMinimum)
        }
    }

    // swiftlint:disable function_parameter_count
    /// The same runtime, its log state read off the main actor (`LibraryLog.opening`). Hosts that must validate a
    /// separate authority generation may request an inactive runtime; it does not touch the shared model's existing
    /// fence until the host accepts it with `setActive(true)`.
    public static func open(library: LibraryModel, http: any HTTPClient, edgeURL: URL, libraryKey: Data,
                            deviceIdentity: LibraryDeviceIdentityProvider,
                            statePath: String, episodes: (any EpisodeProgressSyncing)? = nil,
                            settings: (any SettingsSyncing)? = nil,
                            trackerFeed: LibraryLog.TrackerFeed? = nil,
                            wireVersion: Int = LibraryLogClient.wireVersion,
                            initiallyActive: Bool = true) async throws -> RemoteLibrarySync {
        guard libraryKey.count == 32 else { throw ConfigurationError.invalidLibraryKey }
        let identity = deviceIdentity()
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: libraryKey))
        let relay = UpdateRequiredRelay()
        let log = try await LibraryLog.opening(
            store: library.store, episodes: episodes, settings: settings,
            client: LibraryLogClient(http: http, baseURL: edgeURL, keys: keys, wireVersion: wireVersion),
            keys: keys, device: identity.id, localDeviceIDs: identity.localIDs, statePath: statePath,
            trackerFeed: trackerFeed,
            updateRequiredObserver: { minimum in await relay.publish(minimum) })
        let runtime = RemoteLibrarySync(library: library, log: log, initiallyActive: initiallyActive)
        relay.runtime = runtime
        if await log.updateRequestBlocked { relay.publish(await log.updateRequiredMinimum) }
        return runtime
    }
    // swiftlint:enable function_parameter_count

    private init(library: LibraryModel, log: LibraryLog, initiallyActive: Bool = true) {
        self.library = library
        self.log = log
        active = initiallyActive
        if initiallyActive { library.setRuntimeActive(true) }
    }

    /// Stops new work immediately. A later activation starts a new generation; completion from an older generation
    /// is never published into `LibraryModel` by this runtime.
    public func setActive(_ value: Bool) {
        if value, observedUpdateRequirement != nil {
            library.setRuntimeActive(false)
            return
        }
        guard active != value else {
            library.setRuntimeActive(value)
            return
        }
        generation &+= 1
        passRevision &+= 1
        active = value
        authenticatedRevision = nil
        library.setRuntimeActive(value)
        if !value { inFlight?.cancel() }
    }

    /// The common log for clients that layer additional projections around the base pull/push pass.
    /// Inactive or cancelled callers cannot use it to start network work.
    public func openLog() -> LibraryLog? {
        guard active, !Task.isCancelled else { return nil }
        return log
    }

    /// Assistant authority from the latest authenticated reached-head pass. Callers receive no drop-box key or
    /// projection credential, and an offline/stale runtime returns nil instead of presenting cached authority.
    func authenticatedAssistantConnections(now: Date = Date()) async -> AssistantConnections? {
        let started = generation
        guard isCurrent(started), let revision = authenticatedRevision, revision == passRevision,
              await log.lastSyncReachedHead else { return nil }
        let connections = await log.assistantConnections(now: now)
        guard isCurrent(started), authenticatedRevision == revision,
              revision == passRevision else { return nil }
        return connections
    }

    /// Exact profile-scoped live positions from the same authenticated reached-head pass as the visible library.
    /// A cursor restored from disk is never enough to republish remote transport controls after relaunch.
    func authenticatedRemotePlays() async -> RemotePlays? {
        let started = generation
        guard isCurrent(started), let revision = authenticatedRevision, revision == passRevision,
              await log.lastSyncReachedHead else { return nil }
        let plays = await log.remotePlaySnapshot()
        guard isCurrent(started), authenticatedRevision == revision,
              revision == passRevision else { return nil }
        return plays
    }

    /// Revoke only against the same fresh authority used to list the connection. `LibraryLog` remains the sole
    /// implementation of the den-core-backed multi-row revocation operation.
    func revokeAssistantGrant(_ id: String, now: Date = Date()) async -> Bool {
        let started = generation
        guard isCurrent(started), let revision = authenticatedRevision, revision == passRevision,
              await log.lastSyncReachedHead else { return false }
        let connections = await log.assistantConnections(now: now)
        let projected = PairedAssistantConnection.project(connections)
        guard projected.contains(where: { $0.id == id && $0.isRevocable }),
              isCurrent(started), authenticatedRevision == revision,
              revision == passRevision else { return false }
        let revoked = await log.revokeAssistantGrant(id, now: now)
        guard isCurrent(started), authenticatedRevision == revision,
              revision == passRevision else { return false }
        return revoked
    }

    /// Pulls and pushes one fixed-key log pass, compacts unreadable rows, and republishes changed library content.
    /// A `410 library_moved` is terminal for this instance: `LibraryLog` latches it and later calls make no requests.
    @discardableResult
    public func sync(waitForDisplay: Bool = false) async -> Result {
        await runSync(waitForDisplay: waitForDisplay).result
    }

    private struct SyncPass {
        let result: Result
        let deliveredAllLocalState: Bool
    }

    private func runSync(waitForDisplay: Bool) async -> SyncPass {
        passRevision &+= 1
        let revision = passRevision
        authenticatedRevision = nil
        let started = generation
        guard isCurrent(started) else {
            if await log.updateRequestBlocked {
                return SyncPass(
                    result: .updateRequired(minimum: await log.updateRequiredMinimum),
                    deliveredAllLocalState: false
                )
            }
            return SyncPass(result: .inactive, deliveredAllLocalState: false)
        }
        guard !syncing else { return SyncPass(result: .busy, deliveredAllLocalState: false) }
        syncing = true
        defer { syncing = false }

        let pass = Task { await log.sync() }
        inFlight = pass
        defer { inFlight = nil }
        var changed = await withTaskCancellationHandler {
            await pass.value
        } onCancel: {
            pass.cancel()
        }
        if await log.updateRequired {
            return SyncPass(
                result: .updateRequired(minimum: await log.updateRequiredMinimum),
                deliveredAllLocalState: false
            )
        }
        guard isCurrent(started) else { return SyncPass(result: .inactive, deliveredAllLocalState: false) }
        if await log.moved { return SyncPass(result: .moved, deliveredAllLocalState: false) }
        let deliveredAllLocalState = await log.lastSyncDeliveredAllLocalState
        if await log.compactUnreadable() { changed += 1 }
        guard isCurrent(started) else { return SyncPass(result: .inactive, deliveredAllLocalState: false) }
        if changed > 0 { await library.refresh(waitForDisplay: waitForDisplay) }
        guard isCurrent(started) else { return SyncPass(result: .inactive, deliveredAllLocalState: false) }
        let reachedHead = await log.lastSyncReachedHead
        guard isCurrent(started) else { return SyncPass(result: .inactive, deliveredAllLocalState: false) }
        if revision == passRevision, reachedHead {
            authenticatedRevision = revision
        }
        return SyncPass(
            result: .completed(changed: changed),
            deliveredAllLocalState: revision == passRevision && deliveredAllLocalState
        )
    }

    /// A destructive key move may proceed only after one pass both read the current remote head and delivered every
    /// local row it staged. Ordinary `sync()` deliberately reports a completed best-effort pass while retaining
    /// failures for convergence; rotation needs this stronger receipt so queued activity is never retired unseen.
    func flushForKeyRotation() async -> Bool {
        let pass = await runSync(waitForDisplay: false)
        guard case .completed = pass.result else { return false }
        return pass.deliveredAllLocalState
    }

    func compatibilityRequirement() async -> Result? {
        guard await log.updateRequired else { return nil }
        return .updateRequired(minimum: await log.updateRequiredMinimum)
    }

    /// Promotes a 426 observed by a short-lived administration client into this runtime's durable authority. The
    /// log records this host's wire, not the helper client's route-specific wire, so this exact build stays retired
    /// and only a newer host receives the authenticated recovery pass.
    public func rememberUpdateRequired(_ minimum: Int?) async {
        await log.rememberUpdateRequired(minimum)
    }

    private func receiveUpdateRequired(_ minimum: Int?) {
        guard observedUpdateRequirement == nil else { return }
        observedUpdateRequirement = .some(minimum)
        setActive(false)
        onUpdateRequired?(minimum)
    }

    private func isCurrent(_ expected: UInt64) -> Bool {
        active && generation == expected && !Task.isCancelled
    }
}
