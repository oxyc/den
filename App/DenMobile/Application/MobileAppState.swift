import CryptoKit
import DenKit
import DenLibraryClient
import Foundation
import Observation
import UIKit

// This composition root intentionally keeps secure-session lifecycle and storage teardown in one auditable place.
// swiftlint:disable file_length

/// DenKit's shared pass, named apart from `MobileAppState.NewEpisodePass` (this app's record of one run of it). The
/// module can't qualify it: DenKit also declares a type named `DenKit`.
private typealias SharedNewEpisodePass<Input: Sendable> = NewEpisodePass<Input>

/// iOS-owned lifecycle and storage composition around the shared Apple library client.
///
/// A paired household is never allowed to fall back to the unrelated local-only database implicitly. Profile
/// activity stays in household-namespaced, platform-protected storage composed through the shared client.
@MainActor
@Observable
// The composition root deliberately owns every secure-session transition in one auditable state machine.
// swiftlint:disable:next type_body_length
final class MobileAppState {
    private struct AvailabilityAddonConfiguration: Equatable {
        let owner: String
        let addons: [String]
    }
    private(set) var localLibrary: LibraryModel? {
        willSet {
            if localLibrary !== newValue { newEpisodeScheduleAuthority.invalidate() }
        }
    }
    private(set) var localEpisodes: EpisodeLibraryModel? {
        willSet {
            if localEpisodes !== newValue { newEpisodeScheduleAuthority.invalidate() }
        }
    }
    /// Main-actor mirror of the local episode actor's revision. SwiftUI cannot observe actor-isolated state
    /// directly, so every local mutation publishes through this fence while paired sessions keep using their
    /// existing synchronized `episodeRevision`.
    private(set) var localEpisodeRevision = 0
    @ObservationIgnored private var followNotificationProfileKey: String?
    @ObservationIgnored private var followNotificationMetadataRevision: Int?
    private(set) var pairedLibrarySession: PairedLibrarySession? {
        willSet {
            if pairedLibrarySession !== newValue {
                if let profile = followNotificationProfileKey
                    ?? pairedLibrarySession.flatMap(MobileFollowUpdateNotifications.profileKey) {
                    MobileFollowUpdateNotifications.retire(profile: profile)
                }
                followNotificationProfileKey = nil
                followNotificationMetadataRevision = nil
                onCommandSearchAuthorityWillChange?()
                newEpisodeScheduleAuthority.invalidate()
                retireExternalContent()
            }
        }
    }
    private(set) var homeOpeningSnapshot: MobileHomeOpeningSnapshot?
    @ObservationIgnored private var homeOpeningTask: Task<MobileHomeOpeningSnapshot?, Never>?
    @ObservationIgnored private var homeOpeningID = UUID()
    @ObservationIgnored private var homeOpeningKey: String?
    private(set) var householdSession: HouseholdSession?
    /// Metadata/discovery transport only. Library capabilities stay captured inside the client and are never
    /// projected through mobile views.
    private(set) var discoveryClient: TMDBClient
    private(set) var startupError: String?
    private(set) var householdOpenError: String?
    private(set) var sessionNotice: String?
    private(set) var sessionState: SessionState = .loading {
        willSet {
            if sessionState != newValue { newEpisodeScheduleAuthority.invalidate() }
        }
    }
    private(set) var joinPhase: JoinPhase = .idle
    private(set) var didStart = false
    private var didPruneDiskCaches = false
    /// The launch-time bound on every `Caches/den` disk store, the same call Apple TV makes. A test run skips it, as
    /// there, so a fixture never prunes the developer's real caches; a test substitutes its own.
    var pruneDiskCaches: @Sendable () -> Void = {
        guard !TestRunEdgeGuard.isTestRun(arguments: ProcessInfo.processInfo.arguments,
                                          environment: ProcessInfo.processInfo.environment) else { return }
        DiskCacheStore.pruneAll()
    }
    private(set) var isContinuingLocally = false {
        willSet {
            if isContinuingLocally != newValue { newEpisodeScheduleAuthority.invalidate() }
        }
    }
    private(set) var householdKeyRotationInFlight = false
    private(set) var householdKeyRotationSucceeded = false
    /// The current library's new episodes (`checkNewEpisodes`), most recently found first.
    private(set) var newEpisodes: [NewEpisode] = [] {
        didSet { newEpisodeMarks.replace(with: newEpisodes) }
    }
    /// Per-series `@Observable` cells so `MobilePosterCard` only redraws the 1–2 shows whose new episode changed
    /// instead of invalidating every TV card mounted on Home.
    @ObservationIgnored let newEpisodeMarks = MobileNewEpisodeMarks()
    /// den-atlas's answers for the followed series as the last pass read them: Home's airing rows.
    private(set) var followedAiring: [TMDBID: SeriesAiring] = [:]
    /// Those series as the library names them, caught-up ones with no title record included: Coming Up's posters.
    private(set) var followedItems: [MediaIdentifier: MediaItem] = [:]
    /// Home's "From Titles You Follow" row (follows-v1), shared with the title page and the player that mark it read.
    @ObservationIgnored let followUpdates = MobileFollowUpdatesModel()
    /// Home, Coming Up and background refresh share one complete pass and one retained monitor per durable viewer.
    @ObservationIgnored private let newEpisodeTriggers = NewEpisodeTriggerCoordinator()
    @ObservationIgnored private let newEpisodeScheduleAuthority = EpisodeAiringCommitAuthority()
    @ObservationIgnored private var newEpisodeMonitors: [String: NewEpisodeMonitor] = [:]
    @ObservationIgnored private var newEpisodeMonitorUsers: [String: Int] = [:]
    @ObservationIgnored private var hydratedNewEpisodeScope: String?
    @ObservationIgnored private var cachedAiringSchedules: [TMDBID: SeriesAiring]?
    /// Moves whenever those answers changed an episode store's Continue Watching schedules, so the row is projected again.
    private(set) var airingRevision = 0
    private var isStarting = false
    private var didAttemptRetiredCacheCleanup = false
    private var retiredDiagnosticsCleanupComplete = false
    private var retiredDiagnosticsCleanupInFlight = false
    private var didReportRetiredDiagnosticsCleanupFailure = false
    private var presentationActive = false
    private let sessionStore: HouseholdSessionStore
#if DEBUG
    /// Deterministic test boundary at the async household constructor; absent from Release builds.
    var testingHouseholdOpenProbe: (@MainActor (HouseholdSession) async throws -> Void)?
#endif
    private let recoveryAdopter: HouseholdRecoveryAdopter
    // The next three move once, when a phone with no server connects to one before joining (`useServer`).
    @ObservationIgnored private var joiner: HouseholdJoiner
    private let http: any HTTPClient
    @ObservationIgnored private var discoveryClients: MobileDiscoveryClients
    @ObservationIgnored private var edgeURL: URL
    /// Whether there is a den-edge to link through: the build's, or one this device connected to.
    private(set) var hasServer: Bool
    @ObservationIgnored private let testStorageRoot: URL?
    @ObservationIgnored private let identityDefaults: UserDefaults
    @ObservationIgnored private let localLibraryDirectory: URL?
    @ObservationIgnored private let pairedLibraryCaches: PairedLibraryCacheStore
    @ObservationIgnored private let retiredDiagnostics: RetiredMobileDiagnosticsStore
    @ObservationIgnored private let playbackSourceOverride: (any MobilePlaybackSourceResolving)?
#if DEBUG
    @ObservationIgnored private var trailerResolutionOverride:
        (@MainActor (MediaIdentifier, String?) async -> ResolvedTrailer)?
#endif
    @ObservationIgnored private let airingOverride: (@Sendable ([AiringRef]) async -> [TMDBID: SeriesAiring])?
    @ObservationIgnored private let newEpisodeSuiteName: String?
    @ObservationIgnored private let newEpisodeDidWrite: @Sendable () -> Void
    @ObservationIgnored private let newEpisodeWillCommitAiring: (@Sendable () async -> Void)?
    @ObservationIgnored private let newEpisodeWillCommitNotification: (@MainActor @Sendable () async -> Void)?
    @ObservationIgnored private let newEpisodeWillPublish: (@Sendable () async -> Void)?
    @ObservationIgnored private let newEpisodeWillReadStanding: (@Sendable () async -> Void)?
#if DEBUG
    var hostedTestStorageRoot: URL? { testStorageRoot }
    var hostedTestUsesInMemorySecureStore: Bool { secureStore is InMemorySecureStore }
    var hostedTestUsesStandardDefaults: Bool { identityDefaults === UserDefaults.standard }
    var testingLocalAddonAvailabilityAuthority: String { availabilityAuthority }
    /// Holds the exact post-Keychain/pre-authority-check boundary in focused transaction tests.
    var testingLocalAddonDidMutate: (@MainActor @Sendable () async -> Void)?
#endif
    @ObservationIgnored private let secureStore: any SecureStore
    @ObservationIgnored private let addonApprovals: PairedAddonApprovalStore
    @ObservationIgnored private let addonBridge: MobileAddonCapabilityBridge
    /// The paired session's active-profile policy, read per request by the paired TMDB client and every Atlas index.
    /// The session sets it in the turn a profile is published (`onDiscoveryPolicyChanged`); local use resets it.
    @ObservationIgnored private let discoveryPolicy: AtlasPolicyScope
    /// The uncached add-on client the source lookups use (`AddonNetwork`); read by tests.
    @ObservationIgnored let addonClient: any HTTPClient
    /// Provider-neutral Hearth read-resources discovery and namespaced `addon-state-v1` store.
    let addonRead = MobileAddonReadBridge()
    /// Durable opt-in addon activity consent cache and offline FIFO uploader (`activity-events-v1`).
    let addonActivity: AddonActivityService
    @ObservationIgnored var lastKnownActivityBaseURL: URL?
    var isActivityNetworkOnline: Bool { connectivity?.isOnline ?? true }
    var addonReadHTTP: any HTTPClient { addonClient }
    func localAddonReadBases() async -> [URL] {
        await localAddonStore.perform { HearthReadClient.readBases($0) } ?? []
    }
    /// Keeps `OriginRoutes` current on network changes and failed routes. Nil in a test run, which must not probe.
    @ObservationIgnored private let routeRefresher: RouteRefresher?
    /// The home check and the memory of a library that refused this build as too old.
    @ObservationIgnored private let routeHomeCheck: RouteHomeCheck
    @ObservationIgnored private let localAddonStore: MobileLocalAddonStore
    /// The App Intent runtime owns the command search flights; session authority changes revoke them synchronously.
    @ObservationIgnored var onCommandSearchAuthorityWillChange: (@MainActor @Sendable () -> Void)?
    /// Spotlight and the paid widget are process-external display copies. This owner outlives shell replacement so
    /// a late OS completion from one profile is serialized ahead of cleanup or the next profile's publication.
    @ObservationIgnored private let externalContentPublication = MobileContentPublicationOwner.production()
    private(set) var externalContentRevision = 0
    /// Scene playback presentation belongs above retained tabs/navigation, not to one Detail view's modal tree.
    /// The coordinator remains observable itself while staying out of the composition root's broad invalidations.
    @ObservationIgnored let nativePlayback = MobileNativePlaybackCoordinator()
    /// Started with the app; hands a reconnection to the source lookup on screen, if any.
    @ObservationIgnored private var connectivity: MobileConnectivityMonitor?
    /// Which series have an episode mark, for every poster's standing badge, observed one series at a time.
    @ObservationIgnored let seriesMarks = MobileSeriesMarks()
    /// The one episode projection every screen of the current viewer reads. Home, the browse tabs and the library
    /// lists each used to keep their own, so the first visit to each recomputed what Home already had.
    @ObservationIgnored private var sharedEpisodeCollections:
        (context: MobileContentContext, model: MobileEpisodeCollectionsModel)?

    /// A change of viewer or library gets a new, empty projection, so no screen can show the previous one's rows.
    /// A screen still holding a library this state no longer publishes gets an empty projection of its own and
    /// leaves the shared one alone.
    func episodeCollections(for library: LibraryModel) -> MobileEpisodeCollectionsModel {
        let context = MobileContentContext(state: self, library: library)
        if let shared = sharedEpisodeCollections, shared.context == context { return shared.model }
        let model = MobileEpisodeCollectionsModel()
        if self.library === library { sharedEpisodeCollections = (context, model) }
        return model
    }
    /// Detail already owns the appended `/videos` result, but Home's lightweight billboard items do not, so the
    /// cache looks the TMDB floor key up itself when it is given none.
    @ObservationIgnored private lazy var trailerCache = TrailerCache(
        lookup: { [weak self] id, key in
            await self?.lookupTrailer(id, tmdbKey: key) ?? TrailerAnswer(.unreachable)
        },
        floorKey: { [weak self] id in try await self?.discoveryClient.trailerKey(id) }
    )
    /// `availability` and the add-on set its verdicts were given for.
    @ObservationIgnored private var availabilityVerdicts: TitleAvailability?
    @ObservationIgnored private var availabilityScope = ""
    @ObservationIgnored private var availabilityAuthorityCache: (token: String, digest: String)?
    @ObservationIgnored private var availabilityAddonConfiguration: AvailabilityAddonConfiguration?
    /// Moves on each local add-on install or removal, which makes every local verdict stale.
    @ObservationIgnored private var localAddonRevision = 0 {
        willSet {
            if localAddonRevision != newValue { newEpisodeScheduleAuthority.invalidate() }
        }
    }
    @ObservationIgnored private var householdKeyRotationTask:
        Task<PairedLibrarySession.LibraryKeyRotationResult, Never>?

    var householdKeyRotationBlocksForgetting: Bool {
        if householdKeyRotationInFlight { return true }
        if let recovery = pairedLibrarySession?.libraryKeyRotationRecovery, recovery != .none { return true }
        let householdID = householdSession.map(PairedLibrarySession.namespaceID(for:))
        return Self.hasProtectedRotationState(in: secureStore, householdID: householdID)
    }

    func setInterfaceLanguage(_ language: InterfaceLanguage) {
        onCommandSearchAuthorityWillChange?()
        discoveryClients.setInterfaceLanguage(language)
    }

    var discoveryInterfaceLanguage: InterfaceLanguage { discoveryClients.interfaceLanguage }

    /// The region TMDB answers for: release dates, certifications and the service filter on discover.
    func setWatchRegion(_ region: String?) {
        discoveryClients.setWatchRegion(region)
    }

    func publishExternalContent(library: LibraryModel, language: InterfaceLanguage) async {
        guard let authority = externalContentAuthority(for: library) else {
            externalContentPublication.retire()
            return
        }
        await externalContentPublication.publish(
            records: library.continueWatching + library.watchlist,
            language: language,
            authority: authority
        )
    }

    /// Foreground is a retry boundary even while Pairing or profile selection has no `MobileShell` to publish.
    /// An authorized shell performs its own publication task and must not be retired just to probe cleanup.
    func retryExternalContentRetirementIfNeeded() {
        if let library {
            if isContinuingLocally, library === localLibrary { return }
            if sessionState == .available, let session = pairedLibrarySession, session.status == .ready,
               session.library === library, externalContentAuthority(for: library) != nil { return }
        }
        externalContentPublication.retire()
    }

    private func externalContentAuthority(for library: LibraryModel) -> String? {
        if let session = pairedLibrarySession, session.status == .ready, session.library === library {
            if let profile = session.activeProfile {
                guard profile.role != .visitor else { return nil }
                return "household:\(session.namespaceID):profile:\(profile.id.rawValue):\(profile.role.rawValue)"
            }
            guard session.profileChoices.isEmpty else { return nil }
            return "household:\(session.namespaceID):legacy"
        }
        guard library === localLibrary, pairedLibrarySession == nil || isContinuingLocally else { return nil }
        return "local"
    }

    private func retireExternalContent() {
        externalContentRevision &+= 1
        externalContentPublication.retire()
    }

