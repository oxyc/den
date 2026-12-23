import DenKit
import DenLibraryClient
import Foundation
import Observation
// swiftlint:disable file_length

/// A local runtime identity for profile-owned work. This is deliberately not a profile-directory or wire-format
/// identifier: that contract is not shipped yet. The existing Owner keeps the unsuffixed persistence namespace,
/// while later sessions can use their stable directory id without adding a second activity path.
struct ProfileIdentity: Hashable, Sendable {
    let rawValue: String

    static let existingOwner = Self(rawValue: "owner")

    func defaultsKey(_ legacyKey: String) -> String {
        self == .existingOwner ? legacyKey : "\(legacyKey).profile.\(rawValue)"
    }
}

enum ProfileMode: String, Codable, Sendable {
    case owner
    case kid
    case visitor
}

/// Owner-managed numeric playback policy carried by a profile-directory entry. Atlas supplies one conservative
/// normalized age for a title; this type only decides it and deliberately has no writer in a Kid session.
struct ProfileContentPolicy: Equatable, Sendable {
    enum UnknownRatings: String, Codable, Sendable { case allow, block }

    /// nil means there is no numeric age ceiling. This is independent from `unknownRatings`: `{nil, block}`
    /// allows every title with a known rating while still failing closed when no rating is available.
    let maximumAge: Int?
    let unknownRatings: UnknownRatings
    let allowedTitles: Set<MediaIdentifier>

    init(maximumAge: Int?, unknownRatings: UnknownRatings,
         allowedTitles: Set<MediaIdentifier> = []) {
        self.maximumAge = maximumAge.map { max(0, $0) }
        self.unknownRatings = unknownRatings
        self.allowedTitles = allowedTitles
    }

    /// No numeric ceiling and unrated titles allowed. This is a fact about the numeric policy only: a Kid still has
    /// Atlas's audience gate and warning veto, so callers must not read it as "Atlas has nothing to say".
    var permitsEverything: Bool { maximumAge == nil && unknownRatings == .allow }

    func blocks(_ id: MediaIdentifier, minimumAge: Int?) -> Bool {
        guard !allowedTitles.contains(id) else { return false }
        guard let minimumAge else { return unknownRatings == .block }
        guard let maximumAge else { return false }
        return minimumAge > maximumAge
    }

    /// The decision on atlas's answer for a title. `evidence == nil` means atlas could not be asked - no dataset
    /// addon, unreachable, an answer that would not decode. That is unknown maturity, and the policy's own
    /// `unknownRatings` decides it: `block` (Kid) refuses, `allow` (an Owner's migrated ceiling) admits.
    func blocks(_ id: MediaIdentifier, evidence: AtlasTitleMaturity?) -> Bool {
        blocks(id, minimumAge: evidence?.minimumAge)
    }

    /// A Kid's direct-read decision belongs to Atlas because it includes audience and veto evidence that is not
    /// represented by `minimumAge`. `nil` preserves compatibility with an older Atlas by using the age rule.
    func blocks(_ id: MediaIdentifier, evidence: AtlasTitleMaturity?, atlasEligible: Bool?) -> Bool {
        guard !allowedTitles.contains(id) else { return false }
        if let atlasEligible { return !atlasEligible }
        return blocks(id, evidence: evidence)
    }

    /// True when adopting `self` cannot expose anything `current` blocked. Age, unknown ratings and explicit title
    /// exceptions are independent dimensions; tightening one while loosening another is therefore not safe without
    /// the Owner PIN.
    func isAtLeastAsRestrictive(as current: ProfileContentPolicy) -> Bool {
        let unknownIsNoLooser = current.unknownRatings == .allow || unknownRatings == .block
        let ageIsNoLooser: Bool = switch (maximumAge, current.maximumAge) {
        case (_, nil): true
        case (nil, _?): false
        case (let proposed?, let current?): proposed <= current
        }
        return ageIsNoLooser
            && unknownIsNoLooser
            && allowedTitles.isSubset(of: current.allowedTitles)
    }

    static func changeRequiresOwnerPIN(from current: ProfileContentPolicy?,
                                       to proposed: ProfileContentPolicy?) -> Bool {
        switch (current, proposed) {
        case (nil, _?): false
        case (_?, nil): true
        case (nil, nil): false
        case (let current?, let proposed?): !proposed.isAtLeastAsRestrictive(as: current)
        }
    }
}

