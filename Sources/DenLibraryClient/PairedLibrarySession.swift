import CryptoKit
import DenKit
import Foundation
import Observation
// swiftlint:disable file_length

/// Cross-Apple lifecycle for one paired household authority.
///
/// iOS and tvOS supply their protected, household-namespaced directory and platform display name. This type owns
/// the common control-first profile gate, library/settings composition, and cancellation-safe scheduling.
@MainActor
@Observable
// swiftlint:disable:next type_body_length
public final class PairedLibrarySession {
    public typealias DirectoryPreparation = @MainActor (URL) throws -> Void
    /// Display-only metadata lookup supplied by the platform shell. The paired runtime never exposes its activity
    /// or control capabilities through this seam.
    public typealias DisplayResolver = @Sendable (MediaIdentifier) async -> MediaItem?
    public typealias DetailResolver = PairedTitleMetadataResolver.DetailLookup
    public typealias MaturityResolver = PairedTitleMetadataResolver.MaturityLookup

    public enum ConfigurationError: Error, Equatable { case mismatchedStateDirectory }

    public enum Status: Equatable, Sendable {
        case opening
        case checkingHousehold
        case syncingLegacyLibrary
        case ready
        case profileSelectionRequired
        case invalidProfileDirectory
        case unavailable
        case updateRequired(minimum: Int?)
        case moved
    }

    public enum ProfileSelectionResult: Equatable, Sendable {
        case activated
        case alreadyActive
        case pinRequired
        case incorrectPIN
        case unavailable
        case invalidProfile
        case cleanupFailed
        case busy
    }

    public enum PlayDispatchResult: Equatable, Sendable {
        case sent
        case unavailable
        case failed
    }

    public enum PresentationResolution: Equatable, Sendable {
        case authorized(MediaItem)
        case denied
        case retryable
    }

    public enum ConnectionMutationResult: Equatable, Sendable {
        case changed
        case unavailable
        case rejected
    }

    public enum ProfileAdministrationResult: Equatable, Sendable {
        case changed
        case unchanged
        case incorrectPIN
        case unavailable
        case invalidInput
        case pendingCreation(name: String, maximumAge: Int)
        case operationBusy
        case secureStorageUnavailable
        case recoveryBlocked
        case differentHousehold
    }

    public enum LibraryKeyRotationRecovery: Equatable, Sendable {
        case none
        case interruptedLegacy
        case interruptedProfile
        case heldSuccessor
        /// A device-only journal exists but cannot be read. It must be preserved and blocks another reset or unlink.
        case unavailable
    }

    public enum LibraryKeyRotationResult: Equatable, Sendable {
        case reset
        case cancelled
        case incorrectPIN
        case recoveryRequired
        case heldSuccessor
        case anotherDeviceMustFinish
        case authorityLost
        case unavailable
        case busy
        case kidCreationPending
    }

    /// An exact, display-safe content/target binding from authenticated profile progress.
    /// The TV remains authoritative and rejects every command if its active coordinates have moved on.
    public struct RemotePlayback: Equatable, Sendable {
        /// What the TV has said to the last command this session sent. Nil for a state read from the TV's own writes.
        public enum Confirmation: Equatable, Sendable {
            /// Sent to a listening TV that has not written since. Shown as requested until `deadline`.
            case awaiting(deadline: Date)
            /// Queued for a TV that was not listening; den-edge asked its wake controller to wake it.
            case waking(deadline: Date)
            /// The TV did not answer: nothing written by the deadline, or no TV listening and none could be woken.
            /// The TV's last report is shown again, never as playing, until the TV writes.
            case unanswered
        }

        /// How long a command is shown as requested before it is called unanswered. A listening TV applies a command
        /// as its held drain returns and writes the new state at once: append to applied took ~0.1 s and the
        /// write landed within 0.5 s on 2026-11-01, and the phone's held read returns on that write. Six seconds is
        /// several times that on a slow network, and short enough that a TV which did nothing is reported while the
        /// person is still looking at the card.
        public static let awakeConfirmation: TimeInterval = 6
        /// A sleeping TV first has to be woken by its controller (Companion wake, launch Den), then drain and write.
        /// Bounded by what a Live Activity intent can wait in the background; the TV still accepts the queued command
        /// for two minutes, so a later wake is shown by the TV's own write.
        public static let wakingConfirmation: TimeInterval = 25

        public let target: LibraryDeviceDirectory.Device
        public let identifier: MediaIdentifier
        public let title: String
        public let season: Int?
        public let episode: Int?
        public let fraction: Double?
        public let seconds: Double?
        public let moving: Bool
        /// Last authenticated position proving this exact target/content binding.
        public let lastObservedAt: Date
        /// Set on a state this session applied after sending a transport command: the TV write (`lastObservedAt`
        /// of the receipt) the command was applied over. Nil for a state read from the TV's own writes.
        public let appliedOver: Date?
        public let confirmation: Confirmation?

        init(target: LibraryDeviceDirectory.Device, play: RemotePlays.Play, title: String) {
            self.target = target
            identifier = play.identifier!
            self.title = title
            season = play.season
            episode = play.episode
            fraction = play.fraction
            seconds = play.seconds
            moving = play.moving
            lastObservedAt = play.last
            appliedOver = nil
            confirmation = nil
        }

#if DEBUG
        public init(
            testingTarget target: LibraryDeviceDirectory.Device,
            identifier: MediaIdentifier, title: String, season: Int? = nil, episode: Int? = nil,
            fraction: Double? = 0.5, seconds: Double? = 60, moving: Bool = true,
            lastObservedAt: Date = Date()
        ) {
            self.target = target
            self.identifier = identifier
            self.title = title
            self.season = season
            self.episode = episode
            self.fraction = fraction
            self.seconds = seconds
            self.moving = moving
            self.lastObservedAt = lastObservedAt
            appliedOver = nil
            confirmation = nil
        }
#endif

        /// The TV's last report, shown again because the command applied over `basis` went unanswered.
        init(unanswered reported: Self, over basis: Date) {
            target = reported.target
            identifier = reported.identifier
            title = reported.title
            season = reported.season
            episode = reported.episode
            fraction = reported.fraction
            seconds = reported.seconds
            moving = reported.moving
            lastObservedAt = reported.lastObservedAt
            appliedOver = basis
            confirmation = .unanswered
        }