    var playbackSources: any MobilePlaybackSourceResolving {
        if let playbackSourceOverride { return playbackSourceOverride }
        // Current state, never a request, is the sole authority that may rotate the warm owner. A stale request
        // can therefore be rejected but can never restore its retired scope.
        addonBridge.activateCacheWarmScope(playbackSourceAuthority)
        if let session = pairedLibrarySession, session.status == .ready,
           let library = session.library {
            return ProductionMobilePlaybackSourceResolver(
                session: session, library: library, bridge: addonBridge, idSource: discoveryClient,
                currentAuthority: { [weak self] in self?.playbackSourceAuthority ?? .unavailable }
            )
        }
        guard localLibrary != nil, sessionState != .available || isContinuingLocally else {
            return UnavailableMobilePlaybackSourceResolver()
        }
        return LocalMobilePlaybackSourceResolver(
            store: localAddonStore, bridge: addonBridge, idSource: discoveryClient,
            currentAuthority: { [weak self] in self?.playbackSourceAuthority ?? .unavailable }
        )
    }

    /// The shared DenKit trailer resolver (`TrailerCache`), asked through the approved add-ons. Install URLs stay
    /// inside the same short-lived capability closures used by playback sources.
    func trailer(for id: MediaIdentifier, tmdbKey: String?) async -> ResolvedTrailer {
        await trailerAnswer(for: id, tmdbKey: tmdbKey).trailer
    }

    func trailerAnswer(for id: MediaIdentifier, tmdbKey: String?) async -> TrailerAnswer {
#if DEBUG
        if let trailerResolutionOverride { return TrailerAnswer(await trailerResolutionOverride(id, tmdbKey)) }
#endif
        return await trailerCache.answer(id, tmdbKey: tmdbKey)
    }

    /// Forget the remembered trailer answer for a title, so a Retry re-resolves it instead of replaying a
    /// capability that may have expired.
    func forgetTrailer(for id: MediaIdentifier) async {
        await trailerCache.forget(id)
    }

    /// The add-on half of trailer resolution. No approval snapshot (nil) means the add-ons could not be asked,
    /// which is an unfinished discovery, not "no trailer".
    private func lookupTrailer(_ id: MediaIdentifier, tmdbKey: String?) async -> TrailerAnswer {
        let answer: TrailerAnswer?
        if pairedLibrarySession != nil, !isContinuingLocally {
            answer = await addonBridge.trailer(id, tmdbKey: tmdbKey, idSource: discoveryClient)
        } else {
            answer = await localAddonStore.perform { [addonBridge, discoveryClient] manifests in
                await addonBridge.trailer(
                    id, tmdbKey: tmdbKey, idSource: discoveryClient, authorizedManifests: manifests
                )
            }
        }
        return answer ?? TrailerAnswer(.unreachable)
    }

    /// Detail enrichment shared with the authenticated household edge. Paired membership never leaves the
    /// session; local-only mode can still read already-cached public answers without claiming membership.
    func detailEnrichment(for imdb: IMDbID, library: LibraryModel) async
        -> (ratings: Ratings?, warnings: ContentWarnings?) {
        if let session = pairedLibrarySession, session.library === library {
            return await session.detailEnrichment(for: imdb, from: library)
        }
        let ratings = RatingsClient(httpClient: http, baseURL: edgeURL)
        let warnings = DoesTheDogDieClient(httpClient: http, baseURL: edgeURL)
        async let ratingAnswer = try? ratings.ratings(for: imdb)
        async let warningAnswer = try? warnings.warnings(imdb: imdb)
        return await (ratingAnswer, warningAnswer)
    }

    func detailMaturity(for id: MediaIdentifier) async -> MobileAddonCapabilityBridge.MaturityPresentationLookup {
        let profile = pairedLibrarySession?.activeProfile?.policy
        let policy = PairedTitleMetadataResolver.Policy(
            maximumAge: profile?.maximumAge,
            unknownRatings: profile?.unknownRatings ?? .allow
        )
        return await addonBridge.maturityPresentation(id, policy: policy)
    }

    /// Re-authorize one retained Detail route without replacing the navigation stack. Paired profiles use the
    /// session's fresh maturity + display lookup; local-only mode has no ambient profile policy and can keep the
    /// already captured item as long as the same library/context still owns it.
    func resolveRetainedPresentation(
        _ item: MediaItem, library: LibraryModel, context: MobileContentContext
    ) async -> PairedLibrarySession.PresentationResolution {
        guard context.isCurrent(in: self, library: library) else { return .retryable }
        if isContinuingLocally {
            return library.permitsPresentation(item.identifier) ? .authorized(item) : .denied
        }
        guard let session = pairedLibrarySession, session.library === library else { return .retryable }
        // An authenticated exact approval may have been restored while this route remained mounted. The route item
        // already belongs to this profile/context, and the library has just minted a fresh exact-title lease, so it
        // can recover offline without repeating display or maturity I/O.
        if library.presentationLease(for: item.identifier) != nil { return .authorized(item) }
        let resolved = await session.resolvePresentationItem(item.identifier, from: library)
        guard context.isCurrent(in: self, library: library) else { return .retryable }
        return resolved
    }

    /// nil means the paired/local capability snapshot is not fresh yet; an empty value is a fresh Atlas answer
    /// with no rows. Keeping those distinct lets a control sync avoid erasing rows and then never retrying them.
    func atlasHome(_ request: MobileAtlasHomeRequest) async -> MobileAtlasContent? {
        let result: MobileAtlasContent?
        if pairedLibrarySession != nil, !isContinuingLocally {
            result = await addonBridge.atlasHome(request, client: discoveryClient)
        } else {
            result = await localAddonStore.perform { [addonBridge, discoveryClient] manifests in
                await addonBridge.atlasHome(request, client: discoveryClient, authorizedManifests: manifests)
            }
        }
        return result
    }

    /// den-atlas's episode release dates for followed series, through the approved dataset add-on. Empty when no
    /// add-on answers, so every caller keeps TMDB's dates.
    func airing(for refs: [AiringRef]) async -> [TMDBID: SeriesAiring] {
        guard !refs.isEmpty else { return [:] }
        if let airingOverride { return await airingOverride(refs) }
        if pairedLibrarySession != nil, !isContinuingLocally {
            return await addonBridge.airing(refs) ?? [:]
        }
        return await localAddonStore.perform { [addonBridge] manifests in
            await addonBridge.airing(refs, authorizedManifests: manifests)
        } ?? [:]
    }

    /// A season's episodes dated by den-atlas where it knows them (`SeriesAiring.applied`): the one date the episode
    /// list, its air window and its source search read.
    func applyingAiring(to episodes: [Episode], series: TMDBID) async -> [Episode] {
        guard let airing = await airing(for: [AiringRef(tmdb: series)])[series] else { return episodes }
        return airing.applied(to: episodes)
    }

    /// den-atlas's dates for one series, committed to `projection` (`EpisodeLibraryModel.noteAiring(_:for:)`): an
    /// episode its service has released counts as aired on the title page and on Continue Watching though TMDB's
    /// last aired episode lags it. A changed schedule moves `airingRevision`, so Home's row is projected again.
    func noteAiring(for series: TMDBID, in projection: EpisodeLibraryModel) async {
        let authority = newEpisodeScheduleAuthority.capture()
        guard let airing = await airing(for: [AiringRef(tmdb: series)])[series], !Task.isCancelled else { return }
        if await projection.noteAiring(airing, for: series, now: Date(), authority: authority) {
            airingRevision &+= 1
        }
    }

    private var persistsAiringScheduleCache: Bool {
        testStorageRoot == nil && newEpisodeSuiteName == nil
            && !TestRunEdgeGuard.isTestRun(arguments: ProcessInfo.processInfo.arguments,
                                           environment: ProcessInfo.processInfo.environment)
    }

    /// Synchronously restores previously confirmed new episodes for the current scope so Continue Watching paints
    /// the same "New" order on frame 0 before `checkNewEpisodes` finishes its network pass.
    func hydrateCachedNewEpisodes(library: LibraryModel, context: MobileContentContext) {
        guard persistsAiringScheduleCache, context.isCurrent(in: self, library: library) else { return }
        let sourceAuthority = playbackSourceAuthority(for: context)
        let authority = newEpisodeMonitorAuthority(context: context, sourceAuthority: sourceAuthority)
        guard hydratedNewEpisodeScope != authority else { return }
        let previousScope = hydratedNewEpisodeScope
        hydratedNewEpisodeScope = authority
        let cached = NewEpisodeMonitor.cachedCurrent(suiteName: newEpisodeSuiteName, scope: authority)
            .filter { library.permitsPresentation($0.identifier) }
        if previousScope != nil {
            if newEpisodes != cached { newEpisodes = cached }
        } else if newEpisodes.isEmpty, !cached.isEmpty {
            newEpisodes = cached
        }
    }

    /// Seeds the active episode store with cached release schedules from disk when empty, so the first live
    /// Continue Watching projection keeps caught-up weekly series instead of dropping them until Atlas answers.
    func hydrateCachedAiringIfNeeded(library: LibraryModel, context: MobileContentContext) async {
        hydrateCachedNewEpisodes(library: library, context: context)
        guard persistsAiringScheduleCache,
              let projection = episodeProjection(for: library),
              context.isCurrent(in: self, library: library) else { return }
        let schedules = cachedAiringSchedules ?? AiringScheduleCache.load()
        cachedAiringSchedules = schedules
        guard !schedules.isEmpty else { return }
        await projection.noteAiringIfEmpty(schedules, now: Date())
    }

    /// One new-episode pass (DenKit `NewEpisodePass`) over the series this library follows (`followCandidates`,
    /// `NewEpisodePolicy.decide`), with this device's own source list search — never a play link — and episode
    /// progress. Publishes `newEpisodes` and `followedAiring`, and returns what this pass found new, for a
    /// notification. Does nothing while the episode store is not running.
    @discardableResult
    func checkNewEpisodes(library: LibraryModel, context: MobileContentContext,
                          claimNotifications: Bool = false,
                          expectedSourceAuthority: MobilePlaybackSourceAuthority? = nil) async -> [NewEpisode] {
        await newEpisodeTriggerAnswer(
            library: library, context: context, claimNotifications: claimNotifications,
            expectedSourceAuthority: expectedSourceAuthority
        ).episodes
    }

    struct NewEpisodeNotificationClaim: Sendable {
        let episode: NewEpisode
        let presentationLease: LibraryModel.PresentationLease
    }

    private struct NewEpisodeTriggerAnswer {
        let episodes: [NewEpisode]
        let notificationClaims: [NewEpisodeNotificationClaim]

        static let empty = Self(episodes: [], notificationClaims: [])
    }

    func claimNewEpisodeNotifications(library: LibraryModel, context: MobileContentContext,
                                      expectedSourceAuthority: MobilePlaybackSourceAuthority)
        async -> [NewEpisodeNotificationClaim] {
        await newEpisodeTriggerAnswer(
            library: library, context: context, claimNotifications: true,
            expectedSourceAuthority: expectedSourceAuthority
        ).notificationClaims
    }

    private func newEpisodeTriggerAnswer(
        library: LibraryModel, context: MobileContentContext, claimNotifications: Bool,
        expectedSourceAuthority: MobilePlaybackSourceAuthority?
    ) async -> NewEpisodeTriggerAnswer {
        guard !Task.isCancelled, let projection = episodeProjection(for: library),
              context.isCurrent(in: self, library: library) else {
            return .empty
        }
        // Seed cached schedules before `followCandidates` captures `collectionRevisions`, so a concurrent
        // `refreshContinueWatching` hydration cannot bump revisions mid-flight and abort this pass.
        await hydrateCachedAiringIfNeeded(library: library, context: context)
        guard !Task.isCancelled, episodeProjection(for: library) === projection,
              context.isCurrent(in: self, library: library) else {
            return .empty
        }
        let libraryRevision = library.contentRevision
        guard let input = await followCandidates(library: library, projection: projection),
              library.contentRevision == libraryRevision,
              context.isCurrent(in: self, library: library), !Task.isCancelled else { return .empty }
        let candidates = input.candidates
        let sourceAuthority = expectedSourceAuthority ?? playbackSourceAuthority(for: context)
        guard playbackSourceAuthority(for: context) == sourceAuthority else { return .empty }
        let scheduleAuthority = newEpisodeScheduleAuthority.capture()
        let monitorAuthority = newEpisodeMonitorAuthority(context: context, sourceAuthority: sourceAuthority)
        let monitor = retainNewEpisodeMonitor(authority: monitorAuthority)
        let trigger = FollowedSeries.triggerIdentity(candidates)
        let passAuthority = "\(monitorAuthority):library:\(context.library):titles:\(libraryRevision)"
            + ":\(trigger):standing:\(input.standingAuthority)"
        let pass = NewEpisodePass(
            context: context, projection: projection, candidates: candidates, initialInput: input,
            monitor: monitor, sourceAuthority: sourceAuthority, scheduleAuthority: scheduleAuthority,
            libraryRevision: libraryRevision
        )
        let fresh = await newEpisodeTriggers.run(authority: passAuthority) { @MainActor [weak self, library] in
            guard let self,
                  await self.newEpisodePassIsCurrent(pass, input: input, library: library) else { return [] }
            return await self.performNewEpisodeCheck(library: library, pass: pass)
        }
        let currentFresh = fresh.filter { episode in
            guard let lease = input.presentationLeases[episode.identifier] else { return false }
            return library.permitsPresentation(lease, for: episode.identifier)
        }
        let permitsSystemNotification = pairedLibrarySession?.activeProfile?.role != .visitor
        let answer = newEpisodePassAuthorityIsCurrent(pass, library: library)
            ? await newEpisodeAnswer(
                currentFresh, claimNotifications: claimNotifications && permitsSystemNotification,
                monitor: monitor, library: library,
                expectedLeases: input.presentationLeases
            ) : .empty
        releaseNewEpisodeMonitor(authority: monitorAuthority)
        await retireIdleNewEpisodeMonitors(context: context, library: library)
        return answer
    }

    @discardableResult
    func completeNewEpisodeNotification(_ episode: NewEpisode, delivered: Bool,
                                        context: MobileContentContext,
                                        sourceAuthority: MobilePlaybackSourceAuthority) async
        -> NewEpisodeMonitor.NotificationCommitReceipt? {
        let authority = newEpisodeMonitorAuthority(context: context, sourceAuthority: sourceAuthority)
        let monitor = retainNewEpisodeMonitor(authority: authority)
        let receipt: NewEpisodeMonitor.NotificationCommitReceipt?
        if delivered {
            if let newEpisodeWillCommitNotification { await newEpisodeWillCommitNotification() }
            receipt = await monitor.commitNotification(episode)
        } else {
            await monitor.releaseNotification(episode)
            receipt = nil
        }
        releaseNewEpisodeMonitor(authority: authority)
        let currentAuthority = newEpisodeMonitorAuthority(
            context: context, sourceAuthority: playbackSourceAuthority(for: context)
        )
        await retireIdleNewEpisodeMonitors(keeping: currentAuthority)
        return receipt
    }

    func retractNewEpisodeNotification(_ receipt: NewEpisodeMonitor.NotificationCommitReceipt,
                                       context: MobileContentContext,
                                       sourceAuthority: MobilePlaybackSourceAuthority) async {
        let authority = newEpisodeMonitorAuthority(context: context, sourceAuthority: sourceAuthority)
        let monitor = retainNewEpisodeMonitor(authority: authority)
        await monitor.retractNotification(receipt)
        releaseNewEpisodeMonitor(authority: authority)
        let currentAuthority = newEpisodeMonitorAuthority(
            context: context, sourceAuthority: playbackSourceAuthority(for: context)
        )
        await retireIdleNewEpisodeMonitors(keeping: currentAuthority)
    }