/// What a session may send outside its device or use to personalize discovery. These are explicit so a local
/// Visitor library cannot accidentally acquire Owner behavior merely by satisfying the common store protocol.
struct ProfileCapabilities: Equatable, Sendable {
    let syncsLibrary: Bool
    let writesTrackers: Bool
    let acceptsAssistantWrites: Bool
    let personalizesDiscovery: Bool
    /// The current queue is bound to Owner's activity log and device namespace. Restricted sessions must not
    /// observe or mutate it until downloads move behind the same profile-owned store boundary as activity.
    let managesDownloads: Bool

    static let owner = Self(syncsLibrary: true, writesTrackers: true,
                            acceptsAssistantWrites: true, personalizesDiscovery: true, managesDownloads: true)
    static let visitor = Self(syncsLibrary: false, writesTrackers: false,
                              acceptsAssistantWrites: false, personalizesDiscovery: false, managesDownloads: false)
    /// Debug previews use a durable local Kid library until the wire-5 directory can supply the real encrypted
    /// profile library. It may personalize its own local rows, but it cannot leak writes outside the device.
    static let previewKid = Self(syncsLibrary: false, writesTrackers: false,
                                 acceptsAssistantWrites: false, personalizesDiscovery: true, managesDownloads: false)
    /// The dormant opener has not yet been given a profile-scoped tracker transport. Claiming tracker writes here
    /// would route an Owner action into an empty facade and make it look delivered.
    static let persistentOwner = Self(syncsLibrary: true, writesTrackers: false,
                                      acceptsAssistantWrites: true, personalizesDiscovery: true, managesDownloads: true)
    static let persistentKid = Self(syncsLibrary: true, writesTrackers: false,
                                    acceptsAssistantWrites: false, personalizesDiscovery: true, managesDownloads: false)
}

/// A generation token for profile-owned asynchronous work. Cancellation asks cooperative work to stop; this token
/// is the second half of the boundary, preventing a request that ignored cancellation from publishing after its
/// session has been replaced.
@MainActor
final class ProfileRuntimeFence {
    private weak var runtime: ProfileRuntime?
    private let generation: UInt64

    fileprivate init(runtime: ProfileRuntime, generation: UInt64) {
        self.runtime = runtime
        self.generation = generation
    }

    var isCurrent: Bool { runtime?.isCurrent(generation) == true }

    @discardableResult
    func commit(_ apply: () -> Void) -> Bool {
        guard isCurrent else { return false }
        apply()
        return true
    }
}

/// Owns every retained task started for one profile session. `cancelAll()` invalidates the generation before it
/// cancels tasks, so even non-cooperative work cannot apply through a fence after a profile switch.
@MainActor
final class ProfileRuntime {
    private var generation: UInt64 = 0
    private var active = false
    private var invalidationObservers: [() -> Void] = []

    func onInvalidation(_ observer: @escaping () -> Void) { invalidationObservers.append(observer) }
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var namedTasks: [String: UUID] = [:]

    var isActive: Bool { active }
    var authorityGeneration: UInt64 { generation }
    var fence: ProfileRuntimeFence { ProfileRuntimeFence(runtime: self, generation: generation) }

    @discardableResult
    func launch(_ operation: @escaping @MainActor (ProfileRuntimeFence) async -> Void) -> Task<Void, Never> {
        start(named: nil, operation: operation)
    }

    @discardableResult
    func replaceTask(named name: String,
                     operation: @escaping @MainActor (ProfileRuntimeFence) async -> Void) -> Task<Void, Never> {
        cancelTask(named: name)
        return start(named: name, operation: operation)
    }

    func cancelTask(named name: String) {
        guard let id = namedTasks.removeValue(forKey: name) else { return }
        tasks.removeValue(forKey: id)?.cancel()
    }

    fileprivate func activate() {
        active = true
    }

    fileprivate func cancelAll() {
        active = false
        generation &+= 1
        invalidationObservers.forEach { $0() }
        invalidationObservers.removeAll()
        let running = tasks.values
        tasks.removeAll()
        namedTasks.removeAll()
        for task in running { task.cancel() }
    }

#if DEBUG
    func cancelAllAndWaitForTesting() async {
        let running = Array(tasks.values)
        cancelAll()
        for task in running { await task.value }
    }
#endif