        init(target: LibraryDeviceDirectory.Device, updating playback: Self,
             action: PlaybackTransportPush.Action, offsetSeconds: Double?,
             confirmation: Confirmation, now: Date = Date()) {
            self.target = target
            identifier = playback.identifier
            title = playback.title
            season = playback.season
            episode = playback.episode
            fraction = playback.fraction
            let position = playback.estimatedSeconds(now: now)
            seconds = position.map { max(0, $0 + (offsetSeconds ?? 0)) }
            switch action {
            case .play: moving = true
            case .pause: moving = false
            case .skip: moving = playback.moving
            }
            lastObservedAt = now
            appliedOver = playback.appliedOver ?? playback.lastObservedAt
            self.confirmation = confirmation
        }

        /// The receipt to publish when the TV's writes yield `published` while this session holds `local`. A command
        /// this session sent stays shown until the TV writes after the receipt it was applied over: a pull that lands
        /// before the TV's own write would otherwise put the pre-command state back (a Pause press reverting to
        /// "playing", so the next press sent Pause again). Any newer TV write wins, including one that ignored it.
        /// A command is held only until its deadline: a TV that never writes (asleep, or Den not in front) gets its
        /// own last report back, marked unanswered, instead of a requested state it never confirmed.
        static func reconciled(_ published: Self, holding local: Self?, now: Date = Date()) -> Self {
            guard let local, let basis = local.appliedOver,
                  local.target.id == published.target.id, local.identifier == published.identifier,
                  local.season == published.season, local.episode == published.episode,
                  published.lastObservedAt <= basis else { return published }
            if let deadline = local.confirmationDeadline, now < deadline { return local }
            return Self(unanswered: published, over: basis)
        }

        /// When an awaited or waking command stops being shown as requested.
        public var confirmationDeadline: Date? {
            switch confirmation {
            case .awaiting(let deadline), .waking(let deadline): deadline
            case .unanswered, nil: nil
            }
        }

        /// The transport this session asked for while the TV has yet to answer, for a control that shows the request
        /// (Pause after a Play press) without a clock that runs on an unconfirmed play.
        public var requestedPlaying: Bool? {
            confirmationDeadline == nil ? nil : moving
        }

        public var isUnanswered: Bool { confirmation == .unanswered }

        public func isLive(now: Date = Date()) -> Bool {
            RemotePlays.isFresh(lastObservedAt, now: now, maximumAge: RemotePlays.liveRetention)
        }

        /// Only the TV's own writes play: a requested or unanswered state never runs a clock.
        public func isPlaying(now: Date = Date()) -> Bool {
            confirmation == nil && moving && seconds != nil && isLive(now: now)
        }

        public func estimatedSeconds(now: Date = Date()) -> Double? {
            guard let seconds else { return nil }
            return isPlaying(now: now) ? seconds + max(0, now.timeIntervalSince(lastObservedAt)) : seconds
        }

        /// A paused target may be quiet, but its exact coordinates remain safely routable for ten minutes because
        /// dispatch still requires a listening receiver and the receiver rejects a changed title/episode.
        public func isControllable(now: Date = Date()) -> Bool {
            RemotePlays.isFresh(lastObservedAt, now: now, maximumAge: RemotePlays.controlRetention)
        }
    }

    public internal(set) var library: LibraryModel? {
        willSet {
            if library !== newValue { onPlaybackSourceAuthorityWillChange?() }
        }
    }
    /// Episode state for the same authenticated profile as `library`. It is nil whenever activity is fenced.
    public internal(set) var episodes: EpisodeLibraryModel?
    /// Presentation invalidation for episode-only changes, which do not necessarily alter a title record.
    public internal(set) var episodeRevision = 0
    /// Changes when the active profile's policy or exact-title approvals change, so denied hydration attempts may
    /// be retried under new authority and stale presentation may be discarded under a narrower one.
    public internal(set) var metadataAuthorityRevision = 0 {
        willSet {
            if metadataAuthorityRevision != newValue { onPlaybackSourceAuthorityWillChange?() }
        }
        didSet { onDiscoveryPolicyChanged?() }
    }
    /// The active profile's discovery policy, as den-atlas takes it; nil while no profile authority is active. A
    /// restricted policy names the profile's own watch region, as Den Web's does, so atlas reads the certifications
    /// of the country the profile watches in.
    public var discoveryPolicy: AtlasAccessPolicy? {
        // The resolver and settings are not observable; these change in the turn they do, so a view stays current.
        _ = activeProfile
        _ = metadataAuthorityRevision
        _ = playbackPreferences
        let policy = (profileRuntime?.metadata ?? legacyMetadata).discoveryPolicy
        guard let policy, policy.isRestricted else { return policy }
        // The runtime's own settings, not the published preferences: when a profile is published those still hold the
        // previous profile's until its own are read, and a Kid must never be asked under an adult's region.
        let settings = profileRuntime?.playbackSettings ?? legacyPlaybackSettings
        return policy.withRegion(settings.watchRegion ?? Locale.current.region?.identifier)
    }
    /// What discovery the active profile's policy permits. Every discovery surface gates on this, never on the role.
    public var discoveryAccess: DiscoveryAccess? { discoveryPolicy.map(DiscoveryAccess.init) }
    /// Stable policy-only metadata authority. Exact-title approval epochs fence live entries individually, avoiding
    /// a global metadata/source-cache rotation when an unrelated approval changes.
    public var metadataPresentationScope: String {
        if let scope = profileRuntime?.metadata.currentScope() { return scope.rawValue }
        if let scope = legacyMetadata.currentScope() { return scope.rawValue }
        return "inactive"
    }
    /// Stable exact authority for saved whole-page presentation. A Kid approval edit changes this digest, so a
    /// narrower control head cannot reopen Home or Continue Watching bytes saved by its predecessor.
    public var metadataPresentationCacheScope: String {
        if let scope = profileRuntime?.metadata.currentPresentationCacheScope() { return scope.rawValue }
        if let scope = legacyMetadata.currentPresentationCacheScope() { return scope.rawValue }
        return "inactive"
    }
    /// The active profile library's non-secret playback preferences. Nil is an intentional read-only state: the
    /// activity log has not completed a fresh authenticated read to its head in this runtime.
    public internal(set) var playbackPreferences: PairedPlaybackPreferences? {
        willSet {
            if playbackPreferences != newValue { savedPresentationWrites.invalidate() }
        }
        didSet { if playbackPreferences?.watchRegion != oldValue?.watchRegion { onDiscoveryPolicyChanged?() } }
    }
    @ObservationIgnored nonisolated let savedPresentationWrites = SavedPresentationWriteAuthority()