    private func newEpisodeMonitorAuthority(context: MobileContentContext,
                                            sourceAuthority: MobilePlaybackSourceAuthority) -> String {
        "\(context.authority):playback-sources:\(sourceAuthority.rawValue)"
    }

    private func retainNewEpisodeMonitor(authority: String) -> NewEpisodeMonitor {
        let monitor: NewEpisodeMonitor
        if let retained = newEpisodeMonitors[authority] {
            monitor = retained
        } else {
            monitor = NewEpisodeMonitor(
                suiteName: newEpisodeSuiteName, scope: authority, didWrite: newEpisodeDidWrite
            )
            newEpisodeMonitors[authority] = monitor
        }
        newEpisodeMonitorUsers[authority, default: 0] += 1
        return monitor
    }

    private func releaseNewEpisodeMonitor(authority: String) {
        guard let users = newEpisodeMonitorUsers[authority] else { return }
        if users > 1 {
            newEpisodeMonitorUsers[authority] = users - 1
        } else {
            newEpisodeMonitorUsers.removeValue(forKey: authority)
        }
    }

    private func retireIdleNewEpisodeMonitors(context: MobileContentContext, library: LibraryModel) async {
        let keeping = context.isCurrent(in: self, library: library)
            ? newEpisodeMonitorAuthority(context: context, sourceAuthority: playbackSourceAuthority(for: context))
            : nil
        await retireIdleNewEpisodeMonitors(keeping: keeping)
    }

    private func retireIdleNewEpisodeMonitors(keeping: String?) async {
        let candidates = newEpisodeMonitors.filter {
            $0.key != keeping && newEpisodeMonitorUsers[$0.key] == nil
        }
        for (authority, monitor) in candidates {
            guard await monitor.isIdleForRetirement(), authority != keeping,
                  newEpisodeMonitorUsers[authority] == nil,
                  newEpisodeMonitors[authority] === monitor else { continue }
            newEpisodeMonitors.removeValue(forKey: authority)
        }
    }

#if DEBUG
    var retainedNewEpisodeMonitorCount: Int { newEpisodeMonitors.count }
#endif

    private struct NewEpisodePass {
        let context: MobileContentContext
        let projection: EpisodeLibraryModel
        let candidates: [FollowedSeries]
        let initialInput: NewEpisodeInput
        let monitor: NewEpisodeMonitor
        let sourceAuthority: MobilePlaybackSourceAuthority
        let scheduleAuthority: EpisodeAiringCommitAuthority.Token
        let libraryRevision: Int
    }

    private struct NewEpisodeInput: Sendable {
        let candidates: [FollowedSeries]
        let entries: [TMDBID: EpisodeCoord]
        let standingAuthority: String
        let collectionRevisions: [MediaIdentifier: Int]
        let presentationLeases: [MediaIdentifier: LibraryModel.PresentationLease]
        let presentationAuthorities: [MediaIdentifier: String]
        let items: [MediaIdentifier: MediaItem]

        func restricted(to identifiers: Set<MediaIdentifier>) -> Self {
            let tmdb = Set(identifiers.map(\.id))
            let collections = collectionRevisions.filter { identifiers.contains($0.key) }
            let presentations = presentationAuthorities.filter { identifiers.contains($0.key) }
            return Self(
                candidates: candidates.filter { tmdb.contains($0.id) },
                entries: entries.filter { tmdb.contains($0.key) },
                standingAuthority: Self.authorityIdentity(
                    collections: collections, presentations: presentations
                ),
                collectionRevisions: collections,
                presentationLeases: presentationLeases.filter { identifiers.contains($0.key) },
                presentationAuthorities: presentations,
                items: items.filter { identifiers.contains($0.key) }
            )
        }

        static func authorityIdentity(
            collections: [MediaIdentifier: Int], presentations: [MediaIdentifier: String]
        ) -> String {
            Set(collections.keys).union(presentations.keys).sorted { lhs, rhs in
                lhs.mediaType.rawValue != rhs.mediaType.rawValue
                    ? lhs.mediaType.rawValue < rhs.mediaType.rawValue : lhs.id.rawValue < rhs.id.rawValue
            }.map { id in
                "\(id.mediaType.rawValue):\(id.id.rawValue):episodes=\(collections[id, default: 0]):"
                    + "presentation=\(presentations[id] ?? "missing")"
            }.joined(separator: ",")
        }
    }

    private struct NewEpisodeSourceLookup: Sendable {
        let resolver: any MobilePlaybackSourceResolving
        let items: [MediaIdentifier: MediaItem]
        let projection: EpisodeLibraryModel
        let collectionRevisions: [MediaIdentifier: Int]
        let context: MobileContentContext
        let authority: MobilePlaybackSourceAuthority
        let library: LibraryModel
        let presentationLeases: [MediaIdentifier: LibraryModel.PresentationLease]
    }

    private func performNewEpisodeCheck(library: LibraryModel, pass: NewEpisodePass) async -> [NewEpisode] {
        guard await newEpisodePassIsCurrent(pass, input: pass.initialInput, library: library) else { return [] }
        let initial = currentNewEpisodeInput(pass.initialInput, library: library)
        guard !initial.candidates.isEmpty else {
            return await retireNewEpisodePass(library: library, pass: pass)
        }
        let verdicts = availability
        let verdictAuthority = verdicts.captureAuthority()
        let shared = SharedNewEpisodePass<NewEpisodeInput>(airing: { @MainActor [weak self] refs in
            await self?.newEpisodeAiring(refs, library: library, pass: pass)
        }, dated: { @MainActor [weak self] _ in
            await self?.datedNewEpisodeInput(library: library, pass: pass)
        }, progress: { [projection = pass.projection] series, coord in
            let selections = await projection.selections(for: MediaIdentifier(series.rawValue, .tv))
            let selection = selections.first { $0.coord == coord }
            return NewEpisodePolicy.Progress(fraction: selection?.progress ?? 0, watched: selection?.isWatched ?? false)
        }, authoritySeries: pass.initialInput.candidates.map(\.id))
        guard let outcome = await shared.run(initial.candidates, monitor: pass.monitor) else { return [] }
        let dated = outcome.input
        if let newEpisodeWillPublish { await newEpisodeWillPublish() }
        guard await newEpisodePassIsCurrent(pass, input: dated, library: library) else { return [] }
        let publishable = currentNewEpisodeInput(
            dated, requiring: pass.initialInput, library: library
        )
        let publishableIDs = Set(publishable.presentationLeases.keys)
        publishNewEpisodeResult(
            outcome.current.filter { publishableIDs.contains($0.identifier) },
            following: NewEpisodeFollowing(followed: outcome.followed, answers: outcome.airing,
                                           items: publishable.items)
                .restricted(to: publishableIDs),
            verdicts: verdicts, verdictAuthority: verdictAuthority
        )
        return outcome.fresh.filter { publishableIDs.contains($0.identifier) }
    }

    /// den-atlas's dates for the pass's candidates that this library may still present, given to the row: Continue
    /// Watching keeps a caught-up series whose next episode these dates put within its window, and the row so dated
    /// is what says whether each series is caught up to its new episode. nil once the pass is no longer current.
    private func newEpisodeAiring(_ refs: [AiringRef], library: LibraryModel,
                                  pass: NewEpisodePass) async -> [TMDBID: SeriesAiring]? {
        let rawAnswers = await airing(for: refs)
        guard await newEpisodePassIsCurrent(pass, input: pass.initialInput, library: library) else { return nil }
        let currentInitial = currentNewEpisodeInput(pass.initialInput, library: library)
        let currentIDs = Set(currentInitial.candidates.map { MediaIdentifier($0.id.rawValue, .tv) })
        let answers = rawAnswers.filter { currentIDs.contains(MediaIdentifier($0.key.rawValue, .tv)) }
        let scheduleChanged = await commitNewEpisodeAiring(answers, pass: pass, library: library)
        // The owned schedule commit advances its candidates' collection revisions. Fence only the external
        // title/viewer/source authorities here, then capture the new collection revisions with the dated read.
        guard newEpisodePassAuthorityIsCurrent(pass, library: library) else { return nil }
        if persistsAiringScheduleCache, !answers.isEmpty {
            cachedAiringSchedules = AiringScheduleCache.save(answers)
        }
        if scheduleChanged {
            airingRevision &+= 1
        }
        return answers
    }

    /// The row read again once it holds the dates — a series they put back on it is caught up now — with the
    /// source search and fences a pass over it keeps. nil once the pass is no longer current.
    private func datedNewEpisodeInput(library: LibraryModel, pass: NewEpisodePass)
        async -> SharedNewEpisodePass<NewEpisodeInput>.Dated? {
        guard let unfilteredDated = await followCandidates(library: library, projection: pass.projection),
              library.contentRevision == pass.libraryRevision,
              pass.context.isCurrent(in: self, library: library), !Task.isCancelled else { return nil }
        let dated = currentNewEpisodeInput(
            unfilteredDated, requiring: pass.initialInput, library: library
        )
        guard playbackSourceAuthority(for: pass.context) == pass.sourceAuthority else { return nil }
        let lookup = newEpisodeSourceLookup(
            resolver: playbackSources, items: dated.items, pass: pass, input: dated, library: library
        )
        return .init(candidates: dated.candidates, entries: dated.entries, input: dated,
                     inputAuthority: dated.standingAuthority, search: { [weak self] series, coord in
            await self?.resolveNewEpisodeSource(series: series, coord: coord, lookup: lookup) ?? .retry
        }, commitAuthority: { @MainActor [weak self] series in
            self?.newEpisodeCommitAuthority(series, input: dated, pass: pass, library: library)
        }, isCurrent: { @MainActor [weak self] in
            await self?.newEpisodePassIsCurrent(pass, input: dated, library: library) ?? false
        })
    }

    private func retireNewEpisodePass(library: LibraryModel, pass: NewEpisodePass) async -> [NewEpisode] {
        let empty = pass.initialInput.restricted(to: [])
        _ = await pass.monitor.check(
            [], search: { _, _ in .retry },
            inputAuthority: "retired:\(pass.initialInput.standingAuthority)",
            authoritySeries: pass.initialInput.candidates.map(\.id),
            commitAuthority: { @MainActor [weak self] series in
                self?.newEpisodeCommitAuthority(series, input: empty, pass: pass, library: library)
            },
            isCurrent: { @MainActor [weak self] in
                self?.newEpisodePassAuthorityIsCurrent(pass, library: library) ?? false
            }
        )
        if let newEpisodeWillPublish { await newEpisodeWillPublish() }
        guard newEpisodePassAuthorityIsCurrent(pass, library: library) else { return [] }
        let verdicts = availability
        publishNewEpisodeResult(
            [], following: NewEpisodeFollowing(), verdicts: verdicts,
            verdictAuthority: verdicts.captureAuthority()
        )
        return []
    }

    private func newEpisodeCommitAuthority(
        _ series: [TMDBID], input: NewEpisodeInput, pass: NewEpisodePass, library: LibraryModel
    ) -> Set<TMDBID>? {
        guard newEpisodePassAuthorityIsCurrent(pass, library: library) else { return nil }
        return Set(series.filter { series in
            let id = MediaIdentifier(series.rawValue, .tv)
            guard let current = input.presentationLeases[id],
                  let initial = pass.initialInput.presentationLeases[id] else { return false }
            return library.permitsPresentation(current, for: id)
                && library.permitsPresentation(initial, for: id)
        })
    }

    /// What a pass found about the followed series: who they are, den-atlas's dates for them, and how the library
    /// names them (caught-up ones with no title record included).
    private struct NewEpisodeFollowing {
        var followed: [FollowedSeries] = []
        var answers: [TMDBID: SeriesAiring] = [:]
        var items: [MediaIdentifier: MediaItem] = [:]

        /// Only the series in `identifiers`.
        func restricted(to identifiers: Set<MediaIdentifier>) -> Self {
            Self(followed: followed.filter { identifiers.contains(MediaIdentifier($0.id.rawValue, .tv)) },
                 answers: answers.filter { identifiers.contains(MediaIdentifier($0.key.rawValue, .tv)) },
                 items: items.filter { identifiers.contains($0.key) })
        }
    }

    private func publishNewEpisodeResult(_ current: [NewEpisode], following: NewEpisodeFollowing,
                                         verdicts: TitleAvailability,
                                         verdictAuthority: TitleAvailability.AuthorityToken) {
        // Each was found with sources, which is the verdict its series' poster asks about (`availabilityAsk`).
        for new in current {
            verdicts.confirm(new.identifier, episode: new.coord, available: true, authority: verdictAuthority)
        }
        if current != newEpisodes { newEpisodes = current }
        let followedIDs = Set(following.followed.map(\.id))
        let shown = following.answers.filter { followedIDs.contains($0.key) }
        if shown != followedAiring { followedAiring = shown }
        let named = following.items.filter { followedIDs.contains($0.key.id) }
        if named != followedItems { followedItems = named }
    }

    private func commitNewEpisodeAiring(_ answers: [TMDBID: SeriesAiring], pass: NewEpisodePass,
                                        library: LibraryModel) async -> Bool {
        if let newEpisodeWillCommitAiring { await newEpisodeWillCommitAiring() }
        guard await newEpisodePassIsCurrent(pass, input: pass.initialInput, library: library) else { return false }
        let permitted = currentNewEpisodeInput(pass.initialInput, library: library)
        let identifiers = Set(permitted.candidates.map(\.id))
        return await pass.projection.noteAiring(
            answers.filter { identifiers.contains($0.key) }, now: Date(), authority: pass.scheduleAuthority
        )
    }