    fileprivate func isCurrent(_ candidate: UInt64) -> Bool {
        active && generation == candidate
    }

    private func start(named name: String?,
                       operation: @escaping @MainActor (ProfileRuntimeFence) async -> Void) -> Task<Void, Never> {
        guard active else {
            let task = Task<Void, Never> {}
            task.cancel()
            return task
        }
        let id = UUID()
        let token = fence
        let task = Task { [weak self] in
            await operation(token)
            self?.finished(id: id, named: name)
        }
        tasks[id] = task
        if let name { namedTasks[name] = id }
        return task
    }

    private func finished(id: UUID, named name: String?) {
        tasks.removeValue(forKey: id)
        if let name, namedTasks[name] == id { namedTasks.removeValue(forKey: name) }
    }
}

/// The profile-owned part of the running app graph. This boundary carries no library key or persistence policy:
/// until profiles are explicitly enabled, the existing library remains the only Owner library and follows its
/// existing storage and sync paths unchanged.
@MainActor
protocol ProfileStore: AnyObject {
    var library: LibraryModel { get }
    var episodeProgress: EpisodeProgressStore { get }
    var watchSync: WatchSync { get }
    var pushOutbox: PushOutbox { get }
}

/// Adapts the existing app graph to `ProfileStore` without copying state or introducing an Owner-specific path.
/// A later persistent profile can build this same adapter with another set of backing stores.
@MainActor
final class ExistingProfileStore: ProfileStore {
    let library: LibraryModel
    let episodeProgress: EpisodeProgressStore
    let watchSync: WatchSync
    let pushOutbox: PushOutbox

    init(library: LibraryModel, episodeProgress: EpisodeProgressStore,
         watchSync: WatchSync, pushOutbox: PushOutbox) {
        self.library = library
        self.episodeProgress = episodeProgress
        self.watchSync = watchSync
        self.pushOutbox = pushOutbox
    }
}

/// The active profile projection consumed by `AppModel`. Keeping the session separate from the root graph lets a
/// future coordinator replace only profile-owned state while household services remain alive.
@MainActor
@Observable
final class ProfileSession {
    let identity: ProfileIdentity
    /// Distinguishes a reopened session from the fenced instance it replaces even when both name the same profile.
    /// RootView includes this in its task key so every profile-owned background loop restarts on key/policy refresh.
    var runtimeInstanceID: ObjectIdentifier { ObjectIdentifier(self) }
    /// Stable only for one uninterrupted activation. Switching away invalidates it even if this same session object
    /// is later selected again, preventing async Owner work from surviving an Owner → restricted → Owner ABA.
    var runtimeAuthorityID: String { "\(runtimeInstanceID):\(runtime.authorityGeneration)" }
    let mode: ProfileMode
    let store: any ProfileStore
    /// Personal playback and discovery choices belong to the active profile. Household choices such as region,
    /// services and credentials remain on `AppModel.ownerPreferences` and are never written through this object
    /// by a restricted profile.
    let preferences: UserPreferences
    /// Profile-scoped namespaced addon saved items, progress, and playback receipts (`addon-state-v1`).
    /// Visitor sessions stay strictly in memory (`defaults: nil`) and never write or sync.
    let addonState: AddonContentStateStore
    /// nil keeps the legacy Owner/Visitor certification ceiling. Persistent Kid sessions will receive this from
    /// the owner-written household directory; the profile library never owns or mutates it.
    let contentPolicy: ProfileContentPolicy?
    let capabilities: ProfileCapabilities
    /// Visitor deliberately shares the live Owner policy object: it neither defaults to unrestricted nor gains a
    /// policy writer of its own. The optional keeps the seam usable in narrow unit-test/preview constructions.
    let ownerPolicy: ParentalControls?
    /// The titles an Owner approved for this Kid (profiles-v1 §5.1), read live from the household control log. Only
    /// a persistent Kid session carries one: an approval lifts the policy for that Kid and title alone, and no
    /// other session can see it. Read-only - there is no writer here.
    var titleApprovals: (@MainActor () async -> Set<MediaIdentifier>)?
    /// Exact presentation authority for persistent profiles. The resolver keeps the policy scope global and advances
    /// only the title epochs whose Owner approval changed, so an unrelated edit leaves retained work and caches warm.
    @ObservationIgnored var presentationResolver: PairedTitleMetadataResolver?
    @ObservationIgnored let savedPresentationWrites = SavedPresentationWriteAuthority()
    /// Whole-page cache authority includes the sorted exact-approval set. It may return to an earlier value after an
    /// A→B→A edit; `savedPresentationWrites` is the monotonic final-install fence that makes that safe.
    private(set) var presentationCacheScope: String?
    /// The most recent selective change, consumed by retained projections that need the exact changed-title set.
    private(set) var presentationChange: LibraryModel.PresentationChange?
    /// Reopens the saved presentation under a changed exact authority without replacing this profile session.
    @ObservationIgnored var onPresentationCacheAuthorityChanged: (() -> Void)?
    /// The active activity log belongs to the profile session even though the current pre-split log also carries
    /// household configuration. Moving it here prevents a future switch from combining one profile's stores with
    /// another profile's sync/poll state.
    var librarySync: LibraryLogSync? {
        didSet { librarySync?.setProfileRuntimeActive(runtime.isActive) }
    }
    let runtime = ProfileRuntime()
    /// Watched history and Continue Watching for this profile, worked out off the main thread.
    @ObservationIgnored let watchedProjection: WatchedProjection