    /// A saved Home/Continue writer holds this lease through its final atomic rename. Policy, exact-approval and
    /// preference replacement invalidate it before publishing the new authority, so an old actor cannot win an
    /// A→B→A race after its caller's last main-actor check.
    public nonisolated func savedPresentationWriteLease() -> SavedPresentationWriteAuthority.Lease {
        savedPresentationWrites.lease()
    }
    /// Last authenticated language safe to use while a sealed profile paints read-only before reconciliation.
    public internal(set) var presentationInterfaceLanguage: InterfaceLanguage?
    /// Display-safe remote addon offers retained for migration from builds that required per-device approval.
    public internal(set) var pendingAddonApprovals: [PairedAddonApprovalStore.Pending] = []
    /// Approved capabilities projected only as opaque ids and display hosts. Install URLs stay capability-confined.
    public internal(set) var installedAddons: [PairedAddonApprovalStore.Installed] = [] {
        didSet { if installedAddons.isEmpty { observedAddonCapabilities = AddonCapabilities() } }
    }
    /// What the approved add-ons may do, as last projected: the exact approved set and its pinned dataset keys.
    private struct AddonCapabilities: Equatable {
        var approved: [URL] = []
        var trusted: [String: Data] = [:]
    }
    @ObservationIgnored private var observedAddonCapabilities = AddonCapabilities()
    /// Advances only when the approved add-on set or its pinned keys change, so a sync that reconciles the same
    /// set leaves every source request, download and search fenced on it valid.
    public private(set) var addonRevision = 0 {
        willSet {
            if addonRevision != newValue { onPlaybackSourceAuthorityWillChange?() }
        }
    }
    /// Household media servers projected without tokens, user ids, paths, query strings, or fragments.
    public internal(set) var serverConnections: [PairedServerConnection] = []
    /// Connections owned by the active profile. Provider credentials and stable account ids never enter UI state.
    public internal(set) var trackerConnections: [PairedTrackerConnection] = []
    /// Hearth's provider-neutral durable download graph.
    public internal(set) var jobDownloads: [HearthJobsClient.Download] = []
    public internal(set) var status: Status = .opening
    public internal(set) var playbackReceiptRecovery: PlaybackReceiptRecoveryState = .idle
    /// Also keys the notice's announcement/dismiss task, so retry or session retirement cancels stale UI work.
    public internal(set) var playbackReceiptNoticeGeneration: UInt64 = 0
    /// Display-safe household holders. Play keys, pending URLs, and unknown settings never enter this projection.
    public internal(set) var devices: [LibraryDeviceDirectory.Device] = []
    /// Display-safe TV targets backed by a currently valid household play capability. Raw keys remain inside the
    /// shared session and are never published through Observation or handed to platform UI. Playback is separate
    /// from Owner-only directory administration: every authenticated active profile may ask a TV to play, and the
    /// receiving TV applies its own active-profile parental policy before resolving any source.
    public internal(set) var playTargets: [LibraryDeviceDirectory.Device] = []
    /// Authenticated profile progress eligible for guarded household control. It may
    /// represent active playback or the ten-minute Resume lease; the receiving TV still refuses changed coordinates.
    public internal(set) var remotePlayback: RemotePlayback?
    /// Every authorized exact recent position, including non-TV and non-controllable writers. Presentation uses
    /// these independently from the stricter single-target control receipt above.
    public internal(set) var remoteActivity: [RemotePlayback] = []
    /// Authenticated live-position evidence for the active profile. Native players use all of it to pause when
    /// another device starts; remote controls additionally require the single unambiguous exact projection above.
    public internal(set) var remotePlays = RemotePlays()
    public internal(set) var profileChoices: [PairedProfileChoice] = []
    public internal(set) var activeProfile: PairedProfileChoice? {
        willSet {
            if activeProfile != newValue { onPlaybackSourceAuthorityWillChange?() }
        }
        didSet { onDiscoveryPolicyChanged?() }
    }
    public internal(set) var isSelectingProfile = false
    public internal(set) var canManageDevices = false
    public internal(set) var libraryKeyRotationRecovery: LibraryKeyRotationRecovery = .none
    public internal(set) var libraryKeyRotationInProgress = false
    /// Opaque identity for the exact session/profile generation currently allowed to edit Settings. UI clients use
    /// it only as an equality fence; it carries no credential and must not be persisted as authority.
    public var settingsAuthorityIdentity: String? {
        guard active, status == .ready, !libraryKeyRotationInProgress, library != nil else { return nil }
        if let activeProfile, let householdGeneration = activeProfileAuthority?.generation {
            return "\(generation):\(settingsAuthorityGeneration):\(householdGeneration):\(activeProfile.id.rawValue)"
        }
        guard profileRuntime == nil, profileChoices.isEmpty, library === activityModel else { return nil }
        return "\(generation):\(settingsAuthorityGeneration):legacy"
    }
    /// Tracker credentials and delivery belong only to Owner activity. A legacy unsplit library has no explicit
    /// profile and remains its Owner's activity library during migration; a persistent Kid must never gain the
    /// capability merely because it has the same profile-settings storage implementation.
    public var canManageTrackers: Bool {
        guard active, status == .ready, !libraryKeyRotationInProgress, library != nil else { return false }
        if let activeProfile { return activeProfile.role == .owner }
        return profileRuntime == nil && profileChoices.isEmpty && library === activityModel
    }
    /// Fires synchronously on the MainActor when a display-authorized library is published. Platform shells use
    /// this to join their saved-presentation work to the cached-library handoff without waiting for network sync.
    @ObservationIgnored public var onPresentationPublished: (@MainActor @Sendable () -> Void)?
    /// Fires synchronously before any library/profile/policy/add-on field that contributes to native playback
    /// authority changes. Consumers use it to invalidate lock-backed commit tokens before the mutation returns.
    @ObservationIgnored public var onPlaybackSourceAuthorityWillChange: (@MainActor @Sendable () -> Void)?
    /// Fires after a reached-head add-on projection changes generation. Native clients use it to retire any
    /// in-flight capability work before an old approved install can keep contacting its add-on.
    @ObservationIgnored public var onAddonAuthorityChanged: (@MainActor @Sendable () -> Void)?
    /// Fires synchronously whenever metadata authority changes, including cached-profile publication and a fresh
    /// reached-head profile, policy, or exact-title approval replacement. Native clients use it to retire work
    /// admitted by the previous presentation/source authority even when no later request is made.
    @ObservationIgnored public var onMetadataAuthorityChanged: (@MainActor @Sendable () -> Void)?
    /// Fires in the same turn the active profile is published or its policy or watch region changes, before that work can
    /// run, so a client keeping an `AtlasPolicyScope` on `discoveryPolicy` never asks under the previous profile's.
    @ObservationIgnored public var onDiscoveryPolicyChanged: (@MainActor @Sendable () -> Void)?
    /// Fires after a policy change synchronously retires an already-published remote playback receipt. The mobile
    /// shell uses it to end ActivityKit state in the same authorization pass rather than waiting for its timer.
    @ObservationIgnored public var onRemotePlaybackAuthorityChanged: (@MainActor @Sendable () -> Void)?
    /// Removes app-owned presentation snapshots for the exact staged Visitor before its replacement can commit.
    /// Throwing rolls the namespace transaction back and leaves Visitor authoritative with visible Retry.
    @ObservationIgnored public var onVisitorRetirementWillCommit: (@MainActor @Sendable (UUID) throws -> Void)?
#if DEBUG
    /// Suspends focused tests after exact presentation authority is installed and synchronous projections retire,
    /// before episode/activity I/O can obscure that ordering.
    @ObservationIgnored var afterPresentationAuthorizationForTesting:
        (@MainActor @Sendable () async -> Void)?
    @ObservationIgnored private(set) var synchronizeRequestsForTesting = 0
    /// Scheduled sync passes run, follow-ups included.
    @ObservationIgnored var scheduledPassesForTesting = 0
    /// Holds a focused test after the SIMKL token edit has produced its rollback receipt, before publication.
    @ObservationIgnored var afterSimklSettingsEditForTesting:
        (@MainActor @Sendable () async -> Void)?
    /// Forces the exact Visitor retirement transaction to fail before its namespace move. Focused production-path
    /// tests use this to prove that cleanup failure remains visible and cannot publish the replacement profile.
    @ObservationIgnored var failVisitorRetirementForTesting = false
    @ObservationIgnored var failVisitorMarkerSaveForTesting = false
    @ObservationIgnored var afterVisitorRetirementForTesting:
        (@MainActor @Sendable () async -> Void)?
#endif
    public var hasSavedLibraryKeyRotation: Bool {
        hasLocalProfileKeyRotationJournal || LegacyLibraryMoveJournal(secure: secureStore).hasPending
    }
    public let namespaceID: String
    public let localDeviceID: String