    private func resolveNewEpisodeSource(series: TMDBID, coord: EpisodeCoord,
                                         lookup: NewEpisodeSourceLookup) async -> NewEpisodeSearchResult {
        let id = MediaIdentifier(series.rawValue, .tv)
        guard !Task.isCancelled, let expectedCollection = lookup.collectionRevisions[id],
              await lookup.projection.collectionRevision(for: id) == expectedCollection,
              playbackSourceAuthority(for: lookup.context) == lookup.authority,
              let presentation = lookup.presentationLeases[id],
              lookup.library.permitsPresentation(presentation, for: id) else { return .retry }
        let item = lookup.items[id] ?? MediaItem(
            identifier: id, title: "", overview: "", posterPath: nil,
            backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let request = MobilePlaybackSourceRequest(
            item: item, episode: coord, fresh: true, authority: lookup.authority
        )
        let result = await lookup.resolver.resolve(request)
        guard !Task.isCancelled,
              await lookup.projection.collectionRevision(for: id) == expectedCollection else { return .retry }
        guard playbackSourceAuthority(for: lookup.context) == lookup.authority,
              lookup.library.permitsPresentation(presentation, for: id) else { return .retry }
        switch result {
        case .sources(let list, _): return list.isEmpty ? .notFound : .found
        case .onlyCinemaRecordings: return .notFound
        case .unknown, .unsupported, .limited, .unavailable, .failed: return .retry
        }
    }

    private func currentNewEpisodeInput(
        _ input: NewEpisodeInput, requiring initial: NewEpisodeInput? = nil,
        library: LibraryModel
    ) -> NewEpisodeInput {
        let identifiers = Set(input.presentationLeases.compactMap { entry -> MediaIdentifier? in
            let (id, lease) = entry
            guard library.permitsPresentation(lease, for: id) else { return nil }
            if let initial {
                guard let first = initial.presentationLeases[id],
                      library.permitsPresentation(first, for: id) else { return nil }
            }
            return id
        })
        return input.restricted(to: identifiers)
    }

    private func newEpisodeAnswer(
        _ fresh: [NewEpisode], claimNotifications: Bool,
        monitor: NewEpisodeMonitor, library: LibraryModel,
        expectedLeases: [MediaIdentifier: LibraryModel.PresentationLease]
    ) async -> NewEpisodeTriggerAnswer {
        guard claimNotifications else {
            return NewEpisodeTriggerAnswer(episodes: fresh, notificationClaims: [])
        }
        let claimed = await monitor.claimNotifications(fresh)
        var current: [NewEpisode] = []
        var receipts: [NewEpisodeNotificationClaim] = []
        for episode in claimed {
            if let lease = expectedLeases[episode.identifier],
               library.permitsPresentation(lease, for: episode.identifier) {
                current.append(episode)
                receipts.append(NewEpisodeNotificationClaim(episode: episode, presentationLease: lease))
            } else {
                await monitor.releaseNotification(episode)
            }
        }
        return NewEpisodeTriggerAnswer(episodes: current, notificationClaims: receipts)
    }

    private func newEpisodePassIsCurrent(_ pass: NewEpisodePass, input: NewEpisodeInput,
                                         library: LibraryModel) async -> Bool {
        guard newEpisodePassAuthorityIsCurrent(pass, library: library) else { return false }
        return await pass.projection.collectionRevisionsAreCurrent(input.collectionRevisions)
    }

    private func newEpisodePassAuthorityIsCurrent(_ pass: NewEpisodePass, library: LibraryModel) -> Bool {
        pass.context.isCurrent(in: self, library: library)
            && playbackSourceAuthority(for: pass.context) == pass.sourceAuthority
            && library.contentRevision == pass.libraryRevision
            && !Task.isCancelled
    }

    private func newEpisodeSourceLookup(resolver: any MobilePlaybackSourceResolving,
                                        items: [MediaIdentifier: MediaItem], pass: NewEpisodePass,
                                        input: NewEpisodeInput, library: LibraryModel)
        -> NewEpisodeSourceLookup {
        NewEpisodeSourceLookup(
            resolver: resolver, items: items, projection: pass.projection,
            collectionRevisions: input.collectionRevisions,
            context: pass.context, authority: pass.sourceAuthority,
            library: library,
            presentationLeases: input.presentationLeases
        )
    }

    /// Every series this library might follow (`FollowedSeries.from`): on the Watchlist, on Continue Watching,
    /// watched up to its newest episode, or marked Seen as a whole, less any taken off the row since last watched;
    /// and each series' episode on
    /// the row (`NewEpisodePass.Dated.entries`). nil while the episode store is not running, when its empty
    /// row says nothing about anyone.
    private func followCandidates(library: LibraryModel, projection: EpisodeLibraryModel)
        async -> NewEpisodeInput? {
        var records: [MediaIdentifier: LibraryRecord] = [:]
        for record in library.watchlist + library.continueWatching + library.watched { records[record.id] = record }
        if let newEpisodeWillReadStanding { await newEpisodeWillReadStanding() }
        guard let standing = await projection.followStanding(library: Array(records.values)) else { return nil }
        let rawCandidates = FollowedSeries.from(
            watchlist: library.watchlist.map(\.displayItem),
            continuing: standing.continuing.filter { library.permitsPresentation($0.id) }.map {
                .init(item: $0.series, episode: $0.target.episode, upcoming: $0.upcoming != nil)
            },
            caughtUp: standing.caughtUpItems.filter { library.permitsPresentation($0.identifier) },
            seen: library.watched.map(\.displayItem),
            dismissed: standing.dismissed)
        let availableItems = Dictionary(
            library.watchlist.map { ($0.id, $0.displayItem) }
                + standing.continuing.map { ($0.id, $0.series) }
                + standing.caughtUpItems.map { ($0.identifier, $0) }
                + library.watched.map { ($0.id, $0.displayItem) },
            uniquingKeysWith: { first, _ in first }
        )
        let presentationLeases = Dictionary(uniqueKeysWithValues: rawCandidates.compactMap { candidate in
            let id = MediaIdentifier(candidate.id.rawValue, .tv)
            return library.presentationLease(for: id).map { (id, $0) }
        })
        let candidates = rawCandidates.filter {
            presentationLeases[MediaIdentifier($0.id.rawValue, .tv)] != nil
        }
        var entries: [TMDBID: EpisodeCoord] = [:]
        let candidateIDs = Set(candidates.map(\.id))
        for entry in standing.continuing where candidateIDs.contains(entry.id.id) {
            entries[entry.id.id] = entry.target.episode
        }
        let collectionRevisions = Dictionary(uniqueKeysWithValues: candidates.map { candidate in
            let id = MediaIdentifier(candidate.id.rawValue, .tv)
            return (id, standing.collectionRevisions[id] ?? 0)
        })
        let presentationAuthorities = Dictionary(uniqueKeysWithValues: candidates.map { candidate in
            let id = MediaIdentifier(candidate.id.rawValue, .tv)
            return (id, library.presentationAuthorityRevision(for: id))
        })
        let standingAuthority = NewEpisodeInput.authorityIdentity(
            collections: collectionRevisions, presentations: presentationAuthorities
        )
        return NewEpisodeInput(
            candidates: candidates, entries: entries, standingAuthority: standingAuthority,
            collectionRevisions: collectionRevisions, presentationLeases: presentationLeases,
            presentationAuthorities: presentationAuthorities,
            items: availableItems.filter { presentationLeases[$0.key] != nil }
        )
    }

    /// The episode store `library` belongs with: the paired session's, or the local library's. nil for any other.
    private func episodeProjection(for library: LibraryModel) -> EpisodeLibraryModel? {
        if let session = pairedLibrarySession, session.status == .ready, session.library === library {
            return session.episodes
        }
        if isContinuingLocally, localLibrary === library { return localEpisodes }
        return nil
    }

    /// The poster fade's verdicts (DenKit `TitleAvailability`, as on Apple TV), for the add-ons this device plays
    /// through now. Another household, a changed approval or a local add-on change starts them over.
    var availability: TitleAvailability {
        let scope = availabilityAuthority
        if let verdicts = availabilityVerdicts {
            if availabilityScope != scope {
                availabilityScope = scope
                verdicts.rotateAuthority()
            }
            return verdicts
        }
        let availabilityCache = testStorageRoot.map {
            DiskCacheStore(directory: $0.appendingPathComponent("Availability", isDirectory: true))
        } ?? .persistent(named: "den-mobile-stream-availability")
        let verdicts = TitleAvailability(
            cache: availabilityCache,
            // Every consumer obtains this object through the computed property above, which publishes the current
            // retained digest before returning it. A memo lookup therefore hashes nothing on the poster hot path.
            authority: { [weak self] in self?.availabilityScope ?? "inactive" },
            check: { [weak self] id, ep in
                await self?.streamAvailability(id, episode: ep) ?? .unknown
            }
        )
        availabilityVerdicts = verdicts
        availabilityScope = scope
        let configuration = currentAvailabilityAddonConfiguration
        availabilityAddonConfiguration = configuration
        // The add-ons dead-release marks are kept under from here, so the first install or removal clears them.
        DeadStreamStore.standard.streamAddonsInUse(configuration.addons)
        return verdicts
    }

    /// A viewer/policy replacement only rotates the retained exact key. It must not stall the replacement viewer
    /// behind an unrelated full-directory clear.
    private func rotateAvailabilityAuthority() {
        guard let verdicts = availabilityVerdicts else { return }
        let scope = availabilityAuthority
        guard availabilityScope != scope else { return }
        availabilityScope = scope
        verdicts.rotateAuthority()
    }

    /// Add-on replacement is the one transition that invalidates every persisted verdict and fences the next
    /// read/write behind that clear. Compute and publish the new digest first so stale work cannot reclaim it.
    private func reconcileAvailabilityAddonConfiguration() {
        let replacement = currentAvailabilityAddonConfiguration
        // Dead-release marks are add-on specific: a change of add-ons clears them, verdicts or not.
        DeadStreamStore.standard.streamAddonsInUse(replacement.addons)
        guard let verdicts = availabilityVerdicts else { return }
        guard let previous = availabilityAddonConfiguration else {
            availabilityAddonConfiguration = replacement
            return
        }
        availabilityAddonConfiguration = replacement
        guard previous.owner == replacement.owner else {
            rotateAvailabilityAuthority()
            return
        }
        guard previous.addons != replacement.addons else { return }
        availabilityAuthorityCache = nil
        availabilityScope = availabilityAuthority
        verdicts.invalidateAll()
    }

    private var currentAvailabilityAddonConfiguration: AvailabilityAddonConfiguration {
        if let session = pairedLibrarySession, !isContinuingLocally {
            return AvailabilityAddonConfiguration(
                owner: "household:\(session.namespaceID)", addons: session.installedAddons.map(\.id).sorted()
            )
        }
        return AvailabilityAddonConfiguration(
            owner: "local", addons: (localAddonStore.authorityIDs() ?? ["keychain-unreadable"]).sorted()
        )
    }

    /// Stable across relaunch for the same exact authority, and different for another household/profile/policy,
    /// playback preference, or credential-bearing add-on configuration. Only hashes of install URLs are exposed.
    private var availabilityAuthority: String {
        if let session = pairedLibrarySession, !isContinuingLocally {
            let profile = session.metadataPresentationScope
            let audio = session.playbackPreferences?.preferredAudioLanguage ?? "-"
            let token = "household:\(session.namespaceID):\(profile):\(audio):\(session.addonRevision)"
            if let cached = availabilityAuthorityCache, cached.token == token { return cached.digest }
            let digest = TitleAvailability.authority(
                viewer: "household:\(session.namespaceID):\(profile):\(audio)",
                addons: session.installedAddons.map(\.id)
            )
            availabilityAuthorityCache = (token, digest)
            return digest
        }
        let token = "local:\(localAddonRevision)"
        if let cached = availabilityAuthorityCache, cached.token == token { return cached.digest }
        let digest = TitleAvailability.authority(
            viewer: "local",
            addons: localAddonStore.authorityIDs() ?? ["keychain-unreadable"]
        )
        availabilityAuthorityCache = (token, digest)
        return digest
    }

    private func streamAvailability(_ id: MediaIdentifier, episode: EpisodeCoord?) async -> StreamAvailabilityState {
        let item = MediaItem(identifier: id, title: "", overview: "", posterPath: nil, backdropPath: nil,
                             voteAverage: 0, releaseDate: nil)
        let authority = playbackSourceAuthority
        return await playbackSources.availability(
            MobilePlaybackSourceRequest(item: item, episode: episode, authority: authority)
        )
    }

    var playbackSourceAuthority: MobilePlaybackSourceAuthority {
        guard let library else { return .unavailable }
        return playbackSourceAuthority(for: MobileContentContext(state: self, library: library))
    }

    func playbackSourceAuthority(for context: MobileContentContext) -> MobilePlaybackSourceAuthority {
        guard let library, context == MobileContentContext(state: self, library: library) else {
            return .unavailable
        }
        if isContinuingLocally {
            return .local(navigation: context.authority, addonRevision: localAddonRevision)
        }
        guard let session = pairedLibrarySession else { return .unavailable }
        return .paired(
            navigation: context.authority, policy: session.metadataPresentationScope,
            policyRevision: session.metadataAuthorityRevision, addonRevision: session.addonRevision
        )
    }

    func activateSourceCacheWarmScope(_ authority: MobilePlaybackSourceAuthority) {
        addonBridge.activateCacheWarmScope(authority)
    }

    func cancelSourceCacheWarm() {
        addonBridge.cancelCacheWarm()
    }

    /// The rating sources the profile shows; all of them until its settings arrive.
    var enabledRatingSources: Set<RatingSource> {
        Set(pairedLibrarySession?.playbackPreferences?.enabledRatingSources ?? RatingSource.byPriority)
    }

    /// What a poster's availability fade asks about: nil episode for a film out now, a series' one episode
    /// (`SeriesAvailability` — its new episode, its Continue Watching entry, else S1E1), or nil to ask nothing.
    func availabilityAsk(_ item: MediaItem, library: LibraryModel) async -> EpisodeCoord?? {
        switch item.mediaType {
        case .movie:
            // Never asks about a film that is not out: the same rule as its release badge.
            if let release = item.releaseDate, AirWindow.isFutureRelease(release) { return nil }
            return .some(nil)
        case .tv:
            let record = library.record(item.identifier).map { [$0] } ?? []
            let entry = await episodeProjection(for: library)?.continueEntry(for: item.identifier, library: record)
            let new = newEpisodes.first { $0.identifier == item.identifier }?.coord
            return SeriesAvailability.episode(newEpisode: new, continuing: entry?.target.episode,
                                              continuingIsOut: entry?.upcoming == nil, firstAired: item.releaseDate)
                .map { .some($0) }
        case .person:
            return nil
        }
    }

    func claimHomeAtlasHydration(scope: String, owner: UUID) async {
        await addonBridge.claimHomeHydration(scope: scope, owner: owner)
    }

    func invalidateHomeAtlasHydration(scope: String, owner: UUID) async {
        await addonBridge.invalidateHomeHydration(scope: scope, owner: owner)
    }

    func atlasDetail(_ id: MediaIdentifier) async -> MobileDetailAtlasContent? {
        let result: MobileDetailAtlasContent?
        if pairedLibrarySession != nil, !isContinuingLocally {
            result = await addonBridge.atlasDetail(id, client: discoveryClient)
        } else {
            result = await localAddonStore.perform { [addonBridge, discoveryClient] manifests in
                await addonBridge.atlasDetail(id, client: discoveryClient, authorizedManifests: manifests)
            }
        }
        return result
    }

    /// What discovery the active profile's policy permits (DenKit `DiscoveryAccess`, as on the TV and the web). nil
    /// while no profile is known, which turns every discovery surface off. Local use has no profiles.
    var discoveryAccess: DiscoveryAccess? {
        if isContinuingLocally { return .everything }
        guard let session = pairedLibrarySession else { return nil }
        if session.activeProfile != nil { return session.discoveryAccess }
        return session.status == .ready && session.profileChoices.isEmpty ? .everything : nil
    }

    var allowsDiscovery: Bool { discoveryAccess != nil }

    /// Search and system commands share the same fail-closed discovery policy.
    var allowsRemoteSearch: Bool { discoveryAccess != nil }

    /// People are not titles and their pages list a TMDB filmography, so a policy-restricted search finds titles only.
    var allowsPeopleSearch: Bool { discoveryAccess == .everything }

    /// Which search results may be listed. Remote search answers under the active profile's policy - atlas filters a
    /// restricted profile's before it ranks them - so its results list as Home's rows do, and the policy stops a
    /// title again where it opens and plays. A household without profiles lists every result even under its legacy
    /// maturity ceiling, as the TV does. Library-only search filters by the library.
    func searchPermits(for library: LibraryModel) -> @MainActor (MediaIdentifier) -> Bool {
        if !isContinuingLocally, pairedLibrarySession != nil, allowsRemoteSearch {
            guard discoveryAccess == .eligibleOnly else { return { _ in true } }
            // A restricted profile's own titles follow atlas's (`eligibleStream(_:approved:)`), so a title its library
            // holds lists only while the library still presents it: a revoked approval retires the card.
            return { id in library.record(id) == nil || library.permitsPresentation(id) }
        }
        return library.permitsPresentation
    }

    func searchAccess(for library: LibraryModel) -> TitleSearchService.Access {
        allowsRemoteSearch ? .remote : .syncedLibraryOnly(library.searchableItems)
    }

    /// Search through the same approved Atlas dataset as web and Apple TV. A caller may retain its initiating
    /// authority through the bridge await, so a stale miss cannot start fallback discovery under a new profile.
    func search(_ query: String, scope: TitleSearchScope, access: TitleSearchService.Access,
                isCurrent: @escaping @MainActor () -> Bool = { true }) async throws -> [SearchItem] {
        guard isCurrent() else { throw CancellationError() }
        let client = discoveryClient
        if case .remote = access {
            let answer: [SearchItem]?
            if pairedLibrarySession != nil, !isContinuingLocally {
                answer = await addonBridge.search(query, scope: scope, client: client)
            } else {
                answer = await localAddonStore.perform { [addonBridge] manifests in
                    await addonBridge.search(
                        query, scope: scope, client: client, authorizedManifests: manifests
                    )
                }.flatMap { $0 }
            }
            guard isCurrent() else { throw CancellationError() }
            if let answer { return visibleSearchItems(withPersonalMatches(answer, query: query, scope: scope)) }
        }
        let answer = try await TitleSearchService(client: client).searchItems(
            query, scope: scope, access: access, atlas: nil
        )
        guard isCurrent() else { throw CancellationError() }
        return visibleSearchItems(withPersonalMatches(answer, query: query, scope: scope))
    }

    /// A policy-restricted profile's remote answer is atlas's alone, which leaves out a title the Owner approved for
    /// it by exact title. Its own synced titles matching `query` follow that answer, as on the TV; the library holds
    /// only what the profile's authority presents.
    func withPersonalMatches(_ remote: [SearchItem], query: String, scope: TitleSearchScope) -> [SearchItem] {
        guard discoveryAccess == .eligibleOnly, let library else { return remote }
        return TitleSearchEngine.withApprovedMatches(
            remote, approved: library.searchableItems, query: query, mediaType: scope.mediaType
        )
    }

    /// The single engine that owns every progressive Search snapshot. When Atlas is approved it is wired as
    /// lanes on this engine rather than run later as an unrelated replacement search.
    func searchEngine(access: TitleSearchService.Access) async -> TitleSearchEngine {
        guard case .remote = access else { return TitleSearchEngine(client: discoveryClient) }
        let engine: TitleSearchEngine?
        if pairedLibrarySession != nil, !isContinuingLocally {
            engine = await addonBridge.searchEngine(client: discoveryClient)
        } else {
            engine = await localAddonStore.perform { [addonBridge, discoveryClient] manifests in
                await addonBridge.searchEngine(client: discoveryClient, authorizedManifests: manifests)
            }.flatMap { $0 }
        }
        return engine ?? TitleSearchEngine(client: discoveryClient)
    }

    /// Search's facet browse, the same paged feed tvOS reads (`SearchFacet.feed`): pages 1, 2, 3… on request, with
    /// hidden genres/languages/anime already dropped from each page. The viewer's live authority is applied by
    /// the caller through `searchPermits`.
    func searchFacetPager(_ selected: [SearchFacet], scope: TitleSearchScope) async -> MobileFacetPager {
        let atlas: AtlasIndex?
        if pairedLibrarySession != nil, !isContinuingLocally {
            atlas = await addonBridge.searchFacetAtlas(client: discoveryClient)
        } else {
            atlas = await localAddonStore.perform { [addonBridge, discoveryClient] manifests in
                await addonBridge.searchFacetAtlas(client: discoveryClient, authorizedManifests: manifests)
            }.flatMap { $0 }
        }
        let client = discoveryClient
        let feed = SearchFacet.feed(
            selected, mediaType: scope.mediaType, atlas: atlas, restrictsToEligible: atlas?.failsClosed ?? false,
            fallback: { query, page in try await client.discover(query, page: page).items }
        )
        return { [weak self] page in
            let titles = try await feed.page(page)
            // An empty raw page is the end of the browse; a page whose titles are all hidden is not.
            let visible: [MediaItem] = await MainActor.run {
                guard let self else { return [] }
                return self.visibleSearchItems(titles.map(SearchItem.media)).compactMap { item -> MediaItem? in
                    guard case .media(let media) = item else { return nil }
                    return media
                }
            }
            return MobileFacetPage(items: visible, isEnd: titles.isEmpty)
        }
    }

    func visibleSearchItems(_ items: [SearchItem]) -> [SearchItem] {
        guard let settings = pairedLibrarySession?.playbackPreferences else { return items }
        // Match web explicit search: hidden genres/languages/anime stay hidden, while the release-year floor and
        // Hide Watched do not make a title the viewer explicitly named impossible to find.
        let preferences = settings.discovery
        return items.filter {
            guard case .media(let media) = $0 else { return true }
            return !preferences.hides(media, ignoringYearFloor: true, ignoringMissingPoster: true)
        }
    }

    /// Continues the paged detail rows Apple TV continues: narrative neighbours, fan picks and the iconic
    /// studio feed. Complete rows (franchise, versions and filmographies) deliberately answer no next page.
    func atlasDetailPage(_ id: MediaIdentifier, rowID: String, page: Int) async -> MobileMediaPageOutcome {
        if rowID == "tmdb-more-like-this" {
            return await MobileMediaPageOutcome.loading {
                try await discoveryClient.recommendations(id, page: page).items
            }
        }
        if pairedLibrarySession != nil, !isContinuingLocally {
            return await addonBridge.atlasDetailPage(id, rowID: rowID, page: page, client: discoveryClient)
        }
        return await localAddonStore.perform { [addonBridge, discoveryClient] manifests in
            await addonBridge.atlasDetailPage(
                id, rowID: rowID, page: page, client: discoveryClient, authorizedManifests: manifests
            )
        } ?? .cancelled
    }

    /// Continue More Like This from the exact physical Atlas/TMDB page carried by the retained first result.
    /// nil is retryable (approval/runtime/transport unavailable); only a successful page with `next == nil` ends.
    func atlasMoreLikeThisPage(
        _ id: MediaIdentifier, cursor: MoreLikeThisPage.Cursor, requestBudget: Int
    ) async -> MobileMoreLikeThisPageOutcome {
        if pairedLibrarySession != nil, !isContinuingLocally {
            return await addonBridge.atlasMoreLikeThisPage(
                id, cursor: cursor, requestBudget: requestBudget, client: discoveryClient
            )
        }
        return await localAddonStore.perform { [addonBridge, discoveryClient] manifests in
            await addonBridge.atlasMoreLikeThisPage(
                id, cursor: cursor, requestBudget: requestBudget, client: discoveryClient,
                authorizedManifests: manifests
            )
        } ?? .cancelled
    }

    /// One page from the same shared deep-discovery category used by Apple TV. The add-on URL remains inside
    /// the freshly authorized capability closure; ordinary discover rows still fall back to TMDB.
    func discoveryCategory(_ category: DiscoveryCategory, page: Int = 1,
                           hydrationScope: String? = nil) async -> MobileMediaPageOutcome {
        if pairedLibrarySession != nil, !isContinuingLocally {
            return await addonBridge.discoveryCategory(
                category, page: page, client: discoveryClient, hydrationScope: hydrationScope
            )
        }
        return await localAddonStore.perform { [addonBridge, discoveryClient] manifests in
            await addonBridge.discoveryCategory(category, page: page, client: discoveryClient,
                                                authorizedManifests: manifests,
                                                hydrationScope: hydrationScope)
        } ?? .cancelled
    }

    /// Continue Home's curated rows with the list tvOS continues them on (`HomeDiscoveryCatalog.homePageRequest`),
    /// under the same provider scope as page one, or New Releases silently broadens while scrolling.
    func homeShelfPage(_ rowID: String, page: Int, providerIDs: [Int]) async -> MobileMediaPageOutcome {
        guard page > 1,
              let request = HomeDiscoveryCatalog.homePageRequest(rowID: rowID, providerIDs: providerIDs)
        else { return .empty }
        return await MobileMediaPageOutcome.loading {
            try await discoveryClient.page(request, page: page).items
        }
    }

    /// The add-on catalogs covering one service, for Home's arrivals and Coming Soon (`HomeReleases`).
    func homeServiceCharts() -> HomeReleases.ServiceCharts {
        { [weak self] serviceID, type, country in
            guard let self else { return [] }
            return await serviceAddonRows(serviceID: serviceID, mediaTypes: [type], country: country)
                .map { HomeReleases.ServiceChart(id: $0.id, items: $0.items) }
        }
    }

    func serviceAddonRows(serviceID: Int, mediaTypes: Set<MediaType>, country: String) async
        -> [MobileServiceAddonRow] {
        // Catalog addons carry no maturity evidence, so a policy-restricted profile gets none of their rows (as on
        // the TV and the web).
        guard discoveryAccess == .everything else { return [] }
        if pairedLibrarySession != nil, !isContinuingLocally {
            return await addonBridge.serviceRows(
                serviceID: serviceID, mediaTypes: mediaTypes, country: country
            ) ?? []
        }
        return await localAddonStore.perform { [addonBridge] manifests in
            await addonBridge.serviceRows(
                serviceID: serviceID, mediaTypes: mediaTypes, country: country,
                authorizedManifests: manifests
            )
        } ?? []
    }

    func serviceAddonRowPage(rowID: String, page: Int, pageSize: Int, country: String) async -> [MediaItem] {
        guard discoveryAccess == .everything else { return [] }
        if pairedLibrarySession != nil, !isContinuingLocally {
            return await addonBridge.serviceRowPage(
                rowID: rowID, page: page, pageSize: pageSize, country: country
            ) ?? []
        }
        return await localAddonStore.perform { [addonBridge] manifests in
            await addonBridge.serviceRowPage(
                rowID: rowID, page: page, pageSize: pageSize, country: country,
                authorizedManifests: manifests
            )
        } ?? []
    }

    func recordAtlasHomeComposition(categoryCount: Int, leadingCount: Int) {
        let message = "mobile Home composed \(categoryCount + leadingCount) rows " +
            "(\(categoryCount) deep categories, \(leadingCount) leading)"
        DenLog.shared.info(.addon, message)
    }

    var library: LibraryModel? {
        if sessionState == .available, !isContinuingLocally { return pairedLibrarySession?.library }
        return localLibrary
    }

    /// Resolve stable SharePlay coordinates under this participant's current profile and source authority.
    /// The session callback is checked after catalog I/O and immediately before playback ownership changes.
    func joinSharePlay(
        _ activity: DenWatchActivity, isCurrent: @escaping @MainActor () -> Bool
    ) async {
        guard isCurrent(), let library, let identifier = activity.identifier else { return }
        let context = MobileContentContext(state: self, library: library)
        let client = discoveryClient
        guard let bundle = try? await client.fullDetail(identifier), isCurrent(),
              self.library === library, context.isCurrent(in: self, library: library) else { return }
        let episode = activity.episodeCoordinate
        if identifier.mediaType == .tv, episode == nil { return }
        guard isCurrent(), self.library === library,
              context.isCurrent(in: self, library: library) else { return }
        await nativePlayback.begin(
            item: bundle.detail.asItem, episode: episode, runtimeMinutes: nil,
            state: self, library: library, context: context, automaticallyChoose: true, fresh: true
        )
    }

    func skipSegments(for item: MediaItem, episode: EpisodeCoord?, duration: TimeInterval?) async -> SkipSegments {
        let request = MobilePlaybackSourceRequest(
            item: item, episode: episode, authority: playbackSourceAuthority
        )
        guard request.hasExactCoordinates,
              let imdb = try? await discoveryClient.externalIDs(item.identifier).imdb else { return .none }
        return await SkipDBClient(httpClient: http, baseURL: edgeURL).segments(
            imdbID: imdb, season: request.season, episode: request.episode,
            durationSeconds: duration.flatMap { $0.isFinite && $0 > 0 ? Int($0) : nil }
        )
    }

    func localAddonManifests(refresh: Bool = false) async -> [MobileLocalAddonStore.DisplayManifest]? {
        guard pairedLibrarySession == nil || isContinuingLocally else { return nil }
        let authority = playbackSourceAuthority
        let displayed = await localAddonStore.displayed { [addonBridge] url in
            await addonBridge.localManifestHealth(url, refresh: refresh)
        }
        guard authority == playbackSourceAuthority,
              pairedLibrarySession == nil || isContinuingLocally else { return nil }
        return displayed
    }

    @discardableResult
    func installLocalAddon(_ manifestURL: String) async -> Bool {
        await installLocalAddonResult(manifestURL).isInstalled
    }

    func installLocalAddonResult(_ manifestURL: String) async -> MobileLocalAddonStore.InstallResult {
        guard pairedLibrarySession == nil || isContinuingLocally else { return .superseded }
        let authority = playbackSourceAuthority
        let result = await localAddonStore.install(
            manifestURL,
            // A tap on Install is an explicit retry boundary; do not replay a short negative-cache result.
            inspect: { [addonBridge] url in await addonBridge.localManifestHealth(url, refresh: true) },
            isCurrent: { @MainActor [weak self] in self?.playbackSourceAuthority == authority }
        )
        if case .installed(let receipt) = result {
#if DEBUG
            await testingLocalAddonDidMutate?()
#endif
            guard playbackSourceAuthority == authority,
                  pairedLibrarySession == nil || isContinuingLocally else {
                guard await localAddonStore.rollback(receipt) != .unavailable else {
                    acceptUncompensatedLocalAddonMutation()
                    return .rollbackFailed
                }
                return .superseded
            }
            localAddonRevision &+= 1
            addonBridge.activateCacheWarmScope(playbackSourceAuthority)
            reconcileAvailabilityAddonConfiguration()
        }
        return result
    }

    @discardableResult
    func removeLocalAddon(_ id: String) async -> Bool {
        await removeLocalAddonResult(id) == .removed
    }

    func removeLocalAddonResult(_ id: String) async -> MobileLocalAddonStore.RemovalResult {
        guard pairedLibrarySession == nil || isContinuingLocally else { return .superseded }
        let authority = playbackSourceAuthority
        guard let receipt = await localAddonStore.removeWithReceipt(id) else { return .notFound }
#if DEBUG
        await testingLocalAddonDidMutate?()
#endif
        guard playbackSourceAuthority == authority,
              pairedLibrarySession == nil || isContinuingLocally else {
            switch await localAddonStore.rollback(receipt) {
            case .restored, .superseded: return .superseded
            case .unavailable:
                acceptUncompensatedLocalAddonMutation()
                return .rollbackFailed
            }
        }
        localAddonRevision &+= 1
        addonBridge.activateCacheWarmScope(playbackSourceAuthority)
        reconcileAvailabilityAddonConfiguration()
        return .removed
    }

    /// A failed conditional rollback means Keychain may already contain the mutation. Treat that durable content
    /// as a new local capability generation even while a paired library is on screen: old local source/cache work
    /// must never become current again when the viewer returns, and exact add-on hashes provide the same fence
    /// after relaunch. The visible recovery remains truthful, but correctness does not depend on it surviving.
    private func acceptUncompensatedLocalAddonMutation() {
        localAddonRevision &+= 1
        availabilityAuthorityCache = nil
        reconcileAvailabilityAddonConfiguration()
    }

    enum JoinPhase: Equatable {
        case idle, joining, recovering, failed(String)
    }

    var householdJoinInFlight: Bool { joinPhase == .joining || joinPhase == .recovering }

    enum SessionState: Equatable {
        case loading, missing, available, unavailable, corrupt
    }

    /// den-edge's device API, which this app and its performance reports both talk to: the server this device
    /// connected to, else the build's `DEN_EDGE_API_HOST`, or `DenServerConfiguration.unconfiguredEdge` (which fails
    /// on the device) when there is neither.
    nonisolated static var defaultEdgeURL: URL {
        DenServerChoice.device.api(build: .current) ?? DenServerConfiguration.unconfiguredEdge
    }
    /// The same trusted-at-home bootstrap Apple TV uses. Requests remain addressed at the public names; this URL is
    /// only where route discovery begins, and its table is accepted only when it proves possession of our library.
    /// A server this device connected to is both; a build without a LAN address bootstraps from the API name.
    nonisolated static var defaultBootstrapURL: URL {
        DenServerChoice.device.customURL ?? DenServerConfiguration.current.lanBootstrap ?? defaultEdgeURL
    }

    /// Reports go to the household's den-edge; with none, nothing is sent.
    static func configureReports() {
        guard let edge = DenServerChoice.device.api(build: .current) else { return }
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        PerformanceAudit.configure(baseURL: edge, platform: pad ? .ipados : .ios)
        FailureAudit.configure(baseURL: edge, platform: pad ? .ipados : .ios)
    }

    /// The client the "Connect to your Den" check goes out on. A test run reaches no server.
    nonisolated static var serverProbeHTTP: any HTTPClient {
        TestRunEdgeGuard.isTestRun(arguments: ProcessInfo.processInfo.arguments,
                                   environment: ProcessInfo.processInfo.environment)
            ? TestRunHTTPClient() : URLSession.uncached
    }

    // The initializer is the auditable composition root; each stored dependency is assigned exactly once here.
    // swiftlint:disable:next function_body_length
    init(
        secure: (any SecureStore)? = nil,
        http: (any HTTPClient)? = nil,
        edgeURL: URL = MobileAppState.defaultEdgeURL,
        addonHTTP: (any HTTPClient)? = nil,
        persistentHTTPCache: Bool? = nil,
        playbackSources: (any MobilePlaybackSourceResolving)? = nil,
        airing: (@Sendable ([AiringRef]) async -> [TMDBID: SeriesAiring])? = nil,
        newEpisodeSuiteName: String? = nil,
        newEpisodeDidWrite: @escaping @Sendable () -> Void = {},
        newEpisodeWillCommitAiring: (@Sendable () async -> Void)? = nil,
        newEpisodeWillCommitNotification: (@MainActor @Sendable () async -> Void)? = nil,
        newEpisodeWillPublish: (@Sendable () async -> Void)? = nil,
        newEpisodeWillReadStanding: (@Sendable () async -> Void)? = nil,
        testingLibrarySeed: [LibraryRecord]? = nil,
        testingLibraryStore: (any LibraryStore)? = nil,
        testingEpisodes: EpisodeLibraryModel? = nil,
        localLibraryDirectory: URL? = nil,
        pairedLibraryRootDirectory: URL? = nil,
        pairedLibraryCacheFiles: any PairedLibraryCacheFileManaging = FileManager.default,
        retiredDiagnosticsDirectory: URL? = nil,
        retiredDiagnosticsFiles: any PairedLibraryCacheFileManaging = FileManager.default
    ) {
        let testRun = TestRunEdgeGuard.isTestRun(arguments: ProcessInfo.processInfo.arguments,
                                                 environment: ProcessInfo.processInfo.environment)
        let testStorageRoot = testRun ? FileManager.default.temporaryDirectory
            .appendingPathComponent("den-mobile-hosted-tests", isDirectory: true)
            .appendingPathComponent(ProcessInfo.processInfo.globallyUniqueString, isDirectory: true) : nil
        let resolvedSecure: any SecureStore
        if let secure {
            resolvedSecure = secure
        } else if testRun {
            resolvedSecure = InMemorySecureStore()
        } else {
            resolvedSecure = KeychainSecureStore(service: DenBuildIdentity.mobileKeychainService)
        }
        let resolvedHTTP: any HTTPClient
        if let http {
            resolvedHTTP = http
        } else if testRun {
            resolvedHTTP = TestRunHTTPClient()
        } else {
            resolvedHTTP = URLSession.uncached
        }
        // Everything that is not an add-on (TMDB, den-edge) shares one resilient, origin-authoritative
        // stack. Retry-After and the standard/legacy rate-limit reset headers pace every host; GET responses are
        // persisted unless the origin says `no-store`. With no freshness directive an entry is immediately
        // conditional. POSTs pass through.
        let persistentCache = persistentHTTPCache ?? !testRun
        let externalHTTP = Self.externalHTTP(resolvedHTTP, persistent: persistentCache)
        let store = HouseholdSessionStore(secure: resolvedSecure)
        let addonApprovals = PairedAddonApprovalStore(secure: resolvedSecure)
        // Add-ons sit on the raw transport, not under `externalHTTP`: see `AddonNetwork`.
        let routeHomeCheck = Self.routeHomeCheck(secure: resolvedSecure, transport: resolvedHTTP)
        self.routeHomeCheck = routeHomeCheck
        let resolvedAddonHTTP: any HTTPClient
        let refresher: RouteRefresher?
        if let addonHTTP {
            resolvedAddonHTTP = addonHTTP
            refresher = nil
        } else {
            let network = Self.addonNetwork(
                secure: resolvedSecure, transport: resolvedHTTP, edgeURL: edgeURL,
                homeCheck: routeHomeCheck
            )
            resolvedAddonHTTP = network.client
            refresher = network.routes
        }
        addonClient = resolvedAddonHTTP
        routeRefresher = testRun ? nil : refresher
        sessionStore = store
        recoveryAdopter = HouseholdRecoveryAdopter(store: store)
        self.http = externalHTTP
        self.edgeURL = edgeURL
        hasServer = edgeURL != DenServerConfiguration.unconfiguredEdge
        self.testStorageRoot = testStorageRoot
        if testRun {
            guard let defaults = UserDefaults(suiteName: "fi.oxy.den.mobile.hosted-tests") else {
                preconditionFailure("hosted tests require isolated mobile defaults")
            }
            identityDefaults = defaults
        } else {
            identityDefaults = .standard
        }
        self.localLibraryDirectory = localLibraryDirectory
            ?? testStorageRoot?.appendingPathComponent("Local", isDirectory: true)
        pairedLibraryCaches = PairedLibraryCacheStore(
            root: pairedLibraryRootDirectory
                ?? testStorageRoot?.appendingPathComponent("Households", isDirectory: true),
            files: pairedLibraryCacheFiles
        )
        retiredDiagnostics = RetiredMobileDiagnosticsStore(
            documents: retiredDiagnosticsDirectory
                ?? testStorageRoot?.appendingPathComponent("Documents", isDirectory: true),
            files: retiredDiagnosticsFiles
        )
        secureStore = resolvedSecure
        playbackSourceOverride = playbackSources
#if DEBUG
        trailerResolutionOverride = nil
#endif
        airingOverride = airing
        self.newEpisodeSuiteName = newEpisodeSuiteName
        self.newEpisodeDidWrite = newEpisodeDidWrite
        self.newEpisodeWillCommitAiring = newEpisodeWillCommitAiring
        self.newEpisodeWillCommitNotification = newEpisodeWillCommitNotification
        self.newEpisodeWillPublish = newEpisodeWillPublish
        self.newEpisodeWillReadStanding = newEpisodeWillReadStanding
        self.addonApprovals = addonApprovals
        localAddonStore = MobileLocalAddonStore(secure: resolvedSecure)
        // Source lookups (`/stream`, whose answers carry expiring debrid links) use the uncached client. Atlas,
        // manifests and artwork keep exactly the freshness their headers grant, over the same client.
        let cachedAddonHTTP = Self.cachedAddonHTTP(resolvedAddonHTTP, persistent: persistentCache)
        let policy = AtlasPolicyScope()
        discoveryPolicy = policy
        addonBridge = MobileAddonCapabilityBridge(
            approvals: addonApprovals, http: resolvedAddonHTTP, metadataHTTP: cachedAddonHTTP,
            manifestHTTP: cachedAddonHTTP, discoveryPolicy: policy
        )
        addonActivity = AddonActivityService(
            http: resolvedAddonHTTP,
            product: .appleMobile,
            defaults: testRun ? nil : .standard
        )
        let clients = MobileDiscoveryClients(transport: externalHTTP, edgeURL: edgeURL, discoveryPolicy: policy)
        discoveryClients = clients
        discoveryClient = clients.anonymous()
        joiner = HouseholdJoiner(client: PairingClient(http: externalHTTP, baseURL: edgeURL), store: store)
        configureAddonActivity()
#if DEBUG
        let testingStore = testingLibraryStore
            ?? testingLibrarySeed.map { InMemoryLibraryStore($0) as any LibraryStore }
        if let testingStore {
            localLibrary = LibraryModel(
                store: testingStore,
                deviceIdentity: { LibraryDeviceIdentityResolution(id: "mobileuitest0001") }
            )
            localEpisodes = testingEpisodes
            sessionState = .missing
            isContinuingLocally = true
            didStart = true
            bindAddonActivityForActiveLibrary()
        }
#endif
    }

    private static func externalHTTP(_ http: any HTTPClient, persistent: Bool) -> any HTTPClient {
        let resilient = ResilientHTTPClient(wrapping: http, policy: .default)
        guard persistent else { return resilient }
        return CachingHTTPClient(
            wrapping: resilient, store: .persistent(named: "den-mobile-external-http"), ttl: 0,
            trustsOriginOnly: true
        )
    }

    /// Manifests, Atlas and artwork over the add-on client, kept on disk for as long as their origin allows. Never
    /// used for `/stream`, whose answers carry expiring links.
    private static func cachedAddonHTTP(_ http: any HTTPClient, persistent: Bool) -> any HTTPClient {
        guard persistent else { return http }
        return CachingHTTPClient(
            wrapping: http, store: .persistent(named: "den-mobile-addon-http"), ttl: 0, trustsOriginOnly: true
        )
    }

    /// The add-on client — `AddonNetwork` and `RouteRefresher`, the construction tvOS uses — over `transport`, the raw
    /// session. The one difference from tvOS is `PreparedMobileAddonHTTPClient`: the first add-on request waits for
    /// the routes table, so a phone doesn't send it to the public name before it knows the LAN one, and an Access
    /// login page is not cached as a broken manifest. tvOS has no such wait: its kept https winners apply at launch,
    /// and a kept LAN winner once its launch refresh passes the home check.
    private static func addonNetwork(secure: any SecureStore, transport: any HTTPClient, edgeURL: URL,
                                     homeCheck: RouteHomeCheck)
        -> (client: any HTTPClient, routes: RouteRefresher) {
        let accessID = Self.bundledSecret("DenCFAccessClientID")
        let accessSecret = Self.bundledSecret("DenCFAccessClientSecret")
        let access = MobileAccessCredentials.resolve(
            secure: secure, bundledID: accessID, bundledSecret: accessSecret
        )
        let token: OriginRoutes.AccessToken? = switch access {
        case .available(let pair, _): (pair.id, pair.secret)
        case .unavailable: nil
        }
        // Read per refresh while this state follows the device's server, so one connected before joining
        // (`useServer`) is where the table comes from.
        let followsDevice = edgeURL == Self.defaultEdgeURL
        let refresher = RouteRefresher(
            edge: { followsDevice ? Self.defaultBootstrapURL : edgeURL }, probe: transport,
            homeCheck: { await homeCheck.holdsLibrary($0) }
        )
        let routed = AddonNetwork.routedTransport(
            over: transport, access: { token }, whenARouteFails: { refresher.routeFailed() }
        )
        // Away from home Hearth is reached through den-edge's relay, which serves household members only.
        OriginRoutes.shared.configureMembership {
            guard case .session(let household) = HouseholdSessionStore(secure: secure).load() else { return nil }
            let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: household.libraryKey))
            return "\(keys.id):\(keys.member)"
        }
        let preparation = MobileAddonRoutePreparation { await refresher.refreshAndWaitForProbe() }
        return (PreparedMobileAddonHTTPClient(inner: AddonNetwork.client(over: routed), preparation: preparation),
                refresher)
    }

    /// A route refresh for a network change, once the app is running (never in a test run).
    func networkChanged() {
        routeRefresher?.refresh()
    }

    /// The shared home check, keyed by the household session this phone holds.
    static func routeHomeCheck(secure: any SecureStore, transport: any HTTPClient) -> RouteHomeCheck {
        RouteHomeCheck(http: transport, keys: {
            guard case .session(let household) = HouseholdSessionStore(secure: secure).load() else { return nil }
            return LibraryWire.Keys(libraryKey: SymmetricKey(data: household.libraryKey))
        })
    }

    private static func bundledSecret(_ key: String) -> String {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !value.isEmpty, !value.hasPrefix("$(") else { return "" }
        return value
    }