    /// Retained discovery state is personal because its order and warm players are derived from activity. Keeping it
    /// on the session makes a later profile switch select another cache instead of showing the previous viewer's.
    var featuredSlide: [String: Int] = [:]
    var featuredItems: [String: [MediaItem]] = [:]
    /// Each billboard surface's trailer players. Not observed: no view draws from it, the billboard hands the
    /// player it shows to its own state.
    @ObservationIgnored var featuredTrailers: [String: FeaturedTrailers] = [:]
    var featuredRanked: Set<String> = []
    /// Each billboard surface's kept atlas answers, decoded once (`FeaturedRanking.keptSlides`). Not observed: it is
    /// filled while a screen's `body` asks whether one exists.
    @ObservationIgnored var featuredKept: [String: KeptAnswers] = [:]
    /// Home's saved page for this session, decoded off the main actor from activation on (`SavedHome.open`).
    @ObservationIgnored var savedHome: SavedHome?

    init(identity: ProfileIdentity, mode: ProfileMode = .owner, store: any ProfileStore,
         preferences: UserPreferences,
         contentPolicy: ProfileContentPolicy? = nil,
         capabilities: ProfileCapabilities = .owner, ownerPolicy: ParentalControls? = nil,
         librarySync: LibraryLogSync? = nil) {
        self.identity = identity
        self.mode = mode
        self.store = store
        watchedProjection = WatchedProjection(episodes: store.episodeProgress, library: store.library)
        self.preferences = preferences
        let addonState = AddonContentStateStore(defaults: mode == .visitor ? nil : preferences.storageDefaults)
        self.addonState = addonState
        if mode != .visitor {
            preferences.observeReload { [weak addonState] in addonState?.reload() }
        }
        self.contentPolicy = contentPolicy
        self.capabilities = capabilities
        self.ownerPolicy = ownerPolicy
        self.librarySync = librarySync
        // Sessions returned by a storage opener are candidates until HouseholdModel activates them. LibraryLogSync
        // defaults live for the legacy single-profile graph, so explicitly hold candidate transports inactive.
        librarySync?.setProfileRuntimeActive(false)
    }

    var library: LibraryModel { store.library }
    var episodeProgress: EpisodeProgressStore { store.episodeProgress }
    var watchSync: WatchSync { store.watchSync }
    var pushOutbox: PushOutbox { store.pushOutbox }
    /// The only activity allowed to seed an external recommendation or change a discovery query. Visitor retains
    /// local progress for the stay, but exposes an empty taste profile everywhere beyond that local library UI.
    var discoveryRecords: [LibraryRecord] {
        capabilities.personalizesDiscovery ? library.presentedActiveRecords : []
    }
    /// Whether `discoveryRecords` holds anything, without copying the library to find out.
    var hasDiscoveryRecords: Bool {
        capabilities.personalizesDiscovery && library.hasPresentedActiveRecords
    }