    struct LegacyActivityRuntime {
        let model: LibraryModel
        let episodes: EpisodeLibraryModel
        let sync: RemoteLibrarySync
    }

    // Profile households never use the legacy activity database. Keep its comparatively expensive SQLite/log
    // restore in flight, but do not make the saved profile presentation wait for it to finish.
    var activityModel: LibraryModel!
    var legacyEpisodes: EpisodeLibraryModel!
    let legacyPlaybackSettings: PairedPlaybackSettings
    let householdSettings: PairedHouseholdSettings
    let serverConnector: ServerConnector
    let simklClient: SimklClient?
    let addonApprovals: PairedAddonApprovalStore
    let hearthJobs: HearthJobsClient
    let secureStore: any SecureStore
    let householdSession: HouseholdSession
    let householdSessionStore: HouseholdSessionStore
    let householdKey: Data
    let administrationHTTP: any HTTPClient
    let administrationEdgeURL: URL
    let controlSync: RemoteLibrarySync
    var activitySync: RemoteLibrarySync!
    let openLegacyActivity: @MainActor () async throws -> LegacyActivityRuntime
    var legacyActivityOpening: Task<LegacyActivityRuntime, any Error>?
    let profileSelectionStore: PairedProfileSelectionStore
    let profileAuthoritySnapshots: PairedProfileAuthoritySnapshotStore
    let profileRuntimeFactory: PairedProfileActivityRuntimeFactory
    let inboxClient: InboxClient
    let legacyMetadata: PairedTitleMetadataResolver
    @ObservationIgnored lazy var recoveryCodeService = RecoveryCodeService(
        keeper: { [weak self] in self?.makeRecoveryKeeper() },
        libraryKey: { [weak self] in
            guard self?.canManageDevices == true else { return nil }
            return self?.householdKey
        },
        authority: { [weak self] in self?.currentAuthorityToken }
    )
    @ObservationIgnored lazy var legacyRotationCoordinator = LegacyLibraryMoveCoordinator(
        http: administrationHTTP, edgeURL: administrationEdgeURL,
        deviceID: localDeviceID, localDeviceIDs: [localDeviceID], scratchStateAvailable: true,
        keyStore: rotationKeyStore(), journal: LegacyLibraryMoveJournal(secure: secureStore),
        synchronize: { [weak self] in
            guard let self else { return }
            _ = await self.synchronizeControl(expected: self.generation)
        },
        openCurrentLog: { [weak self] in self?.controlSync.openLog() },
        promotionOwner: { [weak self] in
            guard let self else { return nil }
            return (self.namespaceID, self.legacyRotationPromotionAuthority)
        },
        rememberUpdateRequired: { [weak self] libraryID, authority, minimum in
            await self?.rememberUpdateRequired(minimum, for: libraryID, rotationAuthority: authority)
        }
    )
    var profileRuntime: PairedProfileActivityRuntime?
    var activeProfileAuthority: ProfileAuthority?
    /// True only for a locally sealed, exact-profile presentation opened while fresh control reconciliation runs.
    /// Its runtime is read-only and has no household/control capabilities.
    var optimisticallyRestoredProfile = false
    var generation: UInt64 = 0 { didSet { resumeFirstPaintWaiters() } }
    @ObservationIgnored var paintedGeneration: UInt64 = 0
    @ObservationIgnored var firstPaintWaiters: [CheckedContinuation<Void, Never>] = []
    /// Safety cap for waiting on first-paint before control reconciliation starts (`notePresentationPainted`).
    @ObservationIgnored public var firstPaintFallbackDelay: Duration = .milliseconds(120)
    /// Advances whenever Settings authority is published, including an A→B→A profile cycle within one
    /// session/control generation. Equality fences must never accept work admitted by the earlier A authority.
    var settingsAuthorityGeneration: UInt64 = 0
    /// Exact ownership for SIMKL mutations within one session/profile generation. A newer begin, direct connect, or
    /// disconnect retires an older authorization even when its transport ignores cooperative task cancellation.
    var simklOperationGeneration: UInt64 = 0
    private var work: Task<Void, Never>?
    var scheduledSync: Task<Void, Never>?
    var scheduledSyncID: UUID?
    var lastScheduledSync: (id: UUID, result: ScheduledSyncResult)?
    var downloadsSyncRevision: UInt64 = 0
    var livePlaybackSync: Task<Void, Never>?
    var durableDownloadsRefreshTask: Task<Void, Never>?
    var syncRequested = false
    var presentationActive = false
    /// Whether the pass for this stay in the foreground has been asked for, by whichever of the presentation change,
    /// the root's `syncOnForeground` or a surface's `synchronizeWithForeground` came first. Cleared when the app leaves
    /// the foreground, so each return to it makes one pass. A deactivated session is never activated again.
    var foregroundPassRequested = false
    var active = true
    var controlPassInProgress = false
    var playDispatchCancel: (() -> Void)?
    var playDispatchTargetID: String?
    var playDispatchGeneration: UInt64 = 0
    /// The TV's own last report behind `remotePlayback`, which an unanswered command reverts to.
    var reportedRemotePlayback: RemotePlayback?
    /// Watches the TV's writes until the last sent command is confirmed or its deadline passes.
    var transportConfirmation: Task<Void, Never>?
    let confirmationWindows: (awake: TimeInterval, waking: TimeInterval)
    let wakingHoldInterval: TimeInterval
    var playbackReceiptPoll: Task<Void, Never>?
    var cachedProfileEpisodeOpening: Task<Void, Never>?
    var remoteProfileKeyRotationInProgress = false
    /// The scheduled sync's debounce waits on this; injectable so tests need not wait it out for real.
    let sleep: @Sendable (Duration) async throws -> Void