#if DEBUG
    convenience init(
        secure: any SecureStore, http: any HTTPClient,
        trailerResolution: @escaping @MainActor (MediaIdentifier, String?) async -> ResolvedTrailer,
        testingLibrarySeed: [LibraryRecord]
    ) {
        self.init(secure: secure, http: http, testingLibrarySeed: testingLibrarySeed)
        trailerResolutionOverride = trailerResolution
    }
#endif

    func start() async {
        guard !didStart, !isStarting else { return }
        if connectivity == nil {
            connectivity = MobileConnectivityMonitor(
                restored: { [weak self] in
                    self?.nativePlayback.connectivityRestored()
                    self?.addonActivity.connectivityRestored()
                },
                changed: { [weak self] in self?.networkChanged() }
            )
        }
        let span = Perf.begin("launch: remembered session")
        if !didPruneDiskCaches {
            didPruneDiskCaches = true
            // Detached and unawaited: pruning is directory metadata work that must not delay the first paint.
            let prune = pruneDiskCaches
            Task.detached(priority: .utility) { prune() }
        }
        isStarting = true
        startupError = nil
        await retryRetiredDiagnosticsCleanupIfNeeded()
        var retiredCacheCleanupFailed = false
        if !didAttemptRetiredCacheCleanup {
            didAttemptRetiredCacheCleanup = true
            let caches = pairedLibraryCaches
            do {
                try await Task.detached(priority: .utility) { try caches.removeRetired() }.value
            } catch {
                retiredCacheCleanupFailed = true
                DenLog.shared.error(.library, "could not erase a retired household cache: \(error)")
                FailureAudit.report(operation: .persistence, kind: .storage, errorClass: .unknown, module: .app)
            }
        }
        restoreSession()
        // Persisted copies are untrusted until this process has reopened and authorized the exact active viewer.
        retireExternalContent()
        defer { isStarting = false }
        if let householdSession {
            // Paired launch does not touch the unrelated local-only SQLite stores. They are opened lazily only if
            // the viewer explicitly leaves the household, matching web and TV's straight-to-profile path.
            didStart = true
            DenLog.shared.info(.perf, "launch: remembered household admitted at \(Perf.sinceProcessStartText)")
            await activateHousehold(householdSession)
            if retiredCacheCleanupFailed { noteRetiredCacheCleanupFailure() }
            if !retiredDiagnosticsCleanupComplete { noteRetiredDiagnosticsCleanupFailure() }
            Perf.end(span, "paired")
            return
        }
        await openLocalLibrary(refresh: true)
        if retiredCacheCleanupFailed { noteRetiredCacheCleanupFailure() }
        if !retiredDiagnosticsCleanupComplete { noteRetiredDiagnosticsCleanupFailure() }
        didStart = true
        Perf.end(span, "local")
    }

    func retry() async {
        localLibrary = nil
        localEpisodes = nil
        localEpisodeRevision = 0
        didStart = false
        await start()
    }

    /// Makes a completed local episode mutation observable without weakening the exact-projection authority check.
    /// Calling this after a no-op is harmless because the actor revision remains unchanged.
    func publishLocalEpisodeChanges(from expectedEpisodes: EpisodeLibraryModel) async {
        guard isContinuingLocally, localEpisodes === expectedEpisodes else { return }
        let revision = await expectedEpisodes.contentRevision
        guard isContinuingLocally, localEpisodes === expectedEpisodes else { return }
        if localEpisodeRevision != revision { localEpisodeRevision = revision }
    }

    func refresh() async {
        if sessionState == .available, !isContinuingLocally {
            pairedLibrarySession?.syncOnForeground()
        } else {
            await localLibrary?.refresh()
        }
    }

    /// A pull to refresh: a pass of its own, finished before the caller reloads. `refresh()` shares the pass the
    /// return to the foreground already made, so it would do nothing here.
    func refreshOnDemand() async {
        if sessionState == .available, !isContinuingLocally, let session = pairedLibrarySession {
            await session.synchronize()
        } else {
            await localLibrary?.refresh()
        }
    }

    func setPresentationActive(_ value: Bool) {
        // Keep speculative playback admission synchronized even when another root already published the same
        // aggregate phase. A newly-created coordinator must not inherit its optimistic default while backgrounded.
        nativePlayback.setSpeculativePlaybackWorkActive(value)
        guard presentationActive != value else { return }
        presentationActive = value
        pairedLibrarySession?.setPresentationActive(value)
    }

    func checkHouseholdKeyRotationRecovery() async {
        guard let paired = pairedLibrarySession, !householdKeyRotationInFlight else { return }
        paired.refreshHouseholdKeyRotationRecovery()
        switch paired.libraryKeyRotationRecovery {
        case .interruptedLegacy, .interruptedProfile:
            _ = await performHouseholdKeyRotation(on: paired) {
                await paired.resumeSavedHouseholdKeyRotation()
            }
        case .unavailable:
            sessionNotice = "Saved library-key reset recovery is still unavailable. Unlock this device and try again."
        case .heldSuccessor:
            sessionNotice = "A possible successor key is saved. Review Library Key Recovery before unlinking."
        case .none:
            break
        }
    }

    /// Points den-edge's clients at `url`, the server the pairing screen just connected to (`DenServerSetupModel`
    /// has kept it). Only before a household is held: until then the pairing client and anonymous discovery are the
    /// only things addressed at a server, and every later client is built from `edgeURL`.
    func useServer(_ url: URL) {
        guard householdSession == nil, pairedLibrarySession == nil else { return }
        edgeURL = url
        joiner = HouseholdJoiner(client: PairingClient(http: http, baseURL: url), store: sessionStore)
        let clients = MobileDiscoveryClients(transport: http, edgeURL: url, discoveryPolicy: discoveryPolicy)
        clients.setInterfaceLanguage(discoveryClients.interfaceLanguage)
        clients.setWatchRegion(discoveryClients.currentWatchRegion)
        discoveryClients = clients
        useAnonymousDiscoveryClient()
        hasServer = true
        routeRefresher?.refresh()
        if !TestRunEdgeGuard.isTestRun(arguments: ProcessInfo.processInfo.arguments,
                                       environment: ProcessInfo.processInfo.environment) {
            Self.configureReports()
        }
    }

    func joinHousehold(code: String, label: String) async {
        guard sessionState == .missing, !householdJoinInFlight,
              !Self.hasProtectedRotationState(in: secureStore, householdID: nil) else { return }
        joinPhase = .joining
        do {
            apply(try await joiner.join(code: code, label: label))
        } catch {
            DenLog.shared.error(.pairing, "mobile household join failed: \(error)")
            joinPhase = .failed("Den couldn’t reach the pairing service. Check your connection and try again.")
        }
    }

    func adoptRecoveredHousehold(_ redemption: RecoveryCodeService.Redemption) async
        -> HouseholdRecoveryAdopter.Outcome {
        guard sessionState == .missing, householdSession == nil, !householdJoinInFlight
                && !Self.hasProtectedRotationState(in: secureStore, householdID: nil)
        else { return .sessionAlreadyPresent }
        joinPhase = .recovering
        let outcome = await recoveryAdopter.adopt(redemption)
        if case .adopted(let session) = outcome {
            guard validateKidJournalOwner(session) else {
                return sessionState == .missing ? .differentHousehold : .storageUnavailable
            }
            householdSession = session
            sessionState = .available
            sessionNotice = nil
            joinPhase = .idle
            isContinuingLocally = false
            // As after a join: the launch refresh's home check had no household to pass with.
            routeRefresher?.refresh()
            await activateHousehold(session)
        } else {
            joinPhase = .idle
        }
        return outcome
    }

    func redeemRecoveryCode(_ text: String)
        async -> Result<RecoveryCodeService.Redemption, RecoveryKeeper.RedeemError> {
        await RecoveryCodeService.redeem(text, http: http, edgeURL: edgeURL)
    }

    private func apply(_ outcome: HouseholdJoiner.Outcome) {
        switch outcome {
        case .joined(let session):
            guard validateKidJournalOwner(session) else { return }
            householdSession = session
            sessionState = .available
            sessionNotice = nil
            joinPhase = .idle
            // The launch refresh ran before this device held a household, so its home check could not pass.
            routeRefresher?.refresh()
            Task { await activateHousehold(session) }
        case .sessionAlreadyPresent:
            restoreSession()
            joinPhase = .idle
            if let householdSession, sessionState == .available {
                Task { await activateHousehold(householdSession) }
            }
        case .sessionUnavailable:
            householdSession = nil
            sessionState = .unavailable
            sessionNotice = "Den couldn’t read the saved secure session. It was not replaced."
            joinPhase = .idle
        case .sessionCorrupt:
            householdSession = nil
            sessionState = .corrupt
            sessionNotice = "The saved Den session is unreadable. It was left untouched."
            joinPhase = .idle
        default:
            joinPhase = .failed(Self.joinFailureMessage(outcome))
        }
    }

    func forgetHousehold() {
        guard !householdKeyRotationBlocksForgetting else {
            // swiftlint:disable:next line_length
            sessionNotice = String(localized: "Finish the saved household operation before forgetting this household. Its recovery state may hold the only profile or library key.")
            return
        }
        let priorSession = householdSession
        pairedLibrarySession?.deactivate()
        pairedLibrarySession = nil
        homeOpeningTask?.cancel()
        homeOpeningTask = nil
        homeOpeningKey = nil
        homeOpeningSnapshot = nil
        useAnonymousDiscoveryClient()
        let stagedCache: PairedLibraryCacheStore.Staged?
        do {
            stagedCache = try priorSession.flatMap {
                try pairedLibraryCaches.stage(namespace: PairedLibrarySession.namespaceID(for: $0))
            }
        } catch {
            sessionNotice = "Den couldn’t safely retire this household’s on-device cache, so the link was kept. "
                + "Unlock this device and try again."
            DenLog.shared.error(.library, "could not quarantine household cache before forgetting: \(error)")
            if let priorSession { Task { await activateHousehold(priorSession) } }
            return
        }
        guard sessionStore.remove() else {
            let restored = stagedCache.map { pairedLibraryCaches.restore($0) } ?? true
            sessionNotice = restored
                ? "The secure session couldn’t be removed. Unlock your device and try again."
                : "The secure session couldn’t be removed. Its rebuildable cache was retired safely but could not "
                    + "be restored; unlock this device and try again."
            if let priorSession { Task { await activateHousehold(priorSession) } }
            return
        }
        householdSession = nil
        sessionState = .missing
        isContinuingLocally = false
        sessionNotice = nil
        joinPhase = .idle
        addonActivity.purgeAll()
    }

    func showPairing() {
        guard sessionState == .missing else { return }
        sessionNotice = nil
        joinPhase = .idle
        isContinuingLocally = false
    }

    func continueLocally() {
        guard !householdKeyRotationBlocksForgetting else {
            sessionNotice = String(localized: "Finish the saved household operation before leaving the household library.")
            return
        }
        pairedLibrarySession?.deactivate()
        pairedLibrarySession = nil
        homeOpeningTask?.cancel()
        homeOpeningTask = nil
        homeOpeningKey = nil
        homeOpeningSnapshot = nil
        useAnonymousDiscoveryClient()
        isContinuingLocally = true
        Task {
            if localLibrary == nil { await openLocalLibrary(refresh: true) } else { await localLibrary?.refresh() }
        }
    }

    private func openLocalLibrary(refresh: Bool) async {
        guard localLibrary == nil, localEpisodes == nil else {
            if refresh { await localLibrary?.refresh() }
            return
        }
        do {
            let directory = try localLibraryDirectory ?? Self.libraryDirectory()
            // An injected directory (a hosted test run's isolated root) may not exist yet; SQLite will not create it.
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let store = try SQLiteLibraryStore(path: directory.appendingPathComponent("library.sqlite").path)
            let identity = LibraryDeviceIdentity.resolution(in: identityDefaults)
            let model = LibraryModel(store: store, deviceIdentity: { identity })
            let episodes = try EpisodeLibraryModel(
                path: directory.appendingPathComponent("episodes.sqlite").path, deviceID: identity.id
            )
            if refresh { await model.refresh() }
            localLibrary = model
            localEpisodes = episodes
            bindAddonActivityForActiveLibrary()
        } catch {
            startupError = "Den couldn’t open its library. Your existing data was left untouched."
            DenLog.shared.error(.library, "mobile library startup failed: \(error)")
        }
    }

    func useHouseholdLibrary() {
        restoreSession()
        guard let householdSession, sessionState == .available else { return }
        isContinuingLocally = false
        Task { await activateHousehold(householdSession) }
    }

    func retryHouseholdLibrary() {
        restoreSession()
        guard let householdSession, sessionState == .available else { return }
        Task { await activateHousehold(householdSession) }
    }

    func retrySessionAccess() {
        guard sessionState == .unavailable else { return }
        restoreSession()
        if let householdSession, sessionState == .available {
            Task { await activateHousehold(householdSession) }
        }
    }

    /// Retires the one legacy Documents report from older builds. Success latches for this process; a protected-
    /// storage failure remains pending and the existing active-scene transition retries after unlock without polling.
    func retryRetiredDiagnosticsCleanupIfNeeded() async {
        guard !retiredDiagnosticsCleanupComplete, !retiredDiagnosticsCleanupInFlight else { return }
        retiredDiagnosticsCleanupInFlight = true
        defer { retiredDiagnosticsCleanupInFlight = false }
        let store = retiredDiagnostics
        do {
            try await Task.detached(priority: .utility) { try store.removeLegacyReport() }.value
            retiredDiagnosticsCleanupComplete = true
            clearRetiredDiagnosticsCleanupFailure()
        } catch {
            if !didReportRetiredDiagnosticsCleanupFailure {
                didReportRetiredDiagnosticsCleanupFailure = true
                DenLog.shared.error(.library, "could not erase the retired mobile diagnostics report")
                FailureAudit.report(operation: .persistence, kind: .storage, errorClass: .unknown, module: .app)
            }
            noteRetiredDiagnosticsCleanupFailure()
        }
    }

    func discardCorruptSession() {
        guard sessionState == .corrupt else { return }
        guard !householdKeyRotationBlocksForgetting else {
            sessionNotice = "The unreadable session cannot be discarded while saved key-reset recovery remains."
            return
        }
        guard sessionStore.remove() else {
            sessionNotice = "The unreadable secure session couldn’t be removed. Unlock your device and try again."
            return
        }
        householdSession = nil
        sessionState = .missing
        sessionNotice = Self.removeAllPairedLibraryCaches()
            ? nil
            : "The unreadable link was removed, but Den couldn’t erase an orphaned household cache. "
                + "Unlock this device and try again before linking."
        joinPhase = .idle
    }

    func showSessionRecovery() {
        guard sessionState == .unavailable || sessionState == .corrupt else { return }
        isContinuingLocally = false
    }

    private func restoreSession() {
        switch sessionStore.load() {
        case .session(let session):
            householdSession = session
            sessionState = .available
            sessionNotice = nil
        case .missing:
            householdSession = nil
            sessionState = .missing
            sessionNotice = nil
        case .unavailable:
            householdSession = nil
            sessionState = .unavailable
            sessionNotice = "Unlock this device to read its secure Den session."
        case .corrupt:
            householdSession = nil
            sessionState = .corrupt
            sessionNotice = "The saved Den session is unreadable. It was left untouched."
            FailureAudit.report(operation: .session, kind: .protocol, errorClass: .decodeError, module: .app)
        }
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func activateHousehold(_ session: HouseholdSession) async {
        pairedLibrarySession?.deactivate()
        pairedLibrarySession = nil
        homeOpeningTask?.cancel()
        homeOpeningTask = nil
        homeOpeningKey = nil
        homeOpeningSnapshot = nil
        householdOpenError = nil
        guard !isContinuingLocally, householdSession == session, sessionState == .available else { return }
        do {
#if DEBUG
            try await testingHouseholdOpenProbe?(session)
#endif
            let identity = LibraryDeviceIdentity.resolution(in: identityDefaults)
            let directory = try pairedLibraryDirectory(for: session)
            // Edge-only metadata hydration: household membership lends the shared TMDB key, so mobile neither
            // persists a separate API key nor passes a library capability beyond this private client closure.
            let metadata = discoveryClients.paired(session: session)
            let paired = try await PairedLibrarySession(
                session: session, http: http, edgeURL: edgeURL,
                stateDirectory: directory,
                deviceIdentity: identity, deviceName: UIDevice.current.name,
                resolveDisplay: { id in try? await metadata.item(id) },
                resolveDetail: { id in try? await metadata.detail(id) },
                resolveMaturity: { [addonBridge] id, policy in
                    await addonBridge.maturity(id, policy: policy)
                },
                addonApprovals: addonApprovals,
                secureStore: secureStore,
                simklClientID: (Bundle.main.object(forInfoDictionaryKey: "DenSimklClientID") as? String) ?? "",
                jobsHTTP: addonClient,
                prepareProfileDirectory: { profileDirectory in
                    try Self.preparePairedProfileDirectory(
                        profileDirectory, householdDirectory: directory
                    )
                }
            )
            try Self.protectPairedLibraryFiles(in: directory)
            discoveryClient = metadata
            pairedLibrarySession = paired
            let namespaceID = paired.namespaceID
            routeHomeCheck.observeUpdateRequired { [weak paired] libraryID, minimum in
                guard libraryID == namespaceID else { return }
                await paired?.rememberUpdateRequired(minimum, for: libraryID)
            }
            switch paired.libraryKeyRotationRecovery {
            case .interruptedLegacy, .interruptedProfile:
                sessionNotice = "Finishing an interrupted library-key reset…"
                _ = await performHouseholdKeyRotation(on: paired) {
                    await paired.resumeSavedHouseholdKeyRotation()
                }
                guard pairedLibrarySession === paired else { return }
            case .heldSuccessor, .unavailable, .none:
                break
            }
            // The session calls this at the cached-library publication point, before its control/network pass.
            // Home joins the resulting one-shot decode instead of racing separate Home/Atlas/Continue reads.
            paired.onPresentationPublished = { [weak self, weak paired] in
                guard let self, let paired, self.pairedLibrarySession === paired else { return }
                self.beginHomeOpening(for: paired)
                self.bindAddonActivityForActiveLibrary()
            }
            paired.onPlaybackSourceAuthorityWillChange = { [weak self, weak paired] in
                guard let self, let paired, self.pairedLibrarySession === paired else { return }
                self.onCommandSearchAuthorityWillChange?()
                self.newEpisodeScheduleAuthority.invalidate()
                self.nativePlayback.playbackAuthorityWillChange()
                self.retireExternalContent()
            }
            paired.onVisitorRetirementWillCommit = { [weak paired] visitorID in
                guard let paired else { return }
                try MobileVisitorPresentationStorage.retire(
                    namespaceID: paired.namespaceID, visitorID: visitorID
                )
            }
            paired.onAddonAuthorityChanged = { [weak self, weak paired] in
                guard let self, let paired, self.pairedLibrarySession === paired else { return }
                self.addonBridge.activateCacheWarmScope(self.playbackSourceAuthority)
                self.reconcileAvailabilityAddonConfiguration()
                self.bindAddonActivityForActiveLibrary()
            }
            paired.onMetadataAuthorityChanged = { [weak self, weak paired] in
                guard let self, let paired, self.pairedLibrarySession === paired else { return }
                self.retireExternalContent()
                self.addonBridge.activateCacheWarmScope(self.playbackSourceAuthority)
                self.rotateAvailabilityAuthority()
            }
            paired.onDiscoveryPolicyChanged = { [weak self, weak paired] in
                guard let self, let paired, self.pairedLibrarySession === paired else { return }
                let nextProfile = MobileFollowUpdateNotifications.profileKey(paired)
                let nextMetadata = paired.metadataAuthorityRevision
                if let previousProfile = self.followNotificationProfileKey,
                   nextProfile != previousProfile
                    || nextMetadata != self.followNotificationMetadataRevision {
                    MobileFollowUpdateNotifications.retire(profile: previousProfile)
                }
                self.followNotificationProfileKey = nextProfile
                self.followNotificationMetadataRevision = nextMetadata
                // No active authority lists nothing: the discovery surfaces are off until a profile is published.
                self.discoveryPolicy.set(paired.discoveryPolicy ?? Self.noDiscoveryPolicy)
            }
            paired.onRemotePlaybackAuthorityChanged = { [weak self, weak paired] in
                guard let self, let paired, self.pairedLibrarySession === paired else { return }
                Task { @MainActor [weak self, weak paired] in
                    guard let self, let paired, self.pairedLibrarySession === paired else { return }
                    await MobileRemoteActivityCoordinator.shared.synchronize(state: self)
                }
            }
            await paired.start()
            if let library = paired.library {
                _ = await paired.refreshDurableDownloads(from: library)
            }
            if paired.library == nil {
                homeOpeningTask?.cancel()
                homeOpeningTask = nil
                homeOpeningKey = nil
            }
            paired.setPresentationActive(presentationActive)
            switch paired.libraryKeyRotationRecovery {
            case .interruptedLegacy, .interruptedProfile:
                sessionNotice = "A library-key reset is still saved. Review it under Library Key Recovery."
            case .heldSuccessor:
                sessionNotice = "A library-key reset has an unknown outcome. Review the saved new key under Linked Devices › Security."
            case .unavailable:
                sessionNotice = "Saved library-key reset recovery is unavailable. Unlock this device and try again."
            case .none:
                break
            }
        } catch {
            // A profile/household replacement owns the shell now. Its predecessor's late constructor failure is
            // neither a visible error nor a diagnostic event for the replacement authority.
            guard !isContinuingLocally, householdSession == session, sessionState == .available else { return }
            householdOpenError = "Den couldn’t open the protected household database. Your saved keys and local-only library were left untouched."
            DenLog.shared.error(.library, "mobile household library startup failed: \(error)")
            FailureAudit.report(operation: .session, kind: .storage, errorClass: .unknown, module: .app)
        }
    }

    func openingHomeSnapshot() async -> MobileHomeOpeningSnapshot? {
        if let homeOpeningSnapshot { return homeOpeningSnapshot }
        let openingID = homeOpeningID
        guard let task = homeOpeningTask, let snapshot = await task.value, !Task.isCancelled else { return nil }
        guard openingID == homeOpeningID else { return await openingHomeSnapshot() }
        guard snapshot.key == homeOpeningKey,
              snapshot.authority.hasPrefix("household:\(pairedLibrarySession?.namespaceID ?? ""):") else { return nil }
        homeOpeningSnapshot = snapshot
        return snapshot
    }

    private func beginHomeOpening(for paired: PairedLibrarySession) {
        guard let identity = MobileHomeOpeningSnapshot.identity(session: paired) else { return }
        guard homeOpeningKey != identity.key else { return }
        homeOpeningTask?.cancel()
        homeOpeningSnapshot = nil
        homeOpeningKey = identity.key
        let openingID = UUID()
        homeOpeningID = openingID
        let opening = Task { @MainActor [weak self, weak paired] () -> MobileHomeOpeningSnapshot? in
            guard let self, let paired, self.pairedLibrarySession === paired, !Task.isCancelled else { return nil }
            return await MobileHomeOpeningSnapshot.load(session: paired)
        }
        homeOpeningTask = opening
        Task { @MainActor [weak self, weak paired] in
            guard let self, let paired, let snapshot = await opening.value,
                  self.pairedLibrarySession === paired, self.homeOpeningID == openingID,
                  snapshot.key == identity.key else { return }
            self.homeOpeningSnapshot = snapshot
        }
    }

    func rotateHouseholdKey(on expectedSession: PairedLibrarySession, ownerPIN: String?) async
        -> PairedLibrarySession.LibraryKeyRotationResult {
        await performHouseholdKeyRotation(on: expectedSession) {
            await expectedSession.rotateHouseholdKey(ownerPIN: ownerPIN)
        }
    }

    func finishHouseholdKeyRotation(on expectedSession: PairedLibrarySession, ownerPIN: String?) async
        -> PairedLibrarySession.LibraryKeyRotationResult {
        await performHouseholdKeyRotation(on: expectedSession) {
            await expectedSession.finishInterruptedHouseholdKeyRotation(ownerPIN: ownerPIN)
        }
    }

    func adoptHeldHouseholdKeyRotation(on expectedSession: PairedLibrarySession) async
        -> PairedLibrarySession.LibraryKeyRotationResult {
        await performHouseholdKeyRotation(on: expectedSession) {
            await expectedSession.adoptHeldHouseholdKeyRotation()
        }
    }

    private func performHouseholdKeyRotation(
        on expectedSession: PairedLibrarySession,
        operation: @escaping @MainActor () async -> PairedLibrarySession.LibraryKeyRotationResult
    ) async -> PairedLibrarySession.LibraryKeyRotationResult {
        guard pairedLibrarySession === expectedSession, householdSession != nil, !isContinuingLocally else {
            return .authorityLost
        }
        if let task = householdKeyRotationTask { return await task.value }
        householdKeyRotationInFlight = true
        householdKeyRotationSucceeded = false
        sessionNotice = nil
        let task = Task<PairedLibrarySession.LibraryKeyRotationResult, Never> { @MainActor [weak self, weak expectedSession] in
            guard let self, let expectedSession, self.pairedLibrarySession === expectedSession else {
                return PairedLibrarySession.LibraryKeyRotationResult.authorityLost
            }
            let result = await operation()
            await self.finishHouseholdKeyRotation(result, from: expectedSession)
            return result
        }
        householdKeyRotationTask = task
        return await task.value
    }

    private func finishHouseholdKeyRotation(
        _ result: PairedLibrarySession.LibraryKeyRotationResult,
        from expectedSession: PairedLibrarySession
    ) async {
        defer {
            householdKeyRotationTask = nil
            householdKeyRotationInFlight = false
        }
        guard pairedLibrarySession === expectedSession else { return }
        switch sessionStore.load() {
        case .session(let current) where current != householdSession:
            let prior = householdSession
            expectedSession.deactivate()
            pairedLibrarySession = nil
            householdSession = current
            sessionState = .available
            isContinuingLocally = false
            useAnonymousDiscoveryClient()
            if current.origin == .rotatedOnDevice {
                householdKeyRotationSucceeded = true
                sessionNotice = "Library key reset. Pair your other devices again and make a new recovery code."
            } else {
                sessionNotice = "Household access changed while the reset was finishing. Den opened the newer secure session."
            }
            if let prior {
                do {
                    _ = try pairedLibraryCaches.stage(namespace: PairedLibrarySession.namespaceID(for: prior))
                } catch {
                    DenLog.shared.error(.library, "rotated household but could not retire its old cache: \(error)")
                    sessionNotice = [sessionNotice, "Den couldn’t retire the old rebuildable library cache. "
                        + "Unlock this device and reopen Den before resetting the key again."]
                        .compactMap { $0 }.joined(separator: " ")
                }
            }
            await activateHousehold(current)
            return
        case .unavailable, .corrupt, .missing:
            sessionNotice = "Den could not verify secure household access after the reset. Library content stays closed and recovery state was preserved."
            return
        case .session:
            break
        }
        sessionNotice = result == .reset
            ? "The reset finished remotely, but Den could not verify a successor session. Recovery state was preserved."
            : Self.rotationNotice(result)
    }

    private func useAnonymousDiscoveryClient() {
        discoveryClient = discoveryClients.anonymous()
        // Local use has no profiles; the Atlas indexes built under a paired profile are reused here.
        discoveryPolicy.set(.unrestricted)
    }

    private static let noDiscoveryPolicy = AtlasAccessPolicy(maximumAge: 0, unknownRatings: .block)

    /// Shared by pairing and recovery; internal so the production-path ownership transition can be regression tested.
    @discardableResult
    func validateKidJournalOwner(_ session: HouseholdSession) -> Bool {
        acceptKidJournalOwner(session)
    }
}