    /// Install the resolver before a persistent session can become active. Kid starts fail-closed until a fresh,
    /// authenticated household pass supplies its exact approvals; Owner is unrestricted immediately.
    func installPresentationResolver(_ resolver: PairedTitleMetadataResolver) {
        presentationResolver = resolver
        if mode == .kid, let policy = contentPolicy {
            _ = resolver.activateKid(identity: identity.rawValue, policy: .init(
                maximumAge: policy.maximumAge,
                unknownRatings: policy.unknownRatings == .block ? .block : .allow
            ), approved: [])
        } else {
            _ = resolver.activateUnrestricted(identity: identity.rawValue)
        }
        resolver.present(library)
        _ = applyPresentationAuthorization(from: resolver)
    }

    /// Publish a freshly authenticated approval replacement. An identical reached-head pass is a complete no-op.
    @discardableResult
    func replaceTitleApprovals(_ approved: Set<MediaIdentifier>) -> LibraryModel.PresentationChange? {
        guard mode == .kid, let policy = contentPolicy, let resolver = presentationResolver else { return nil }
        _ = resolver.activateKid(identity: identity.rawValue, policy: .init(
            maximumAge: policy.maximumAge,
            unknownRatings: policy.unknownRatings == .block ? .block : .allow
        ), approved: approved)
        return applyPresentationAuthorization(from: resolver)
    }

    /// Replace the Atlas generation behind this profile's resolver. The same synchronous boundary retires every
    /// title and saved presentation admitted by old provider evidence while preserving exact Owner approvals.
    func replacePresentationProvider(revision: UInt64) {
        guard let resolver = presentationResolver else { return }
        let priorCacheScope = presentationCacheScope
        _ = resolver.replaceMaturityProvider(revision: revision)
        if let scope = resolver.currentScope(),
           let change = library.retirePresentationAdmissions(scope: scope) {
            presentationChange = change
        }
        guard let cacheScope = resolver.currentPresentationCacheScope()?.rawValue,
              priorCacheScope != cacheScope else { return }
        savedPresentationWrites.invalidate()
        presentationCacheScope = cacheScope
        if priorCacheScope != nil { onPresentationCacheAuthorityChanged?() }
    }

    /// Re-authorize one retained title under its exact epoch and return the synchronous lease every action carries.
    func presentationLease(for id: MediaIdentifier) async -> LibraryModel.PresentationLease? {
        guard let resolver = presentationResolver else { return library.presentationLease(for: id) }
        let expected = library.presentationAuthorityRevision(for: id)
        guard await resolver.authorizes(id), let scope = resolver.currentScope() else { return nil }
        return library.admitPresentation(id, scope: scope, ifCurrent: expected)
    }

    private func applyPresentationAuthorization(from resolver: PairedTitleMetadataResolver)
        -> LibraryModel.PresentationChange? {
        guard let authorization = resolver.presentationAuthorization(),
              let cacheScope = resolver.currentPresentationCacheScope()?.rawValue else { return nil }
        let priorCacheScope = presentationCacheScope
        let change = library.authorizePresentation(authorization) { [savedPresentationWrites] in
            savedPresentationWrites.invalidate()
        }
        presentationCacheScope = cacheScope
        if change.changed {
            presentationChange = change
            if priorCacheScope != nil, priorCacheScope != cacheScope { onPresentationCacheAuthorityChanged?() }
        }
        return change
    }

    fileprivate func activateRuntime() {
        // Open durable writes before publishing a current profile generation. A task can therefore observe the
        // profile as current only after its SQLite commit fence accepts that authority.
        library.setRuntimeActive(true)
        runtime.activate()
        librarySync?.setProfileRuntimeActive(true)
    }

    func deactivateRuntime() {
        // Close the SQLite commit fence before invalidating the profile generation. A write already inside the
        // fence linearizes first while this authority is still current; a queued write is refused before the
        // replacement becomes visible. The sync object's private debounce/retry cancellation is then cleanup.
        library.setRuntimeActive(false)
        runtime.cancelAll()
        librarySync?.setProfileRuntimeActive(false)
    }

#if DEBUG
    func retireTestFixtureWork() async {
        library.setRuntimeActive(false)
        await runtime.cancelAllAndWaitForTesting()
        if let librarySync { await librarySync.retireTestFixtureWork() }
        await episodeProgress.ready()
        await episodeProgress.displayHydration?.value
    }
#endif
}