    // swiftlint:disable:next function_body_length
    public init(session: HouseholdSession, http: any HTTPClient, edgeURL: URL, stateDirectory: URL,
                deviceIdentity: LibraryDeviceIdentityResolution, deviceName: String,
                resolveDisplay: DisplayResolver? = nil,
                resolveDetail: DetailResolver? = nil,
                resolveMaturity: MaturityResolver? = nil,
                addonApprovals: PairedAddonApprovalStore? = nil,
                secureStore: any SecureStore = InMemorySecureStore(),
                simklClientID: String = "",
                jobsHTTP: (any HTTPClient)? = nil,
                prepareProfileDirectory: @escaping DirectoryPreparation = { directory in
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                transportConfirmation: (awake: TimeInterval, waking: TimeInterval) = (
                    RemotePlayback.awakeConfirmation, RemotePlayback.wakingConfirmation
                ),
                wakingHoldInterval: TimeInterval = 3) async throws {
        self.sleep = sleep
        confirmationWindows = transportConfirmation
        self.wakingHoldInterval = wakingHoldInterval
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: session.libraryKey))
        householdSession = session
        householdSessionStore = HouseholdSessionStore(secure: secureStore)
        householdKey = session.libraryKey
        self.secureStore = secureStore
        administrationHTTP = http
        administrationEdgeURL = edgeURL
        namespaceID = keys.id
        guard stateDirectory.lastPathComponent == keys.id else {
            throw ConfigurationError.mismatchedStateDirectory
        }
        let settings = LibraryDeviceSettings(identity: deviceIdentity, name: deviceName)
        let addonApprovals = addonApprovals ?? PairedAddonApprovalStore(secure: InMemorySecureStore())
        let householdSettings = PairedHouseholdSettings(devices: settings, addons: addonApprovals)
        localDeviceID = deviceIdentity.id
        self.householdSettings = householdSettings
        serverConnector = ServerConnector(http: http)
        simklClient = simklClientID.isEmpty ? nil : SimklClient(httpClient: http, clientID: simklClientID)
        self.addonApprovals = addonApprovals
        hearthJobs = HearthJobsClient(http: jobsHTTP ?? http)
        inboxClient = InboxClient(http: http, baseURL: edgeURL)
        let legacyMetadata = PairedTitleMetadataResolver(
            detail: resolveDetail, item: resolveDisplay, maturity: resolveMaturity
        )
        self.legacyMetadata = legacyMetadata
        profileSelectionStore = try PairedProfileSelectionStore(stateDirectory: stateDirectory)
        profileAuthoritySnapshots = PairedProfileAuthoritySnapshotStore(
            stateDirectory: stateDirectory, householdKey: session.libraryKey
        )
        profileRuntimeFactory = PairedProfileActivityRuntimeFactory(
            householdDirectory: stateDirectory, http: http, edgeURL: edgeURL,
            deviceIdentity: { deviceIdentity }, resolveDisplay: resolveDisplay,
            resolveDetail: resolveDetail, resolveMaturity: resolveMaturity,
            prepareDirectory: prepareProfileDirectory
        )
        let legacyPlaybackSettings = PairedPlaybackSettings()
        self.legacyPlaybackSettings = legacyPlaybackSettings

        // Do not even start this I/O until fresh control proves the household is legacy. Profile launch must not
        // compete with an unused episode database or activity-log decode while painting its cached Home.
        openLegacyActivity = { @MainActor in
            async let openedActivityStore = Task.detached(priority: .userInitiated) {
                try SQLiteLibraryStore(path: stateDirectory.appendingPathComponent("library.sqlite").path)
            }.value
            async let openedLegacyEpisodes = Task.detached(priority: .userInitiated) {
                try EpisodeLibraryModel(path: stateDirectory.appendingPathComponent("episodes.sqlite").path,
                                        deviceID: deviceIdentity.id, initiallyActive: false)
            }.value
            let (activityStore, episodes) = try await (openedActivityStore, openedLegacyEpisodes)
            let model = Self.makeLegacyActivityModel(
                store: activityStore, deviceIdentity: deviceIdentity, metadata: legacyMetadata
            )
            let sync = try await RemoteLibrarySync.open(
                library: model, http: http, edgeURL: edgeURL, libraryKey: session.libraryKey,
                deviceIdentity: { deviceIdentity },
                statePath: stateDirectory.appendingPathComponent("activity-log.sqlite").path,
                episodes: episodes, settings: legacyPlaybackSettings, wireVersion: 5
            )
            sync.setActive(false)
            return LegacyActivityRuntime(model: model, episodes: episodes, sync: sync)
        }