private extension MobileAppState {
    static let retiredDiagnosticsCleanupNotice = String(localized:
        "Den couldn’t remove an old diagnostics file. Unlock this device and return to Den to retry.")

    func noteRetiredDiagnosticsCleanupFailure() {
        let notice = Self.retiredDiagnosticsCleanupNotice
        guard sessionNotice?.contains(notice) != true else { return }
        sessionNotice = [sessionNotice, notice].compactMap { $0 }.joined(separator: " ")
    }

    func clearRetiredDiagnosticsCleanupFailure() {
        guard let current = sessionNotice, current.contains(Self.retiredDiagnosticsCleanupNotice) else { return }
        let remaining = current.replacingOccurrences(of: Self.retiredDiagnosticsCleanupNotice, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        sessionNotice = remaining.isEmpty ? nil : remaining
    }

    func noteRetiredCacheCleanupFailure() {
        let notice = "Den couldn’t finish erasing a forgotten household’s on-device cache. "
            + "Unlock this device and reopen Den to retry."
        guard sessionNotice?.contains(notice) != true else { return }
        sessionNotice = [sessionNotice, notice].compactMap { $0 }.joined(separator: " ")
    }

    static func hasProtectedRotationState(in secure: any SecureStore, householdID: String?) -> Bool {
        for key in [
            SecretKey.profileKeyResetJournal,
            .libraryKeyPending,
            .libraryKeyHeld,
        ] {
            switch secure.read(key) {
            case .missing: continue
            case .value, .failed: return true
            }
        }
        switch KidProfileCreationJournalProtection.evaluate(in: secure, householdID: householdID) {
        case .none, .foreign: return false
        case .owned, .unavailable: return true
        }
    }

    @discardableResult
    func acceptKidJournalOwner(_ session: HouseholdSession) -> Bool {
        let householdID = PairedLibrarySession.namespaceID(for: session)
        switch KidProfileCreationJournalProtection.evaluate(in: secureStore, householdID: householdID) {
        case .none, .owned:
            return true
        case .foreign:
            guard sessionStore.remove() else {
                householdSession = nil
                sessionState = .unavailable
                // swiftlint:disable:next line_length
                sessionNotice = String(localized: "The new household does not own the saved Kid attempt, and Den couldn’t safely remove the new link. Unlock this device and try again.")
                joinPhase = .idle
                return false
            }
            householdSession = nil
            sessionState = .missing
            sessionNotice = String(localized: "That is not the household that owns the saved Kid attempt. Reconnect its original household.")
            joinPhase = .idle
            return false
        case .unavailable:
            let removed = sessionStore.remove()
            householdSession = nil
            sessionState = removed ? .missing : .unavailable
            sessionNotice = removed
                ? String(localized: "Den couldn’t verify which household owns the saved Kid attempt. Unlock this device and try again.")
                : String(localized: "Den couldn’t verify the saved Kid attempt or safely remove the new link. Unlock this device and try again.")
            joinPhase = .idle
            return false
        }
    }

    static func rotationNotice(_ result: PairedLibrarySession.LibraryKeyRotationResult) -> String? {
        switch result {
        case .reset:
            return "Library key reset. Pair your other devices again and make a new recovery code."
        case .cancelled:
            return "The reset was safely released before it moved your library."
        case .incorrectPIN:
            return "That Owner PIN is incorrect."
        case .recoveryRequired:
            return "The reset did not finish. Its new key is saved on this device; try Finish Interrupted Reset."
        case .heldSuccessor:
            return "The reset outcome is unknown. The new key is saved; review it before choosing Use New Key."
        case .anotherDeviceMustFinish:
            return "Another device passed the retirement point and must finish this reset."
        case .authorityLost:
            return "The household or Owner authority changed. Nothing was overwritten."
        case .unavailable:
            return "Den couldn’t finish the reset. Saved recovery state was left untouched."
        case .busy:
            return "Another household operation is still finishing."
        case .kidCreationPending:
            return String(localized: "Finish the saved Kid creation before resetting the household key.")
        }
    }

    private static func libraryDirectory() throws -> URL {
        let manager = FileManager.default
        let applicationSupport = try manager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = applicationSupport.appendingPathComponent("Library", isDirectory: true)
        try manager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        try manager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: directory.path
        )

        // This is the viewer's separate local-only library, not the household cache opened by pairing or recovery.
        // Keep it eligible for encrypted device backups; adopting household access never deletes or merges it.
        var backupValues = URLResourceValues()
        backupValues.isExcludedFromBackup = false
        var mutableDirectory = directory
        try mutableDirectory.setResourceValues(backupValues)
        return directory
    }