/// The stable household root. This first inactive slice owns only the active-profile slot; household/profile setting
/// partitioning waits for the den-spec contract, so today's shared services remain on `AppModel` unchanged.
@MainActor
@Observable
final class HouseholdModel {
    private(set) var activeProfile: ProfileSession
    /// The Owner's preferences, which are what this Apple TV held for the household before every preference became
    /// its profile's. Another profile is given the ones it has not decided, once, when it first becomes active.
    @ObservationIgnored private let seedPreferences: UserPreferences
    @ObservationIgnored private var profileActivationObservers: [(ProfileSession) -> Void] = []
    @ObservationIgnored private var profileBoundaryObservers: [() -> Void] = []
    @ObservationIgnored private var profilePurgeObservers: [(ProfileIdentity) -> Void] = []

    init(activeProfile: ProfileSession) {
        self.activeProfile = activeProfile
        seedPreferences = activeProfile.preferences
        UserPreferences.householdSeed = activeProfile.preferences
        activeProfile.activateRuntime()
        UserPreferences.activate(activeProfile.preferences)
    }

    /// Used by the future coordinator after it has fenced/cancelled the old session's work. Nothing in the current app
    /// invokes this, so launch and runtime behavior remain single-Owner.
    func activate(_ profile: ProfileSession) {
        guard activeProfile !== profile else { return }
        activeProfile.deactivateRuntime()
        // Preferences are per profile (profiles-v1 §6): a profile other than the Owner starts from the Owner's once.
        // One that syncs its own library waits for its first pull (`SettingsLogBridge.pulled`), so the library's own
        // settings, cleared ones included, are never seeded over.
        if profile.preferences !== seedPreferences, !profile.capabilities.syncsLibrary {
            profile.preferences.seedUndecided(from: seedPreferences)
        }
        UserPreferences.activate(profile.preferences)
        profile.activateRuntime()
        activeProfile = profile
        profileBoundaryObservers.forEach { $0() }
        profileActivationObservers.forEach { $0(profile) }
    }

    /// Fence every task owned by the current session before destructive profile cleanup. If cleanup fails, the
    /// same session remains selected and can be resumed with a new generation; the target is never activated.
    func suspendActiveProfileForTransition() -> ProfileSession {
        activeProfile.deactivateRuntime()
        return activeProfile
    }

    func resumeActiveProfileAfterFailedTransition(_ profile: ProfileSession) {
        guard activeProfile === profile else { return }
        profile.activateRuntime()
    }

    /// A persistent target failed after Visitor storage was already retired. Represent launch-style recovery with
    /// the provisional Owner slot, but keep it fenced and do not publish an activation to profile-owned services.
    func quarantineForProfileRecovery(_ profile: ProfileSession) {
        activeProfile.deactivateRuntime()
        profile.deactivateRuntime()
        UserPreferences.activate(profile.preferences)
        activeProfile = profile
        profileBoundaryObservers.forEach { $0() }
    }

    /// Process-wide state that belongs to one viewing session (Kid Settings opened with the PIN, a trailer handoff) registers
    /// here to be dropped whenever the active slot changes hands, including the fenced recovery slot that
    /// publishes no activation. Unlike `observeProfileActivation` this never fires on registration.
    func observeProfileBoundary(_ observer: @escaping () -> Void) {
        profileBoundaryObservers.append(observer)
    }

    /// Authenticated deletion and Visitor disposal are privacy boundaries, unlike an ordinary switch where a
    /// short-lived settled stream answer may remain warm for the persistent profile.
    func purgeProfile(_ identity: ProfileIdentity) {
        profilePurgeObservers.forEach { $0(identity) }
    }

    func observeProfilePurge(_ observer: @escaping (ProfileIdentity) -> Void) {
        profilePurgeObservers.append(observer)
    }

    /// Household services that stay process-wide can follow the active profile without owning switching policy.
    /// Registering also publishes the current session, so initialization and later switches use one path.
    func observeProfileActivation(_ observer: @escaping (ProfileSession) -> Void) {
        profileActivationObservers.append(observer)
        observer(activeProfile)
    }
}