        // The control pass owns an empty in-memory activity store. Until a fresh authenticated profiles observation
        // says this is a legacy household, no local activity can be staged or shown by this runtime.
        let controlModel = LibraryModel(store: InMemoryLibraryStore(), deviceIdentity: { deviceIdentity })
        async let openedControlSync = RemoteLibrarySync.open(
            library: controlModel, http: http, edgeURL: edgeURL, libraryKey: session.libraryKey,
            deviceIdentity: { deviceIdentity },
            statePath: stateDirectory.appendingPathComponent("control-log.sqlite").path,
            settings: householdSettings, wireVersion: 5
        )
        controlSync = try await openedControlSync
        controlSync.onUpdateRequired = { [weak self, weak source = controlSync] minimum in
            guard let source else { return }
            self?.receiveUpdateRequired(minimum, from: source)
        }
        refreshLibraryKeyRotationRecovery()
    }

    private static func makeLegacyActivityModel(
        store: SQLiteLibraryStore,
        deviceIdentity: LibraryDeviceIdentityResolution,
        metadata: PairedTitleMetadataResolver
    ) -> LibraryModel {
        let model = LibraryModel(store: store, deviceIdentity: { deviceIdentity })
        metadata.present(model)
        return model
    }

    /// The stable, non-secret LibraryWire id suitable for namespacing platform storage.
    public static func namespaceID(for session: HouseholdSession) -> String {
        LibraryWire.Keys(libraryKey: SymmetricKey(data: session.libraryKey)).id
    }

    // The explicit result/topology cases are the safety state machine; keeping them together makes fail-closed
    // transitions auditable.
    // swiftlint:disable:next cyclomatic_complexity
    public func start() async {
        guard active, !isSelectingProfile, !libraryKeyRotationInProgress else { return }
        cancelPlayDispatch()
        generation &+= 1
        let started = generation
        let openedCachedProfile = await openCachedProfileForPresentation(started: started)
        if !openedCachedProfile, case .updateRequired = status {
            // Keep the exclusive compatibility surface mounted while the same startup attempts a newer-wire
            // recovery. A successful reached-head pass replaces it below; this build's refusal leaves it terminal.
        } else if !openedCachedProfile {
            status = .checkingHousehold
        }
        if openedCachedProfile {
            // The sealed profile is already authoritative for read-only presentation. Wait for the UI's first
            // painted frame (bounded by `firstPaintFallbackDelay`) before control reconciliation opens episode/log
            // stores and decodes remote rows.
            await waitForFirstPaintOrFallback(generation: started)
            guard current(started) else { return }
        }
        let (result, firstObservation) = await synchronizeControl(expected: started)
        guard current(started) else { return }
        guard case .completed = result else {
            if case .updateRequired = result {
                // `synchronizeControl` already retired presentation into the exclusive compatibility state.
            } else if result == .moved {
                profileAuthoritySnapshots.clear()
                closeProfileActivity(using: nil, status: .moved)
            } else if !openedCachedProfile {
                status = .unavailable
            }
            return
        }
        var observation = firstObservation
        // A 404 legacy household may be created by this device's settings heartbeat. Read once more so activation
        // is based on an existing authenticated head, never merely on the successful write.
        if observation == nil, current(started) {
            let (confirmation, confirmedObservation) = await synchronizeControl(expected: started)
            guard current(started) else { return }
            guard case .completed = confirmation else {
                if case .updateRequired = confirmation {
                    // Preserve the terminal state installed by the confirming control pass.
                } else if confirmation == .moved {
                    profileAuthoritySnapshots.clear()
                    closeProfileActivity(using: nil, status: .moved)
                } else if !openedCachedProfile {
                    status = .unavailable
                }
                return
            }
            observation = confirmedObservation
        }
        guard current(started) else { return }
        // No reached-head observation is an outage/partial pass, not evidence against the last sealed authority.
        // Keep its read-only presentation mounted; every write/control capability remains closed.
        if observation == nil, openedCachedProfile { return }
        switch HouseholdLibraryActivityPolicy(authenticated: observation) {
        case .awaitingAuthenticatedControl:
            if optimisticallyRestoredProfile {
                profileAuthoritySnapshots.clear()
                closeProfileActivity(using: observation, status: .unavailable)
            } else { status = .unavailable }
        case .profileSelectionRequired:
            guard case .valid(let directory) = observation?.state else {
                status = .invalidProfileDirectory
                return
            }
            await openProfileHousehold(directory: directory, snapshot: observation!, started: started)
        case .invalidProfileDirectory:
            if optimisticallyRestoredProfile {
                profileAuthoritySnapshots.clear()
                closeProfileActivity(using: observation, status: .invalidProfileDirectory)
            } else { status = .invalidProfileDirectory }
        case .legacyHousehold:
            if optimisticallyRestoredProfile { closeProfileActivity(using: observation) }
            await openLegacyLibrary(started: started)
        }
    }

    public func syncOnForeground() {
        guard active else { return }
        switch status {
        case .ready:
            requestForegroundPass()
            if let library { scheduleDurableDownloadsRefresh(for: library) }
        case .profileSelectionRequired, .invalidProfileDirectory, .unavailable:
            requestForegroundPass()
        case .opening, .checkingHousehold, .syncingLegacyLibrary, .updateRequired, .moved:
            break
        }
    }

    /// Starts the foreground pass unless one is running or this stay in the foreground already asked for it.
    private func requestForegroundPass() {
        guard scheduledSync == nil, !foregroundPassRequested else { return }
        schedule(immediate: true)
        foregroundPassRequested = presentationActive
    }

    /// Keep authenticated remote playback current only while an app surface is visible. Ordinary foreground state
    /// checks every 30 seconds; once an exact remote position is fresh this matches web's five-second live cadence.
    public func setPresentationActive(_ value: Bool) {
        presentationActive = value
        if value, status == .ready {
            startLivePlaybackSync(expected: generation)
            // A pass still running read the state before the suspension, so the foreground pass follows it rather
            // than joining it.
            if !foregroundPassRequested {
                schedule(immediate: true)
                foregroundPassRequested = true
            }
        } else if !value {
            foregroundPassRequested = false
            livePlaybackSync?.cancel()
            livePlaybackSync = nil
        }
    }

    /// Selects a display-safe profile id. The exact key is resolved twice from fresh authenticated control state
    /// and never crosses this API boundary.
    public func selectProfile(_ id: ProfileDirectory.ProfileID, ownerPIN: String? = nil) async
        -> ProfileSelectionResult {
        guard active else { return .unavailable }
        guard !isSelectingProfile, !libraryKeyRotationInProgress,
              !controlPassInProgress, scheduledSync == nil else { return .busy }
        guard profileChoices.contains(where: { $0.id == id }),
              status == .profileSelectionRequired || activeProfile != nil else { return .unavailable }
        if activeProfile?.id == id { return .alreadyActive }
        let choice = profileChoices.first { $0.id == id }
        cancelPlayDispatch()
        isSelectingProfile = true
        defer {
            isSelectingProfile = false
            if syncRequested { schedule(immediate: true) }
        }
        if choice?.role == .visitor {
            return await activateVisitor(ownerPIN: ownerPIN, restoring: false, expected: generation)
        }
        return await activateProfile(id: id, ownerPIN: ownerPIN, restoring: false, expected: generation)
    }

    /// Awaitable fresh pass for lifecycle coordinators and user-requested refreshes. If a pass is already in flight,
    /// mark it for one coalesced follow-up: the existing pass may have captured its control head before this request.
    public func synchronize() async {
#if DEBUG
        synchronizeRequestsForTesting &+= 1
#endif
        schedule(immediate: true)
        let owned = scheduledSync
        await owned?.value
    }

    /// Joins the foreground pass the app root already requested, or starts that same pass when this surface observes
    /// activation first. Unlike an explicit user refresh, this must not queue a second fresh pass for one lifecycle
    /// transition merely because two visible owners observed it.
    public func synchronizeWithForeground() async {
        guard active else { return }
        requestForegroundPass()
        let owned = scheduledSync
        await owned?.value
    }

    public func retry() {
        guard active, status == .unavailable else { return }
        work?.cancel()
        work = Task { [weak self] in await self?.start() }
    }

    /// One approved add-on capability use. The previous download's own row schedules an immediate sync, whose control
    /// pass withdraws the capability until it reconciles. That is not a refusal: wait for the pass and ask once more
    /// while `fenced` still holds, so the next episode of a season is not dropped. A real change fails the fence.
    func performAcrossInFlightSync<T: Sendable>(
        while fenced: () -> Bool, _ operation: @escaping @Sendable ([URL]) async -> T
    ) async -> T? {
        if let result = await addonApprovals.perform(operation) { return result }
        guard isSyncInFlight else { return nil }
        await scheduledSyncFinished()
        guard fenced() else { return nil }
        return await addonApprovals.perform(operation)
    }

    /// Runs one source-resolution operation with the exact active profile's approved addon capabilities. Kid
    /// policy is re-evaluated both before and after the network work, so an approval/policy change or corrected
    /// Atlas maturity answer cannot publish a plan resolved under the old authority.
    public func withApprovedPlaybackAddons<T: Sendable>(
        for id: MediaIdentifier, from expectedLibrary: LibraryModel,
        operation: @Sendable ([URL], String?) async -> T
    ) async -> T? {
        guard active, !libraryKeyRotationInProgress,
              status == .ready, library === expectedLibrary, id.id.rawValue > 0,
              let playbackPreferences else { return nil }
        let expectedGeneration = generation
        let expectedAuthority = activeProfileAuthority
        let expectedTitleAuthority = expectedLibrary.presentationAuthorityRevision(for: id)
        guard let presentation = expectedLibrary.presentationLease(for: id) else { return nil }
        // This snapshot is minted inside the same profile/generation fence as the add-on capability. A caller
        // cannot accidentally rank a newly authorized profile's sources with the previous profile's language.
        let preferredAudioLanguage = playbackPreferences.preferredAudioLanguage
        let resolver = profileRuntime?.metadata ?? legacyMetadata
        guard await resolver.authorizes(id),
              current(expectedGeneration), library === expectedLibrary,
              activeProfileAuthority == expectedAuthority,
              expectedLibrary.presentationAuthorityRevision(for: id) == expectedTitleAuthority,
              expectedLibrary.permitsPresentation(presentation, for: id) else { return nil }
        guard let result = await addonApprovals.perform({ manifests in
            await operation(manifests, preferredAudioLanguage)
        }),
              current(expectedGeneration), library === expectedLibrary,
              activeProfileAuthority == expectedAuthority,
              expectedLibrary.presentationAuthorityRevision(for: id) == expectedTitleAuthority,
              expectedLibrary.permitsPresentation(presentation, for: id) else { return nil }
        guard await resolver.authorizes(id),
              current(expectedGeneration), library === expectedLibrary,
              activeProfileAuthority == expectedAuthority,
              expectedLibrary.presentationAuthorityRevision(for: id) == expectedTitleAuthority,
              expectedLibrary.permitsPresentation(presentation, for: id) else { return nil }
        return result
    }

    /// Cancels and fences every task before the caller changes the visible authority.
    public func deactivate() {
        guard active else { return }
        // Retire saved presentation work before any visible/session authority is cleared. In particular, a cached
        // profile can still have nil playback preferences, so the property observer below is not a sufficient fence.
        savedPresentationWrites.invalidate()
        active = false
        cancelPlayDispatch()
        generation &+= 1
        work?.cancel()
        scheduledSync?.cancel()
        livePlaybackSync?.cancel()
        playbackReceiptPoll?.cancel()
        playbackReceiptNoticeGeneration &+= 1
        playbackReceiptRecovery = .idle
        cachedProfileEpisodeOpening?.cancel()
        legacyActivityOpening?.cancel()
        syncRequested = false
        work = nil
        scheduledSync = nil
        scheduledSyncID = nil
        livePlaybackSync = nil
        playbackReceiptPoll = nil
        cachedProfileEpisodeOpening = nil
        legacyActivityOpening = nil
        activityModel?.onChange = nil
        legacyEpisodes?.setRuntimeActive(false)
        legacyPlaybackSettings.deactivate()
        legacyMetadata.deactivate()
        profileRuntime?.deactivate()
        profileRuntime = nil
        activeProfileAuthority = nil
        optimisticallyRestoredProfile = false
        controlSync.setActive(false)
        activitySync?.setActive(false)
        householdSettings.invalidatePINObservation()
        householdSettings.deactivate()
        addonApprovals.invalidate()
        library = nil
        episodes = nil
        devices = []
        playTargets = []
        remotePlayback = nil
        remoteActivity = []
        remotePlays = RemotePlays()
        playbackPreferences = nil
        presentationInterfaceLanguage = nil
        resetDownloadsForAuthority()
        trackerConnections = []
        pendingAddonApprovals = []
        installedAddons = []
        serverConnections = []
        profileChoices = []
        activeProfile = nil
        canManageDevices = false
        isSelectingProfile = false
    }

    func current(_ expected: UInt64) -> Bool {
        active && generation == expected && !Task.isCancelled
    }

    struct ProfileAuthority: Equatable {
        let generation: String?
        let entry: ProfileDirectory.Entry
    }

    struct SimklOperation {
        let id: UInt64
        let generation: UInt64
        let library: LibraryModel
        let authority: ProfileAuthority?
        let settings: PairedPlaybackSettings
        let client: SimklClient
    }

    enum ProfileAuthorization {
        case allowed(revalidate: SecondPassAuthorization)
        case pinRequired
        case incorrectPIN
        case unavailable
    }

    enum SecondPassAuthorization {
        case none
        case ownerPIN
        case soleOwnerWithoutPIN
        case sourceProfile(ProfileAuthority)
    }

    func startPlaybackReceiptPoll(retry: Bool = false) {
        playbackReceiptPoll?.cancel()
        playbackReceiptNoticeGeneration &+= 1
        let attempt = playbackReceiptNoticeGeneration
        guard active, status == .ready, let library, let episodes else {
            playbackReceiptRecovery = .resolved(.unavailable, retry: retry)
            return
        }
        let household = controlSync.openLog()
        let activity = profileRuntime?.playbackReceiptLog() ?? activitySync.openLog()
        guard let household, let activity else {
            playbackReceiptRecovery = .resolved(.unavailable, retry: retry)
            return
        }
        let rows: any PlaybackReceiptRows = profileRuntime == nil
            ? activity
            : SplitHouseholdPlaybackReceiptRows(household: household, owner: activity)
        let effects = PairedPlaybackReceiptEffects(library: library, episodes: episodes)
        let started = generation
        let receiptHTTP = administrationHTTP
        let receiptBaseURL = administrationEdgeURL
        playbackReceiptRecovery = .pending
        playbackReceiptPoll = Task { @MainActor [weak self] in
            let drainer = await household.playbackReceiptDrainer(
                http: receiptHTTP, baseURL: receiptBaseURL, rows: rows, effects: effects,
                isCurrent: { [weak self] in
                    guard let self else { return false }
                    return self.current(started) && self.status == .ready
                }
            )
            guard let self, self.current(started), self.status == .ready,
                  self.playbackReceiptNoticeGeneration == attempt else { return }
            _ = await household.ensurePlaybackReceiptDropbox(
                http: self.administrationHTTP, baseURL: self.administrationEdgeURL
            )
            guard self.current(started), self.status == .ready,
                  self.playbackReceiptNoticeGeneration == attempt else { return }
            let outcome = await drainer.drainOutcome(retry: retry)
            guard self.current(started), self.status == .ready,
                  self.playbackReceiptNoticeGeneration == attempt else { return }
            self.playbackReceiptRecovery = .resolved(outcome, retry: retry)
        }
    }

    /// Performs exactly one user-requested attempt. No timer, polling loop, player, or decoder is retained.
    public func retryPlaybackReceipts() {
        guard active, status == .ready else { return }
        startPlaybackReceiptPoll(retry: true)
    }

    public func dismissPlaybackReceiptRecovery() {
        if playbackReceiptRecovery == .recovered { playbackReceiptRecovery = .idle }
    }

    func synchronizeControl(expected: UInt64)
        async -> (RemoteLibrarySync.Result, ProfileDirectorySnapshot?) {
        guard !controlPassInProgress else { return (.busy, nil) }
        controlPassInProgress = true
        defer { controlPassInProgress = false }
        householdSettings.invalidatePINObservation()
        householdSettings.invalidateServerAuthorization()
        await householdSettings.invalidateAddonObservation()
        // Capability use is fenced by the invalidation above. Retain display-safe projections during the
        // network pass so a settings edit does not make whole sections disappear and reappear.
        guard current(expected) else { return (.inactive, nil) }
        let result = await controlSync.sync()
        remoteProfileKeyRotationInProgress = await controlSync.openLog()?.profileSetupInProgress == true
        refreshLibraryKeyRotationRecovery()
        if case .updateRequired(let minimum) = result, current(expected) {
            let blocked = Status.updateRequired(minimum: minimum)
            if profileRuntime != nil { closeProfileActivity(using: nil, status: blocked) } else { closeActivity(as: blocked) }
            return (result, nil)
        }
        guard current(expected), case .completed = result,
              let observation = await controlSync.authenticatedControlObservation(
                  group: "keys", key: "parentalPIN"
              ), current(expected) else { return (result, nil) }
        householdSettings.acceptPINObservation(observation.setting)
        await refreshAddonApprovals(expected: expected)
        serverConnections = await householdSettings.serverSnapshot() ?? []
        return (result, observation.profileDirectory)
    }

    func refreshAddonApprovals(expected: UInt64) async {
        let snapshot = await householdSettings.addonSnapshot()
        guard current(expected) else { return }
        pendingAddonApprovals = snapshot?.pending ?? []
        // Compared before `installedAddons` is assigned: emptying it resets the tracked set.
        let observed = snapshot.map { AddonCapabilities(approved: $0.approved, trusted: $0.trusted) }
            ?? AddonCapabilities()
        let changed = observed != observedAddonCapabilities
        installedAddons = snapshot?.installed ?? []
        observedAddonCapabilities = observed
        if changed { advanceAddonAuthority() }
    }

    private func advanceAddonAuthority() {
        addonRevision &+= 1
        onAddonAuthorityChanged?()
    }

    func refreshDevices(expected: UInt64, canManage explicitCanManage: Bool? = nil) async {
        let snapshot = await householdSettings.deviceCapabilities()
        guard current(expected) else { return }
        devices = snapshot.devices
        playTargets = snapshot.playTargets
        if let targetID = playDispatchTargetID,
           !snapshot.playTargets.contains(where: { $0.id == targetID }) {
            cancelPlayDispatch(clearRemotePlayback: true)
        }
        if let playback = remotePlayback,
           !snapshot.playTargets.contains(where: {
               $0.id == playback.target.id && Self.supportsTransport($0)
           }) {
            remotePlayback = nil
        }
    }

    var currentAuthorityToken: String? {
        guard active, status == .ready, canManageDevices, !libraryKeyRotationInProgress else { return nil }
        if let activeProfile {
            guard activeProfile.role == .owner,
                  let householdGeneration = activeProfileAuthority?.generation else { return nil }
            return "\(generation):\(householdGeneration):\(activeProfile.id.rawValue)"
        }
        // A freshly authenticated absent profile directory is the legacy household authority. It has no profile to
        // impersonate and no household-generation field, so bind recovery administration to this exact session pass.
        guard profileRuntime == nil, profileChoices.isEmpty, library === activityModel else { return nil }
        return "\(generation):legacy:\(namespaceID)"
    }
}
// swiftlint:enable file_length
