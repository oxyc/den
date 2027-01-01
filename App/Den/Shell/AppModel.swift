import DenKit
import DenLibraryClient
import Foundation
import Observation
import Synchronization
// swiftlint:disable file_length

/// Deterministic edges for exercising the production profile-activation waterfall without reaching den-edge or
/// the app container. AppModel still owns the task, authority, ProfileLibrarySessions and visible recovery state.
struct AppModelProfileActivationTesting {
    let defaults: UserDefaults
    let visitorRoot: URL
    let persistentRoot: URL
    let householdSync: LibraryLogSync
    /// Every directory read the activation's sessions make: the saved one, after the first sync, and each later pull.
    let snapshot: @MainActor () async -> ProfileDirectorySnapshot
    let beforePersistentSelection: @MainActor () async -> Void
    let openFault: PersistentProfileStorage.OpenFault?
    let breadcrumbElapsed: @MainActor (ContinuousClock.Instant) -> Int
    let breadcrumbReport: @MainActor (ProfileActivationBreadcrumbs.Event) -> Void
}

/// Root app state (MainActor, `@Observable`, plain MV — not TCA per the locked stack).
/// Wires the discovery service: the real `TMDBClient` in production, `MockDiscovery`
/// under `--uitesting`.
@MainActor
@Observable
// swiftlint:disable:next type_body_length
final class AppModel {
    /// The one app graph, built once: `@State private var model = AppModel()` evaluates its initial value on
    /// every view-struct init and discards all but the first, and each discarded graph kept its stores, its
    /// addons and an unremovable UserDefaults observer alive — ≈113 MB every ~80 s, until jetsam.
    static let shared = AppModel()

    private(set) var discovery: any Discovery
    /// Where the active dataset addon lives — the origins for `/embed`, `/recommend` and the `/index/…`
    /// questions. The off-actor search closures capture it directly.
    @ObservationIgnored let featureIndex = FeatureIndexHolder()
    /// The active profile's content policy as den-atlas takes it. Every atlas client is built with this scope and
    /// reads it per request, so a profile switch reaches the very next request; it is updated with the active
    /// profile (`publishAtlasPolicy`), never by a screen.
    @ObservationIgnored let atlasPolicy = AtlasPolicyScope(region: { UserPreferences.effectiveWatchRegion() })
    /// One installation identity seam for every title, episode, log, download and device writer.
    @ObservationIgnored let deviceIdentity: LibraryDeviceIdentityProvider

    // The four below are what `AppModel+Corpus.swift` publishes, so they are settable across the file
    // boundary. Nothing else assigns them — go through `useAtlas` / `ensureLabels`.

    /// The corpus, over HTTP — the browse rows, the taxonomy and a title's labels, asked of the service that
    /// built them. nil until a dataset addon answering index queries is known; then every question it
    /// answers is the whole corpus rather than the subset a device could sync.
    var atlas: AtlasIndex?
    /// Direct-title decisions retain the dataset provider they asked. A late answer from a provider that has
    /// since been withdrawn or replaced must not authorize work under the replacement.
    @ObservationIgnored var atlasRevision: UInt64 = 0
    /// The choice of a dataset provider while it is being made (`settledAtlas`); nil once it has been.
    @ObservationIgnored var datasetSelection: Task<Void, Never>?

    /// The subgenre and mood vocabularies the browse catalogue is built from. Read SYNCHRONOUSLY while a
    /// screen composes its rows, so it is fetched once at launch and held here; empty until it arrives, and
    /// empty for good if atlas cannot be reached — which means no label rows, not an empty row per label.
    var indexTaxonomy: (subgenres: [String], moods: [String]) = ([], [])

    /// Everything `AtlasIndex` has been asked about so far. The synchronous readers — a poster's genre check
    /// runs during layout — read this; a title not in it falls to the IDF heuristic.
    var indexLabels: [MediaIdentifier: IndexRecord] = [:]

    /// Bumped when a new TMDB key is applied (UX-03), so discovery-backed screens reload in place
    /// without an app restart.
    private(set) var discoveryReloads = 0
    /// Set when another device changed one of this TV's keys through the library log.
    var credentialNotice: String?
    /// The shared library's format, for Settings › About and the standing notice when this TV can't use it.
    var libraryFormat = LibraryFormatStatus()
    /// "Library updated to v4", on the TV that made the switch.
    var libraryNotice: String?
    /// Rebuilds discovery from the current keychain key (production only; nil under test).
    @ObservationIgnored private var rebuildDiscovery: (() -> any Discovery)?
    let sources: any SourcesProviding
    let subtitles: any SubtitleProviding
    let addonStore: AddonStore
    /// Moves on every change to the add-on set, so a source lookup made under the old set is cancelled and
    /// never publishes over the new one.
    private(set) var addonRevision = 0
    /// Caches each addon's manifest so Den routes by declared `resources` (Stremio model) — a catalog-only
    /// addon isn't queried for streams, etc. Shared by the source/subtitle/catalog providers.
    let addonRegistry: AddonRegistry
    /// Provider-neutral Hearth read-resources catalogs alongside TMDB discovery.
    let addonReadCatalogs = AddonReadCatalogStore()
    /// Durable opt-in addon activity consent cache and offline FIFO uploader (`activity-events-v1`).
    let addonActivity: AddonActivityService
    @ObservationIgnored var isNetworkOnline = true
    let trailers: any TrailerProviding
    let availability: StreamAvailability
    let deadStreams: DeadStreamStore
    let unavailableTitles: UnavailableTitlesStore
    /// Uncached resilient client for dynamic fetches (LLM calls).
    let http: any HTTPClient
    /// Cached client (7d) for subtitle list queries + SRT downloads — both are static.
    let subtitleHTTP: any HTTPClient
    /// Every add-on client the app builds: the transport each purpose goes over, and the active profile's policy
    /// (`atlasPolicy`) on the purposes that carry it.
    let addonClients: AddonClientFactory
    let titleMetadata: TitleMetadataCacheClient
    /// den-atlas's episode release dates (`GET /airing/tv/{id}`), through a disk cache that honours atlas's
    /// `max-age` and ETag. Discovery's episode lists, the new-episode pass and Home's airing rows all ask this one.
    @ObservationIgnored let airing: AiringClient
    /// The active profile's new episodes (`NewEpisodeMonitor`), most recently found first.
    var newEpisodes: [NewEpisode] = [] {
        didSet { syncNewEpisodeCells() }
    }
    /// Per-series cells for `newEpisode(_:)` so `PosterCard` observes only its own series instead of the whole array.
    @ObservationIgnored private var newEpisodesByID: [MediaIdentifier: NewEpisode] = [:]
    @ObservationIgnored private var newEpisodeCells: [MediaIdentifier: ProjectedCell<NewEpisode?>] = [:]

    func newEpisodeCell(_ id: MediaIdentifier) -> NewEpisode? {
        if let cell = newEpisodeCells[id] { return cell.value }
        let cell = ProjectedCell(newEpisodesByID[id])
        newEpisodeCells[id] = cell
        return cell.value
    }