    /// Platform seam: the reusable paired runtime receives an already protected directory. iOS owns the
    /// Application Support location and file-protection class; the shared runtime owns its contents.
    private func pairedLibraryDirectory(for session: HouseholdSession) throws -> URL {
        let manager = FileManager.default
        let directory = try pairedLibraryCaches.activeDirectory(
            namespace: PairedLibrarySession.namespaceID(for: session)
        )
        try manager.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        try manager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path
        )
        var backupValues = URLResourceValues()
        backupValues.isExcludedFromBackup = true
        var mutableDirectory = directory
        try mutableDirectory.setResourceValues(backupValues)
        return directory
    }

    /// A corrupt secure item cannot reveal its library id. Explicitly removing that item therefore also removes
    /// every rebuildable household cache owned by this app; the separate local-only library is outside this folder.
    private static func removeAllPairedLibraryCaches() -> Bool {
        do {
            let manager = FileManager.default
            let support = try manager.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
            )
            let households = support.appendingPathComponent("Households", isDirectory: true)
            if manager.fileExists(atPath: households.path) { try manager.removeItem(at: households) }
            return true
        } catch {
            DenLog.shared.error(.library, "removed corrupt session but could not remove household caches: \(error)")
            return false
        }
    }

    /// Repair restored or migrated children as well as setting the directory default for newly-created sidecars.
    private static func protectPairedLibraryFiles(in directory: URL) throws {
        let manager = FileManager.default
        let children = try manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )
        for child in children {
            try manager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: child.path
            )
        }
    }

    /// The shared runtime calls this before opening profile SQLite stores and again after their files exist. Keep
    /// the platform policy here: profile caches are protected until first unlock and are rebuildable from den-edge.
    private static func preparePairedProfileDirectory(
        _ directory: URL, householdDirectory: URL
    ) throws {
        let expectedParent = householdDirectory
            .appendingPathComponent("Profiles", isDirectory: true)
            .standardizedFileURL
        guard directory.deletingLastPathComponent().standardizedFileURL == expectedParent else {
            throw CocoaError(.fileWriteInvalidFileName)
        }

        let manager = FileManager.default
        let protection = FileProtectionType.completeUntilFirstUserAuthentication
        try manager.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: protection]
        )
        try manager.setAttributes([.protectionKey: protection], ofItemAtPath: directory.path)
        var backupValues = URLResourceValues()
        backupValues.isExcludedFromBackup = true
        var mutableDirectory = directory
        try mutableDirectory.setResourceValues(backupValues)

        let children = try manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )
        for child in children {
            try manager.setAttributes([.protectionKey: protection], ofItemAtPath: child.path)
            var mutableChild = child
            try mutableChild.setResourceValues(backupValues)
        }
    }
    static func joinFailureMessage(_ outcome: HouseholdJoiner.Outcome) -> String {
        switch outcome {
        case .mistyped: "Enter the whole 12-character code shown by your TV."
        case .expired: "That code expired or doesn’t exist. Get a new code on the TV."
        case .claimed: "Another device already used that code. Get a new one on the TV."
        case .throttled: "Too many tries. Wait a few minutes, then try again."
        case .refused: "The code didn’t match, or the TV didn’t allow this device."
        case .storageUnavailable:
            "The secure session couldn’t be saved. Nothing changed; unlock your device and try again."
        case .joined, .sessionAlreadyPresent, .sessionUnavailable, .sessionCorrupt:
            "The secure session changed. Nothing was replaced."
        }
    }
}