    private func syncNewEpisodeCells() {
        let next = Dictionary(newEpisodes.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        guard next != newEpisodesByID else { return }
        let keys = Set(newEpisodesByID.keys).union(next.keys)
        newEpisodesByID = next
        for id in keys where newEpisodeCells[id]?.value != next[id] {
            newEpisodeCells[id]?.value = next[id]
        }
    }
    /// den-atlas's answers for the active profile's followed series (`NewEpisodePolicy.decide`), as the last
    /// new-episode pass read them: Home's Coming up row.
    var followedAiring: [TMDBID: SeriesAiring] = [:]
    /// Home's "From Titles You Follow" row (follows-v1), shared with the title page and the player that mark it read.
    @ObservationIgnored let followUpdates = FollowUpdatesModel()
    /// Home, player and Coming Up triggers share one complete pass and one retained monitor per durable viewer.
    @ObservationIgnored let newEpisodeTriggers = NewEpisodeTriggerCoordinator()
    @ObservationIgnored var newEpisodeMonitors: [String: NewEpisodeMonitor] = [:]
    @ObservationIgnored let newEpisodeMonitorSuiteName: String?
    @ObservationIgnored let newEpisodeMonitorDidWrite: @Sendable () -> Void
    @ObservationIgnored let persistsAiringScheduleCache: Bool
    @ObservationIgnored var cachedAiringSchedules: [TMDBID: SeriesAiring]?
    @ObservationIgnored let newEpisodeTopShelf: TopShelfSnapshotStore
    @ObservationIgnored let newEpisodeTopShelfBeforeCommit: @Sendable () async -> Void
    /// The stable household root and its current profile session.
    private(set) var household: HouseholdModel
    var activeProfile: ProfileSession { household.activeProfile }
    var discoveryRecords: [LibraryRecord] { activeProfile.discoveryRecords }
    /// Constructed only after the signed remote config explicitly enables profiles, or the household log shows it
    /// was split into profiles. Until then the existing Owner graph is untouched, including on a config fetch failure.
    private(set) var profileCoordinator: ProfileCoordinator?
    /// Retains the household control-plane sync separately from the selected persistent activity session.
    private(set) var profileLibrarySessions: ProfileLibrarySessions?
    /// Monotonic process-local evidence for every active-profile replacement. Kid-policy reconciliation may cross
    /// exactly its own one replacement; an unrelated Kid -> Owner -> Kid ABA crosses two and cannot borrow it.
    @ObservationIgnored var kidPolicyProfileBoundary: UInt64 = 0
    @ObservationIgnored var activeKidPolicyOperation: KidPolicyOperationAuthority?
    /// A previously profile-aware device does not expose Owner while the remote gate is still resolving.
    private(set) var profileActivationPending: Bool
    /// The persistent-session bootstrap is reading the household: a second trigger waits for it.
    var profileActivationRunning = false
    /// Live, bounded launch evidence has its own authority so cancellation or a replacement cannot report success.
    @ObservationIgnored private let profileActivationBreadcrumbs: ProfileActivationBreadcrumbs
    @ObservationIgnored private var profileActivationTask: Task<Void, Never>?
    @ObservationIgnored private let profileActivationTesting: AppModelProfileActivationTesting?
    @ObservationIgnored private var profileActivationHouseholdAware = false
    var library: LibraryModel { activeProfile.library }
    /// Keeps the active profile's library in step with den-edge's record log (Den Web P2).
    var librarySync: LibraryLogSync? { activeProfile.librarySync }
    /// When Den last came to the foreground (or launched): a play an assistant made before it is stale, however recent,
    /// because the TV may have slept in between (den-spec assistant-v1 §16).
    @ObservationIgnored var awakeSince = Date()
    let serverStore: ServerStore
    /// IMDb/RT/Metacritic (OMDb) inline ratings for the detail page (M1-03). Rebuilt in place when the
    /// OMDb key changes (BYO key added in Settings), so ratings light up without a relaunch.
    private(set) var ratings: any RatingsProviding
    /// doesthedogdie.com content warnings for the detail page (CW-01, BYO key). Rebuilt in place when the
    /// key changes, so warnings light up without a relaunch.
    private(set) var contentWarnings: any ContentWarningsProviding
    /// Recommendation pipeline for the "You Might Also Like" Home row (M4-06).
    let reco: RecoPipeline
    /// SIMKL connection + watched-history sync (TRACK-01).
    let simklAccount: SimklAccount
    /// The one facade for watch-trackers (TRACK-01) — scrobble/mark fan out to every connected tracker.
    /// Each tracker self-gates on its own live token, so it connects at runtime.
    var watchSync: WatchSync { activeProfile.watchSync }
    /// Durable local→tracker write queue (TRACK-01 P3) — user actions enqueue here; a failed push is
    /// retained and retried on the next drain (launch/foreground) rather than lost.
    var pushOutbox: PushOutbox { activeProfile.pushOutbox }
    /// Remote config (kill-switches + min-version gate), fetched on launch (CC-09).
    let config: ConfigModel
    /// PIN-gated maturity ceiling (CC-12).
    let parentalControls: ParentalControls
    /// Per-episode resume progress (the library is series-keyed).
    var episodeProgress: EpisodeProgressStore { activeProfile.episodeProgress }
    /// Watched history and Continue Watching, projected off the main thread (`WatchedProjection`).
    var watchedProjection: WatchedProjection { activeProfile.watchedProjection }
    /// Releases the user asked the debrid to fetch, and how far each has got — so a download survives
    /// leaving the screen, and a refused one can say so instead of looking like a healthy start.
    let downloads: DownloadQueue
    /// One authority for every credential-backed dependency in this graph; hosted tests receive memory only.
    @ObservationIgnored let secureStore: any SecureStore
    /// The queue is still Owner-scoped. This single gate keeps restricted profiles from reading its titles,
    /// receiving its announcements, or sending mutations through its Owner-bound sync callbacks.
    var canManageDownloads: Bool { activeProfile.capabilities.managesDownloads }
    /// Household-owned settings retain the legacy namespace. The active profile supplies personal preferences;
    /// restricted profiles never receive this object, so their edits cannot mutate Owner settings.
    let ownerPreferences: UserPreferences   // assigned in `init`: `--uitesting` needs isolated defaults
    var preferences: UserPreferences { activeProfile.preferences }
    /// The region's streaming-service directory (SVC-1) — fetched, cached per region, empty until it loads.
    let serviceCatalog = ServiceCatalogStore()
    let images = TMDBImage()
    /// Continues the featured billboard's trailer at its timestamp when you open the title (one-shot).
    let trailerHandoff = TrailerHandoff()
    /// Last-shown featured-billboard slide per surface (home/movies/series), so returning from a detail
    /// lands on the same slide instead of resetting to the first when the view re-initializes.
    var featuredSlide: [String: Int] {
        get { activeProfile.featuredSlide }
        set { activeProfile.featuredSlide = newValue }
    }
    /// The billboard's recommended set per surface, cached so a return from a detail reuses the SAME titles
    /// (the view re-runs its load on reappear; without this it re-fetches a different set and the restored
    /// slide points at a different movie). Reset on a discovery reload (new key) / next launch.
    var featuredItems: [String: [MediaItem]] {
        get { activeProfile.featuredItems }
        set { activeProfile.featuredItems = newValue }
    }
    /// The billboard's trailer players per surface (the slide on screen and its two neighbours), held here rather
    /// than in the view so the current slide's trailer survives a detail round-trip and RESUMES where it was
    /// instead of rebuilding (which flashes the cover).
    var featuredTrailers: [String: FeaturedTrailers] {
        get { activeProfile.featuredTrailers }
        set { activeProfile.featuredTrailers = newValue }
    }
    /// Where the active dataset addon answers billboards (`FeaturedRanking`), published once its descriptor
    /// has been read; nil before that, or when it answers no index queries.
    var recommendBase: URL?
    /// Billboard surfaces atlas has been asked to rank this session: a return to one keeps the slides it shows.
    var featuredRanked: Set<String> {
        get { activeProfile.featuredRanked }
        set { activeProfile.featuredRanked = newValue }
    }
    private(set) var hasTMDBKey: Bool
    /// Whether an OMDb key is set — gates the IMDb/RT/Metacritic rating-source toggles (they're
    /// greyed out without one) and whether the OMDb ratings provider is live. Defaults false and is
    /// hydrated post-launch (`hydrateOptionalKeys`) off the synchronous, iCloud-Keychain-reading init path.
    private(set) var hasOMDbKey = false
    @ObservationIgnored private var rebuildRatings: (() -> any RatingsProviding)?
    /// Whether a doesthedogdie key is set — gates the Content-Warnings settings + the Detail section.
    /// Defaults false; hydrated post-launch like `hasOMDbKey`.
    private(set) var hasDoesTheDogDieKey = false
    @ObservationIgnored private var rebuildContentWarnings: (() -> any ContentWarningsProviding)?

    /// Apply a newly-saved TMDB key without an app restart (UX-03): rebuild discovery from the
    /// keychain and bump the reload token so Home/Browse recreate against it.
    func reloadDiscovery() {
        if let rebuildDiscovery {
            discovery = rebuildDiscovery()
            hasTMDBKey = !AppSecrets.tmdbAPIKey.isEmpty
            let displayResolver = discovery   // keep library display-hydration on the current key
            library.resolveDisplay = { await displayResolver.mediaItem(for: $0) }
            episodeProgress.resolveDisplay = { await displayResolver.mediaItem(for: $0) }
            episodeProgress.resolveShape = { try? await displayResolver.detail($0).detail }
        }
        discoveryReloads += 1
    }

    /// Apply a newly-saved OMDb key without a restart: rebuild the ratings provider, so the next detail page can
    /// have den-edge look up the IMDb/RT/Metacritic of a title nobody has opened yet.
    func reloadRatings() {
        if let rebuildRatings { ratings = rebuildRatings() }
        hasOMDbKey = !AppSecrets.omdbAPIKey.isEmpty
    }

    /// Apply a newly-saved doesthedogdie key without a restart: rebuild the content-warnings provider, so the next
    /// detail page can have den-edge look up a title nobody has opened yet.
    func reloadContentWarnings() {
        if let rebuildContentWarnings { contentWarnings = rebuildContentWarnings() }
        hasDoesTheDogDieKey = !AppSecrets.doesTheDogDieKey.isEmpty
    }

    /// Resolve whether the BYO keys (TMDB, OMDb, DoesTheDogDie) are set OFF the synchronous launch path. The Keychain
    /// is iCloud-synchronizable, so a cold read can stall, and these flags only gate Settings and detail-screen
    /// features (ratings toggles, the warnings section) — not the first frame — so they hydrate a beat after launch.
    /// Called once from RootView's launch task.
    func hydrateOptionalKeys() async {
        guard rebuildDiscovery != nil else { return }
        hasTMDBKey = await Task.detached(priority: .userInitiated) { !AppSecrets.tmdbAPIKey.isEmpty }.value
        let hasOMDb = await Task.detached(priority: .utility) { !AppSecrets.omdbAPIKey.isEmpty }.value
        let hasDDD = await Task.detached(priority: .utility) { !AppSecrets.doesTheDogDieKey.isEmpty }.value
        hasOMDbKey = hasOMDb
        hasDoesTheDogDieKey = hasDDD
    }

    /// Resolved OMDb ratings keyed by title, filled as detail pages fetch them — lets a poster card show
    /// its IMDb score (not just TMDB) once we've looked it up. Not observed as a whole: a card reads its own
    /// title through `ratings(for:)`, so a detail open redraws the one badge whose rating landed.
    @ObservationIgnored private var ratingsCache: [MediaIdentifier: Ratings] = [:]
    /// The cells `ratings(for:)` hands out, one per title asked about, kept current with `ratingsCache`.
    @ObservationIgnored private var ratingCells: [MediaIdentifier: ProjectedCell<Ratings?>] = [:]

    /// A title's cached ratings, observed for this title alone.
    func ratings(for id: MediaIdentifier) -> Ratings? {
        if let cell = ratingCells[id] { return cell.value }
        let cell = ProjectedCell(ratingsCache[id])
        ratingCells[id] = cell
        return cell.value
    }

    func cacheRatings(_ ratings: Ratings, for id: MediaIdentifier) {
        ratingsCache[id] = ratings
        if let cell = ratingCells[id], cell.value != ratings { cell.value = ratings }
    }

    // The initialiser assigns `let` stored properties, so its branches cannot be lifted into helper
    // methods without turning every dependency into a `var`. Length and branch count are the cost of
    // that; the UI-testing half is the bulk of both.
    // swiftlint:disable:next function_body_length cyclomatic_complexity
    init(environment: AppEnvironment = .current,
         testingTransport: (any HTTPClient)? = nil,
         newEpisodeTesting: AppModelNewEpisodeTesting? = nil,
         profileActivationTesting: AppModelProfileActivationTesting? = nil) {
        // Runs on the main thread before the first frame, so each step's share of launch is logged.
        var laps = Perf.Laps("launch: app model init")
        profileCoordinator = nil
        profileLibrarySessions = nil
        self.profileActivationTesting = profileActivationTesting
        if let profileActivationTesting {
            profileActivationBreadcrumbs = ProfileActivationBreadcrumbs(
                elapsed: profileActivationTesting.breadcrumbElapsed,
                report: profileActivationTesting.breadcrumbReport
            )
        } else {
            profileActivationBreadcrumbs = ProfileActivationBreadcrumbs()
        }
        newEpisodeMonitorSuiteName = newEpisodeTesting?.monitorSuiteName
        persistsAiringScheduleCache = !environment.isTestRun && newEpisodeTesting == nil
        if let injected = newEpisodeTesting?.monitorDidWrite {
            newEpisodeMonitorDidWrite = injected
        } else {
            newEpisodeMonitorDidWrite = { }
        }
        newEpisodeTopShelf = newEpisodeTesting?.topShelf ?? .shared
        if let injected = newEpisodeTesting?.topShelfBeforeCommit {
            newEpisodeTopShelfBeforeCommit = injected
        } else {
            newEpisodeTopShelfBeforeCommit = { }
        }
        let installationDefaults = environment.defaultsSuite
        deviceIdentity = { LibraryDeviceIdentity.resolution(in: installationDefaults) }
        let profileSelection = ProfileSelectionStore(defaults: profileActivationTesting?.defaults ?? environment.defaultsSuite)
        let visitorRoot = profileActivationTesting?.visitorRoot ?? Self.visitorStorageRoot(for: environment)
        if environment.resetsProfiles {
            profileSelection.resetForUITesting()
            if environment.seedsActiveKidProfile { profileSelection.saveKid() }
            VisitorProfileStorage.removeAllVisits(root: visitorRoot)
#if DEBUG
            if let kidRoot = Self.previewKidStorageRoot(for: environment) {
                try? FileManager.default.removeItem(at: kidRoot)
            }
#endif
        }
        profileActivationPending = profileSelection.requiresConfigResolution
            || VisitorProfileStorage.hasPersistedVisits(root: visitorRoot)
        if environment.isTestRun {
            // Isolated stores under test, so `make verify` runs never wipe the REAL app's
            // persisted unavailable/dead-stream caches on the shared simulator.
            let testDefaults = environment.defaultsSuite
            let testSecure = InMemorySecureStore()
            secureStore = testSecure
            ownerPreferences = UserPreferences(defaults: testDefaults)
            unavailableTitles = UnavailableTitlesStore(defaults: testDefaults)
            deadStreams = DeadStreamStore(defaults: testDefaults)
            unavailableTitles.clearAll()   // deterministic: no persisted hides across test runs
            discovery = PolicyGatedDiscovery(base: Self.mockDiscovery(for: environment.mockMode), policy: atlasPolicy)
            subtitles = EmptySubtitlesProvider()
            http = ResilientHTTPClient(
                wrapping: testingTransport ?? TestRunHTTPClient(), policy: .default
            )
            addonActivity = AddonActivityService(http: http, product: .appleTV, defaults: nil)
            subtitleHTTP = http
            // Atlas's index, embedding and ranking keep their own clients under test as they always have.
            var testTransports = AddonClientFactory.Transports(http)
            testTransports.index = Self.embedHTTP
            testTransports.embed = Self.embedHTTP
            testTransports.ranking = Self.rankingHTTP
            let clients = AddonClientFactory(testTransports, policy: atlasPolicy)
            addonClients = clients
            titleMetadata = TitleMetadataCacheClient(httpClient: http, baseURL: DenEdge.baseURL())
            // Isolated like the stores above — from `.standard`, prefs/addons set while using the app
            // manually leak in and quietly empty or replace the mock rows.
            let store = AddonStore(defaults: testDefaults)
            addonStore = store
            addonRegistry = AddonRegistry(clients: clients)
            let streamProfile = ActiveStreamProfile(identity: .existingOwner, preferences: ownerPreferences)
            let streamResolver = StreamResolver(
                inner: newEpisodeTesting?.sources ?? Self.mockSources(for: environment),
                resolutionAuthority: { await streamProfile.authority },
                sourceAuthority: {
                    await streamProfile.availabilityAuthority(addons: store.manifestURLs)
                }
            )
            streamProfile.onRetirement { retirement in Task { await streamResolver.retire(retirement) } }
            sources = streamResolver
            airing = newEpisodeTesting?.airing
                ?? AiringClient(clients: clients, provider: { [state = featureIndex] in state.airingProvider() })
            trailers = MockTrailerProvider()
            // Emptied on every launch so availability is deterministic across test runs. One directory, not one per
            // launch: a fresh name each time left a directory behind on every launch, for good.
            let availabilityCache: DiskCacheStore
            if let injected = newEpisodeTesting?.availabilityCache {
                availabilityCache = injected
            } else {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("den-avail-uitest")
                try? FileManager.default.removeItem(at: directory)
                availabilityCache = DiskCacheStore(directory: directory)
            }
            let streamAvailability = StreamAvailability(sources: sources, cache: availabilityCache, authority: {
                streamProfile.availabilityAuthority(addons: store.manifestURLs)
            })
            availability = streamAvailability
            // Empty/error modes get an empty library too, so the Home empty-state test sees a
            // truly empty Home (Continue Watching/reco come from the library, not discovery).
            let librarySeed = environment.mockMode == .normal ? Self.uiTestingLibrarySeed : []
            let library = LibraryModel(store: InMemoryLibraryStore(librarySeed), deviceIdentity: deviceIdentity)
            serverStore = ServerStore(defaults: testDefaults, secure: testSecure)
            ratings = MockRatings()
            contentWarnings = MockContentWarnings()
            reco = RecoPipeline([MockRecoProvider()], isPermitted: { [scope = atlasPolicy] in !scope.current.failsClosed })
            simklAccount = SimklAccount(client: SimklClient(httpClient: http, clientID: ""),
                                        secure: testSecure)
            let watchSync = WatchSync([])   // no trackers in the UI-test/preview shell
            let pushOutbox = PushOutbox(sync: watchSync, requireJournal: true)   // in-memory, no persistence in the shell
            config = Self.uiTestingConfig()
            parentalControls = ParentalControls(secure: testSecure, defaults: testDefaults)
            // Emptied on every launch so episode progress starts empty and is seeded deterministically below. One
            // suite, not one per launch: a fresh name each time left a preferences file behind on every launch, and
            // a simulator that had collected tens of thousands of them took ~10 s longer to stop and start the app.
            let episodeSuite = "\(AppEnvironment.uiTestSuiteName).episodes"
            let episodeDefaults = UserDefaults(suiteName: episodeSuite) ?? testDefaults
            episodeDefaults.removePersistentDomain(forName: episodeSuite)
            let episodeProgress = EpisodeProgressStore(defaults: episodeDefaults, deviceIdentity: deviceIdentity)
            downloads = DownloadQueue()
            Self.seedUITestingEpisodeProgress(episodeProgress, mode: environment.mockMode)
            if ProcessInfo.processInfo.arguments.contains("--parental-pin") { parentalControls.setPIN("1234") }
            // Deterministic Hide-Watched state per launch (the pref persists in standard defaults).
            ownerPreferences.setHideWatched(ProcessInfo.processInfo.arguments.contains("--hide-watched"))
            let householdModel = HouseholdModel(activeProfile: ProfileSession(
                identity: .existingOwner,
                store: ExistingProfileStore(library: library, episodeProgress: episodeProgress,
                                            watchSync: watchSync, pushOutbox: pushOutbox),
                preferences: ownerPreferences,
                ownerPolicy: parentalControls))
            household = householdModel
            householdModel.observeProfileActivation { [weak streamAvailability] profile in
                streamProfile.activate(profile)
                streamAvailability?.rotateAuthority()
            }
            householdModel.observeProfilePurge { streamProfile.purge($0) }
            if let mode = environment.studioMockMode {
                atlas = AtlasIndex(
                    httpClient: MockStudioAtlasHTTP(mode: mode),
                    baseURL: URL(string: "https://mock-atlas.test")!
                )
            } else if environment.mocksKidsHome {
                atlas = AtlasIndex(httpClient: MockKidsAtlasHTTP(), baseURL: URL(string: "https://mock-atlas.test")!,
                                   policy: atlasPolicy)
            }
            hasTMDBKey = true
            hasOMDbKey = true   // MockRatings returns full ratings under test
            hasDoesTheDogDieKey = true   // MockContentWarnings returns warnings under test
        } else {
            secureStore = AppSecrets.secureStore
            ownerPreferences = UserPreferences()
            unavailableTitles = UnavailableTitlesStore()   // real, persistent (.standard)
            deadStreams = .standard
            // Read off the main thread with the optional keys (`hydrateOptionalKeys`): a Keychain read on this
            // pre-first-frame path. Every client reads the key itself, per request.
            hasTMDBKey = false
            // Production network goes through the resilience seam (CC-05): timeouts,
            // retry+backoff+jitter, circuit breaker.
            let resilient = ResilientHTTPClient(wrapping: Self.transport, policy: .default)
            http = resilient
            addonActivity = AddonActivityService(http: resilient, product: .appleTV)
            // TMDB is public + slow-moving → a persistent 30-day disk cache so each section/page is
            // fetched once and served from disk across launches (we don't hammer/ban the API). Addons
            // stay on the uncached `http` (stream/RD URLs are dynamic).
            // Cap concurrent TMDB requests below the cache (cache hits aren't throttled): the browse/home
            // screens fan out a request per genre row + several detail fetches. An unbounded burst trips
            // TMDB's 429 throttling and the shared circuit breaker then fails every follow-up. Also SPACE
            // starts (~40 ms ≈ 25 req/s) so a burst of fast cache-miss requests can't exceed the rate limit —
            // concurrency alone doesn't bound rate. Only TMDB itself is spaced: den-edge's `/tmdb/3`, asked first,
            // answers from its cache and paces its own calls to TMDB.
            let throttled = ThrottledHTTPClient(
                wrapping: resilient, maxConcurrent: AppleNetworkPolicy.denServiceConcurrentRequests,
                minInterval: .milliseconds(40),
                                                unpaced: { OriginRoutes.shared.isDenService($0) })
            // Addons get their OWN client — separate breaker pool and pacing from TMDB's. The capability
            // fan-outs (sources/subtitles/catalog/search) all use it; see `addonHTTPClient` for why.
            let resilientAddon = Self.addonHTTPClient()
            // TMDB: `tmdbCacheTTL` is the FALLBACK for endpoints TMDB doesn't send `max-age` on; when it
            // does, the response header wins (and its ETag makes revalidation a cheap 304).
            let cachedHTTP = CachingHTTPClient(wrapping: throttled, store: .persistent(named: "den-tmdb-cache"),
                                               ttl: Self.tmdbCacheTTL)
            // Region for TMDB release windows, certifications and service availability. Read LIVE per request
            // from defaults so Settings applies immediately; falls back to the device region without a prompt.
            let region: @Sendable () -> String? = { UserPreferences.effectiveWatchRegion() }
            let language: @Sendable () -> InterfaceLanguage = { UserPreferences.effectiveInterfaceLanguage() }
            // Read the key live so a runtime key reaches every provider (previously only `discovery` rebuilt).
            let titleMetadata = TitleMetadataCacheClient(httpClient: cachedHTTP, baseURL: DenEdge.baseURL(), member: { RouteResolver.libraryKeys() })
            self.titleMetadata = titleMetadata
            let tmdb = TMDBClient.app(httpClient: cachedHTTP, apiKey: { AppSecrets.tmdbAPIKey }, watchRegion: region,
                                      language: language,
                                      edge: Self.tmdbEdge, member: { RouteResolver.libraryKeys() },
                                      metadataCache: titleMetadata)
            let policy = atlasPolicy
            // Den ships ZERO addons; the store is empty until the user adds one. Sources fan out to
            // whatever the user has configured.
            let store = AddonStore(secure: AppSecrets.secureStore)
            addonStore = store
            // Subtitle lists + SRT files are static → cache them (7d).
            let subtitleHTTP = CachingHTTPClient(wrapping: resilientAddon,
                                                 store: .persistent(named: "den-subtitle-cache"), ttl: .days(7))
            self.subtitleHTTP = subtitleHTTP
            let clients = Self.makeAddonClients(resilient: resilient, addon: resilientAddon,
                                                subtitles: subtitleHTTP, policy: policy)
            addonClients = clients
            let registry = AddonRegistry(clients: clients)
            addonRegistry = registry
            Task { await registry.warm(store.manifestURLs) }
            // Search's lanes, as both apps build them (`TitleSearchEngine.lanes`): atlas's, asked through the dataset
            // addon known at query time (none yet → TMDB only), and the catalog addons' own search.
            let lanes = TitleSearchEngine.lanes(
                client: tmdb,
                atlas: { [state = featureIndex] in
                    state.indexBase().map { AtlasIndex(client: clients.searchIndex(base: $0)) }
                },
                catalogSearch: { [store, registry, titleMetadata] query in
                    await CatalogAddonSearch.search(query, manifests: await store.manifestURLs, registry: registry,
                                                    clients: clients, metadataCache: titleMetadata)
                })
            let semanticSearch = lanes.semanticSearch, similarTitles = lanes.similarTitles
            let addonSearch = lanes.addonSearch, facetFilter = lanes.facetFilter
            let atlasQuery = lanes.atlasQuery, atlasTitleSearch = lanes.atlasTitleSearch
            let airing = AiringClient(clients: clients, provider: { [state = featureIndex] in state.airingProvider() })
            self.airing = airing
            let initialDiscovery = TMDBDiscovery(client: tmdb, semanticSearch: semanticSearch,
                                                 similarTitles: similarTitles, addonSearch: addonSearch,
                                                 facetFilter: facetFilter, atlasQuery: atlasQuery,
                                                 atlasTitleSearch: atlasTitleSearch, airing: airing)
            discovery = PolicyGatedDiscovery(base: initialDiscovery, policy: policy)
            // Rebuild discovery from the (newly saved) keychain key on demand — no relaunch (UX-03).
            rebuildDiscovery = {
                PolicyGatedDiscovery(
                    base: TMDBDiscovery(client: TMDBClient.app(httpClient: cachedHTTP, apiKey: { AppSecrets.tmdbAPIKey },
                                                               watchRegion: region, language: language,
                                                               edge: Self.tmdbEdge,
                                                               member: { RouteResolver.libraryKeys() },
                                                               metadataCache: titleMetadata),
                                        semanticSearch: semanticSearch,
                                        similarTitles: similarTitles, addonSearch: addonSearch,
                                        facetFilter: facetFilter, atlasQuery: atlasQuery,
                                        atlasTitleSearch: atlasTitleSearch, airing: airing),
                    policy: policy)
            }
            let streamDependencies = StreamResolverDependencies(
                store: store, clients: clients, idSource: tmdb, registry: registry, deadStreams: deadStreams,
                originalLanguageFor: Self.originalLanguageLookup(initialDiscovery))
            let (streamResolver, streamProfile) = Self.makeStreamResolver(
                streamDependencies, ownerPreferences: ownerPreferences)
            // Coalesce all stream resolution (in-flight dedupe + a short in-memory TTL) so the
            // availability probe, Detail, Sources, Play and Binge don't each re-fan `/stream` for the same
            // title. Session-only; streams are no-store, never persisted.
            sources = streamResolver
            // `hashHTTP` reads ranges off the STREAM — a debrid/CDN URL, not an addon.
            subtitles = AddonSubtitlesProvider(store: store, clients: clients, hashHTTP: resilient,
                                               idSource: tmdb, registry: registry)
            let trailerLookup = AddonTrailerProvider(store: store, clients: clients, idSource: tmdb, registry: registry)
            // No `floorKey`: the billboard and detail prewarm resolve with no TMDB key on every Home start and only
            // use an inline answer, so a floor lookup there would add a `/videos` request per title for nothing.
            // An explicit Trailer press already passes the detail bundle's key.
            trailers = TrailerCache(lookup: { await trailerLookup.answer($0, tmdbKey: $1) })
            // Availability shares the coalescer — probing a poster's availability warms its streams.
            let streamAvailability = StreamAvailability(sources: streamResolver,
                                                        cache: .persistent(named: "den-stream-availability"),
                                                        unavailable: unavailableTitles,
                                                        authority: { [streamProfile, store] in
                streamProfile.availabilityAuthority(addons: store.manifestURLs)
            })
            availability = streamAvailability
            // Swapping/removing a stream addon makes every cached availability verdict stale (they were
            // computed against the old addon), so wipe them — else a title the new addon plays stays
            // dimmed as "unavailable" for 24h. Also drops dead-stream memory from the old addon.
            // On-disk SQLite library (M4-02) — watchlist/progress/reactions survive relaunch. Opened off the main
            // thread; the library's first read waits for it, and a failed open is logged where it falls back.
            laps.lap("clients")
            let library = LibraryModel(store: OpeningLibraryStore { Self.makeLibraryStore() },
                                       deviceIdentity: deviceIdentity)
            laps.lap("library")
            serverStore = ServerStore()
            // Ratings/warnings clients read their BYO key LIVE per request, so they need no key at init; the
            // `hasOMDbKey`/`hasDoesTheDogDieKey` UI-gating flags hydrate post-launch (`hydrateOptionalKeys`)
            // instead of reading the iCloud-synced Keychain on this synchronous, pre-first-frame path.
            ratings = Self.makeRatings(over: throttled)
            contentWarnings = Self.makeContentWarnings(over: throttled)
            rebuildRatings = { Self.makeRatings(over: throttled) }
            rebuildContentWarnings = { Self.makeContentWarnings(over: throttled) }
            // SIMKL: PIN auth, tokens never expire (no refresh). client_id only (Secrets.xcconfig).
            let simklClient = SimklClient(httpClient: resilient, clientID: AppSecrets.simklClientID)
            simklAccount = SimklAccount(client: simklClient)
            // The tracker reads its token LIVE, so connecting after launch works with no relaunch, and a
            // disconnected provider self-gates to a no-op.
            let watchSync = Self.makeWatchSync(simkl: simklClient)
            library.watchSync = watchSync   // syncFromTrackers pulls (TRACK-01 P4)
            // The baseline for telling a tracker-side removal from a quiet fetch (P6).
            library.snapshotStore = DefaultsTrackerListSnapshotStore()
            // Hydrate the display of any bare record a pull materializes from a tmdb id alone. Re-set on a
            // TMDB-key reload (below) so it tracks the current discovery.
            library.resolveDisplay = { await initialDiscovery.mediaItem(for: $0) }
            laps.lap("trackers")
            // Durable push queue (P3): survives relaunch in its SQLite table; a failed push is retried on drain. The
            // queue an older build kept in UserDefaults is decoded only when it is needed — for the table's one-time
            // move, or when the table won't open — not on every launch. The table's rows are decoded by the outbox on
            // its first use, off the main actor; a table whose rows won't decode is never saved over. The table is
            // opened there too, so launch never waits on it; a table that won't open is logged, and the queue then
            // runs from the old copy without saving.
            let outboxKey = "den.pushOutbox"
            let savedOutbox = { @Sendable in
                UserDefaults.standard.decodeQuarantining([PendingPush].self, forKey: outboxKey) ?? []
            }
            let outboxTable = Mutex<TrackerOutboxStore??>(nil)
            let openOutbox = { @Sendable () -> TrackerOutboxStore? in
                outboxTable.withLock { table in
                    if table == nil {
                        do {
                            table = try TrackerOutboxStore.openDefault(legacy: savedOutbox())
                        } catch {
                            DenLog.shared.error(.library, "tracker outbox open FAILED, its queue won't be saved: \(error)")
                            table = .some(nil)
                        }
                    }
                    return table.flatMap { $0 }
                }
            }
            let outboxVerified = Mutex(false)
            let pushOutbox = PushOutbox(sync: watchSync, load: {
                    guard let outboxStore = openOutbox(), let rows = try? outboxStore.load() else { return savedOutbox() }
                    outboxVerified.withLock { $0 = true }
                    return rows
                }, requireJournal: true,
                durablePersist: { pushes in
                    guard outboxVerified.withLock({ $0 }), let outboxStore = openOutbox() else { throw LibraryStoreError() }
                    try outboxStore.save(pushes)
                })
            library.pushOutbox = pushOutbox   // user actions enqueue here (TRACK-01 P3)
            laps.lap("outbox")
            reco = RecoPipeline([TMDBRecoProvider(source: tmdb)],
                                isPermitted: { [scope = atlasPolicy] in !scope.current.failsClosed })
            let savedConfig = RemoteConfigStore.caches()
            config = ConfigModel(currentVersion: Self.appVersion, saved: savedConfig?.load(),
                                 persist: { savedConfig?.save($0) }, fetcher: {
                await RemoteConfigClient(httpClient: resilient, baseURL: DenEdge.baseURL()).fetchAvailable()
            })   // first launch is fail-open; refresh failure retains the last accepted config
            parentalControls = ParentalControls()
            laps.lap("reco + parental")
            // Opened off the main thread: reading every stored row of a household's history is a few hundred ms
            // on the TV. `episodes` here is only the hand-off; the open logs its own `perf:` line.
            let episodeProgress = EpisodeProgressStore(opening: Self.episodeStorePath,
                                                       deviceIdentity: deviceIdentity)
            laps.lap("episodes")
            episodeProgress.resolveDisplay = { await initialDiscovery.mediaItem(for: $0) }
            episodeProgress.resolveShape = { try? await initialDiscovery.detail($0).detail }
            let householdModel = HouseholdModel(activeProfile: ProfileSession(
                identity: .existingOwner,
                store: ExistingProfileStore(library: library, episodeProgress: episodeProgress,
                                            watchSync: watchSync, pushOutbox: pushOutbox),
                preferences: ownerPreferences,
                ownerPolicy: parentalControls))
            household = householdModel
            laps.lap("household")
            downloads = DownloadQueue()
            laps.lap("downloads")
            householdModel.observeProfileActivation { [weak streamAvailability] profile in
                streamProfile.activate(profile)
                streamAvailability?.rotateAuthority()
            }
            householdModel.observeProfilePurge { streamProfile.purge($0) }
            // Bound the on-disk caches at launch (off-main) so they can't grow without limit.
            Task.detached(priority: .utility) {
                DiskCacheStore.pruneAll()
                Self.removeLegacyTitleIndex()
            }

            // Load the feature-store index (FP-1) — provider-pluggable, off-main, stale-while-revalidate.
            startFeatureIndexLoad(addons: store, registry: registry)
        }
        laps.lap("wiring")
        if !environment.isTestRun {
            observeDatasetMembershipChanges(addons: addonStore, registry: addonRegistry)
        }
        // The policy every atlas request carries follows the active profile through the one activation path, and is
        // published in the same turn the profile becomes active, before any of its work can ask atlas anything.
        atlasPolicy.follow(household)
        // Home's saved page starts decoding the moment a profile opens, under the policy just published above, so
        // Home usually has it in hand before it is built. None in a test run: a page saved by an earlier run would
        // stand in front of the run's own rows.
        if !environment.isTestRun {
            household.observeProfileActivation { [weak self, atlasPolicy] profile in
                profile.savedHome = SavedHome.open(for: profile, policy: atlasPolicy)
                profile.onPresentationCacheAuthorityChanged = { [weak profile, atlasPolicy] in
                    guard let profile else { return }
                    profile.savedHome = SavedHome.open(for: profile, policy: atlasPolicy)
                }
                self?.hydrateCachedAiringAndNewEpisodes(for: profile)
            }
        }
        // Off in any test run, including the app hosting the unit tests: no network, and no log state (or newly
        // minted library key) carried between test runs.
        activeProfile.librarySync = makeLibrarySync(isTestRun: environment.isTestRun)
        laps.lap("library sync")
        let sources = self.sources   // a download whose play ticket lapsed is resolved again through this
        let streamResolver = sources as? StreamResolver
        let topShelf = newEpisodeTopShelf
        deadStreams.streamAddonsInUse(addonStore.manifestURLs.map(\.absoluteString))
        addonStore.onChange = { [weak self, topShelf, streamResolver] in
            guard let self else { return }
            self.addonRevision &+= 1
            // A Top Shelf retry must never retain titles selected through the provider being removed. Clearing
            // also cancels its bounded recovery owner. Rebuild from current in-memory projections immediately;
            // this does not run the source-searching new-episode pass or wait for its five-minute poll.
            if !self.newEpisodes.isEmpty { self.newEpisodes = [] }
            topShelf.clear()
            self.availability.invalidateAll()
            self.unavailableTitles.clearAll()
            self.deadStreams.streamAddonsInUse(self.addonStore.manifestURLs.map(\.absoluteString))
            Task { await streamResolver?.invalidateAll() }   // drop the coalescer's stale resolves too
            let profile = self.activeProfile
            profile.runtime.replaceTask(named: "top-shelf.provider-change") { [weak self, weak profile] fence in
                guard let self, let profile, fence.isCurrent, self.activeProfile === profile else { return }
                await self.publishCurrentTopShelf()
            }
        }
        let addonStore = self.addonStore, http = self.http
        downloads.jobs = HearthJobsClient(http: http)
        downloads.jobManifests = { addonStore.manifestURLs }
        downloads.jobLocale = { [weak self] in
            self?.preferences.interfaceLanguage.localeIdentifier ?? Locale.current.identifier
        }
        configureAddonActivity()
        Self.resetSessionStateOnProfileChange(household: household, parentalControls: parentalControls,
                                              trailerHandoff: trailerHandoff)
        household.observeProfileBoundary { [weak self] in
            self?.kidPolicyProfileBoundary &+= 1
            self?.newEpisodes.removeAll()
            self?.followedAiring.removeAll()
        }
        parentalControls.restrictedProfileExists = { [weak self] in self?.restrictedProfileExists ?? true }
        laps.finish()
    }

    /// The Den Hearth install den-remux's segment scanner finds releases through, nil without one. It holds the
    /// user's token, so it is never logged.
    func segmentScanInstall() async -> String? {
        for url in addonStore.manifestURLs {
            guard let manifest = await addonRegistry.manifest(for: url),
                  SegmentScanClient.acceptsScoutManifest(manifest) else { continue }
            return SegmentScanClient.installURL(fromManifest: url)
        }
        return nil
    }

    /// A restricted profile exists, or profile state is still resolving and the answer is not yet known.
    var restrictedProfileExists: Bool {
        profileActivationPending || profileCoordinator?.protectsOwnerPINRemoval == true
    }

    /// App-wide objects that remember something one viewing session did. They outlive a profile switch, so each
    /// is emptied whenever the active slot changes hands rather than relying on the next profile to ignore it.
    static func resetSessionStateOnProfileChange(household: HouseholdModel, parentalControls: ParentalControls,
                                                 trailerHandoff: TrailerHandoff) {
        TopShelfSnapshotStore.shared.bind(to: household, controls: parentalControls)
        household.observeProfileBoundary {
            parentalControls.relockSettings()
            trailerHandoff.discard()
        }
    }
}

extension AppModel {
    enum ProfileActivation: Equatable { case inactive, full, recoveryOnly }

    /// A committed household topology may replace a live legacy coordinator. Persistent sessions and an in-flight
    /// activation remain the idempotency boundaries.
    static func shouldStartPersistentProfileActivation(hasPersistentSessions: Bool, hasCoordinator: Bool,
                                                       activationRunning: Bool,
                                                       householdProfileAware: Bool,
                                                       gate: ConfigModel.ProfileGate) -> Bool {
        guard !hasPersistentSessions, !activationRunning else { return false }
        return !hasCoordinator || householdProfileAware || gate == .enabled
    }

    func waitForProfileChanges(_ profile: ProfileSession, wait: Int) async -> HeldPoll.Outcome {
        guard activeProfile === profile else { return .unheld }
        if let profileLibrarySessions { return await profileLibrarySessions.waitForChanges(wait: wait) }
        return await profile.librarySync?.waitForChanges(wait: wait) ?? .unheld
    }

    /// Whether the logs `syncProfileLibraries` syncs are due a sync although no held read found a change.
    func profileLibrariesReconciliationDue(_ profile: ProfileSession, playing: Bool) -> Bool {
        guard activeProfile === profile else { return false }
        if let profileLibrarySessions, profileCoordinator != nil {
            return profileLibrarySessions.reconciliationDue(playing: playing)
        }
        return profile.librarySync?.reconciliationDue(playing: playing) ?? false
    }

    func syncProfileLibraries(_ profile: ProfileSession) async {
        guard activeProfile === profile else { return }
        if profileLibrarySessions != nil, let profileCoordinator {
            await profileCoordinator.syncPersistentState()
        } else {
            await profile.librarySync?.sync()
        }
    }

    // swiftlint:disable function_body_length cyclomatic_complexity
    /// Complete the default-off profile bootstrap after `ConfigModel` has resolved, or once the household log shows
    /// a profile directory (`householdProfileAware`). This is idempotent because refreshing config must never replace
    /// a live Visitor namespace or restart its profile runtime.
    func activateProfilesAfterConfigRefresh(defaults: UserDefaults = AppEnvironment.current.defaultsSuite,
                                            householdProfileAware: Bool = false) {
        let householdProfileAware = householdProfileAware || profileActivationHouseholdAware
        if profileActivationPending, !profileActivationRunning,
           let sessions = profileLibrarySessions, let coordinator = profileCoordinator {
            startPersistentProfileResolution(sessions: sessions, coordinator: coordinator)
            return
        }
        guard Self.shouldStartPersistentProfileActivation(
            hasPersistentSessions: profileLibrarySessions != nil,
            hasCoordinator: profileCoordinator != nil,
            activationRunning: profileActivationRunning,
            householdProfileAware: householdProfileAware,
            gate: config.profileGate
        ) else { return }
        let defaults = profileActivationTesting?.defaults ?? defaults
        let selection = ProfileSelectionStore(defaults: defaults)
        let visitorRoot = profileActivationTesting?.visitorRoot ?? Self.visitorStorageRoot(for: .current)
        let hasVisits = VisitorProfileStorage.hasPersistedVisits(root: visitorRoot)
        let activation = Self.profileActivation(config.profileGate, selection: selection,
                                                hasPersistedVisits: hasVisits,
                                                householdProfileAware: householdProfileAware)
        guard activation != .inactive,
              let visitors = try? VisitorProfileStorage(root: visitorRoot, deviceIdentity: deviceIdentity) else {
            profileActivationPending = false
            return
        }
#if DEBUG
        if AppEnvironment.current.seedsPersistentKidProfile,
           let directory = try? Self.uiTestingProfileDirectory() {
            let snapshot = ProfileDirectorySnapshot(state: .valid(directory), generation: "uitest-directory-1")
            profileCoordinator = ProfileCoordinator(
                enabled: true, household: household, owner: household.activeProfile,
                controls: parentalControls, selection: selection, visitors: visitors,
                allowsVisitorEntry: activation == .full, directorySnapshot: snapshot
            )
            profileActivationPending = false
            return
        }
#endif
        let kid: ProfileSession?
#if DEBUG
        if AppEnvironment.current.previewsKidProfile,
           let root = Self.previewKidStorageRoot(for: .current) {
            kid = try? PreviewKidProfile.open(root: root, defaultsPrefix: "fi.oxy.den.profiles.preview-kid",
                                              ownerPolicy: parentalControls, deviceIdentity: deviceIdentity)
            if let kid, AppEnvironment.current.seedsReachedEpisodeLimit {
                PreviewKidProfile.reachEpisodeLimit(kid)
                atlas = AtlasIndex(httpClient: PreviewKidProfile.ApprovingAtlasHTTP(),
                                   baseURL: URL(string: "https://mock-atlas.test")!, policy: atlasPolicy)
            }
        } else {
            kid = nil
        }
#else
        kid = nil
#endif
        if let kid {
            profileCoordinator = ProfileCoordinator(
                enabled: true, household: household, owner: household.activeProfile,
                controls: parentalControls, selection: selection, visitors: visitors,
                allowsVisitorEntry: activation == .full,
                recoveringRestrictedHistory: selection.hasRestrictedMarker || hasVisits, kid: kid)
            profileActivationPending = false
            return
        }

        let legacyOwner = profileCoordinator?.legacyOwnerProfile ?? household.activeProfile
        guard let householdSync = profileActivationTesting?.householdSync ?? legacyOwner.librarySync,
              let storage = try? PersistentProfileStorage(
                  root: profileActivationTesting?.persistentRoot,
                  defaultsPrefix: profileActivationTesting.map { "profile-activation-\(ObjectIdentifier($0.defaults))" }
                      ?? "fi.oxy.den.profiles.persistent",
                  syncDefaults: defaults, deviceIdentity: deviceIdentity,
                  openFault: profileActivationTesting?.openFault
              ) else {
            activateLegacyProfileRecovery(activation: activation, selection: selection, visitors: visitors,
                                          hasVisits: hasVisits)
            return
        }
        profileActivationPending = true
        profileActivationRunning = true
        profileActivationHouseholdAware = householdProfileAware
        let breadcrumbAuthority = profileActivationBreadcrumbs.begin()
        profileActivationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { finishProfileActivation(breadcrumbAuthority, outcome: .failed) }
            // Home waits on this whole stretch, so each step is timed: launch logs nothing else while it runs.
            var laps = Perf.Laps("launch: profile activation")
            defer { laps.finish() }
            // The directory the last authenticated pull saved opens the remembered profile now, and the sync runs
            // behind it, as an offline launch already does. Only a device with no valid directory saved waits on the
            // sync before anything opens.
            profileActivationBreadcrumbs.enter(.savedDirectory, authority: breadcrumbAuthority)
            var snapshot = if let testing = profileActivationTesting {
                await testing.snapshot()
            } else {
                await householdSync.currentProfileDirectorySnapshot()
            }
            laps.lap("saved directory")
            guard !Task.isCancelled else {
                finishProfileActivation(breadcrumbAuthority, outcome: .cancelled)
                return
            }
            let syncedFirst: Bool
            if case .valid = snapshot.state {
                syncedFirst = false
            } else {
                profileActivationBreadcrumbs.enter(.householdSync, authority: breadcrumbAuthority)
                await householdSync.sync()
                snapshot = if let testing = profileActivationTesting {
                    await testing.snapshot()
                } else {
                    await householdSync.currentProfileDirectorySnapshot()
                }
                laps.lap("household sync")
                guard !Task.isCancelled else {
                    finishProfileActivation(breadcrumbAuthority, outcome: .cancelled)
                    return
                }
                syncedFirst = true
            }
            guard case .valid = snapshot.state else {
                if selection.load()?.profileID != nil || selection.load()?.mode == .kid {
                    // A persistent/restricted marker without an authenticated directory cannot become legacy
                    // Owner. Keep the opening surface closed until a later launch can authenticate the topology.
                    return
                }
                activateLegacyProfileRecovery(activation: activation, selection: selection, visitors: visitors,
                                              hasVisits: hasVisits)
                finishProfileActivation(breadcrumbAuthority, outcome: .succeeded)
                return
            }
            // The follow-up pull reads the directory from the same edge as the activation, or a test's injected
            // directory would be overwritten by the fixture log's absent one.
            var householdRefresh: ProfileLibrarySessions.HouseholdRefresh?
            if let testing = profileActivationTesting {
                householdRefresh = {
                    await householdSync.sync()
                    return await testing.snapshot()
                }
            }
            let sessions = ProfileLibrarySessions(
                household: household, householdSync: householdSync, legacyOwner: legacyOwner,
                selection: selection, storage: storage, ownerPolicy: parentalControls,
                householdRefresh: householdRefresh,
                configureSession: { [weak self] profile in
                    guard let self else { return }
                    let resolver = discovery
                    let presentation = PairedTitleMetadataResolver(
                        detail: { id in try? await resolver.detail(id).detail },
                        item: { id in await resolver.mediaItem(for: id) },
                        maturity: { [weak self] id, _ in await self?.atlas?.maturityEvidence(for: id) }
                    )
                    profile.installPresentationResolver(presentation)
                    profile.replacePresentationProvider(revision: atlasRevision)
                    profile.episodeProgress.resolveDisplay = { await resolver.mediaItem(for: $0) }
                    profile.episodeProgress.resolveShape = { try? await resolver.detail($0).detail }
                })
            let coordinator = ProfileCoordinator(
                enabled: true, household: household, owner: legacyOwner,
                controls: parentalControls, selection: selection, visitors: visitors,
                allowsVisitorEntry: activation == .full,
                recoveringRestrictedHistory: selection.hasRestrictedMarker || hasVisits,
                persistentSessions: sessions, directorySnapshot: snapshot)
            profileLibrarySessions = sessions
            profileCoordinator = coordinator
            let resolution = await resolvePersistentProfileActivation(
                sessions: sessions, coordinator: coordinator, authority: breadcrumbAuthority, laps: &laps
            )
            guard resolution == .ready else { return }
            // The pull the saved directory skipped: what the foreground poll runs, reconciling any change to it.
            if !syncedFirst { Task { await coordinator.syncPersistentState() } }
        }
    }
    // swiftlint:enable function_body_length cyclomatic_complexity

    private func activateLegacyProfileRecovery(
        activation: ProfileActivation, selection: ProfileSelectionStore,
        visitors: VisitorProfileStorage, hasVisits: Bool
    ) {
        guard activation == .recoveryOnly || selection.load()?.mode == .visitor || hasVisits
                || (AppEnvironment.current.isUITesting && activation == .full) else {
            profileActivationPending = false
            return
        }
        profileCoordinator = ProfileCoordinator(
            enabled: true, household: household, owner: household.activeProfile,
            controls: parentalControls, selection: selection, visitors: visitors,
            allowsVisitorEntry: activation == .full,
            recoveringRestrictedHistory: selection.hasRestrictedMarker || hasVisits)
        profileActivationPending = false
    }

    private func finishProfileActivation(
        _ authority: ProfileActivationBreadcrumbs.Authority,
        outcome: ProfileActivationBreadcrumbs.Outcome
    ) {
        guard profileActivationBreadcrumbs.finish(outcome, authority: authority) else { return }
        profileActivationRunning = false
        profileActivationTask = nil
        if outcome != .retired { profileActivationHouseholdAware = false }
    }

    private func startPersistentProfileResolution(
        sessions: ProfileLibrarySessions, coordinator: ProfileCoordinator
    ) {
        profileActivationRunning = true
        let authority = profileActivationBreadcrumbs.begin()
        profileActivationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { finishProfileActivation(authority, outcome: .failed) }
            var laps = Perf.Laps("launch: profile activation")
            defer { laps.finish() }
            _ = await resolvePersistentProfileActivation(
                sessions: sessions, coordinator: coordinator, authority: authority, laps: &laps
            )
        }
    }

    private func resolvePersistentProfileActivation(
        sessions: ProfileLibrarySessions, coordinator: ProfileCoordinator,
        authority: ProfileActivationBreadcrumbs.Authority, laps: inout Perf.Laps
    ) async -> ProfileLibrarySessions.Resolution? {
        profileActivationBreadcrumbs.enter(.sessions, authority: authority)
        laps.lap("sessions")
        profileActivationBreadcrumbs.enter(.selectedProfile, authority: authority)
        if let testing = profileActivationTesting { await testing.beforePersistentSelection() }
        let resolution = await coordinator.resolvePersistentSelection()
        laps.lap("open selected profile")
        guard !Task.isCancelled else {
            finishProfileActivation(authority, outcome: .cancelled)
            return nil
        }
        guard profileActivationBreadcrumbs.currentAuthority == authority,
              profileLibrarySessions === sessions, profileCoordinator === coordinator else { return nil }
        profileActivationPending = false
        finishProfileActivation(authority, outcome: resolution == .ready ? .succeeded : .failed)
        return resolution
    }

    /// A mandatory-update gate retires startup work synchronously; cancellation-insensitive late returns are stale.
    func retireProfileActivation() {
        guard let authority = profileActivationBreadcrumbs.currentAuthority else { return }
        profileActivationTask?.cancel()
        finishProfileActivation(authority, outcome: .retired)
    }

    /// Fresh installs require an explicit enable. Once a device has profile state, an unavailable config restores
    /// it; explicit `false` rolls a clean Owner back to legacy while retaining only the recovery path for restricted
    /// Visitor history. A household already split into profiles (`householdProfileAware`) has no legacy Owner left
    /// to roll back to: it takes no activity (profiles-v1 §2), so the persistent profiles are the only place a play
    /// can be kept, whatever the gate says.
    static func profileActivation(_ gate: ConfigModel.ProfileGate, selection: ProfileSelectionStore,
                                  hasPersistedVisits: Bool, householdProfileAware: Bool = false) -> ProfileActivation {
        if householdProfileAware { return .full }
        switch gate {
        case .enabled:
            return .full
        case .unavailable:
            return selection.wasProfileAware || selection.hasRestrictedMarker || hasPersistedVisits
                ? .full : .inactive
        case .disabled:
            return selection.hasRestrictedMarker || hasPersistedVisits ? .recoveryOnly : .inactive
        }
    }

    static func visitorStorageRoot(for environment: AppEnvironment) -> URL? {
        environment.isTestRun
            ? FileManager.default.temporaryDirectory.appendingPathComponent("den-visitor-uitest", isDirectory: true)
            : nil
    }

#if DEBUG
    static func previewKidStorageRoot(for environment: AppEnvironment) -> URL? {
        if environment.isTestRun {
            return FileManager.default.temporaryDirectory.appendingPathComponent("den-kid-preview-uitest",
                                                                                 isDirectory: true)
        }
        // A real Apple TV refuses Application Support (Cocoa 513), so fall back to Caches as ProfileCoordinator does.
        for directory in [FileManager.SearchPathDirectory.applicationSupportDirectory, .cachesDirectory] {
            do {
                return try FileManager.default.url(for: directory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
                    .appendingPathComponent("Den/Profiles/PreviewKid", isDirectory: true)
            } catch {
                DenLog.shared.error(.app, "preview Kid storage: \(directory.rawValue) unavailable: \(error)")
            }
        }
        DenLog.shared.error(.app, "preview Kid storage: no durable directory")
        return nil
    }
#endif
}
