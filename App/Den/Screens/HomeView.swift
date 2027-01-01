import DenKit
import SwiftUI
// swiftlint:disable file_length

@MainActor
@Observable
final class HomeModel {
    var state: Loadable<[MediaRow]> = .loading
    /// Continue Watching items (AUD-03), shown above the discovery rows.
    var continueItems: [ContinueItem] = []
    /// The user's Watchlist (both media types) — local + owned, so it renders instantly, updates live, and is
    /// never availability/hide-watched filtered. Shown right under Continue Watching.
    var watchlistItems: [MediaItem] = []
    /// True when Hide-Watched emptied a surface that otherwise had content (AUD-06) — so the empty
    /// state explains the filter instead of pointing at a TMDB key that's fine.
    private(set) var filteredToEmpty = false
    private(set) var rawRows: [MediaRow] = []
    /// DT-K — the deep, endless category tail (genres × decades × countries × recipes × index labels),
    /// taste-ordered. Kept SEPARATE from `rawRows` (which `refilter` drops-if-empty): these rows self-load, so
    /// an empty one must survive to fetch its posters. The view renders them below the curated rows in a
    /// LazyVStack (only near-viewport rows realize, so the deep tail costs nothing until scrolled to).
    private(set) var catalog: [DiscoveryCategory] = []
    /// The tail and Coming Soon's services as last built, which the next `refilter` draws.
    @ObservationIgnored private var builtCatalog: [DiscoveryCategory] = []
    @ObservationIgnored private var pooledServices: [MediaIdentifier: [String]] = [:]
    /// A Kid profile's Home takes its discovery rows from den-atlas's reviewed list alone (`HomeKidsRows.swift`), asked
    /// of the service this answers; nil for every other profile.
    @ObservationIgnored let kidsAtlas: (() async -> AtlasIndex?)?
    /// Those rows, in the order this Kid's library puts them.
    var kidsShelves: [HomeKidsShelf] = []
    var hasLoaded = false
    /// Off screen (a title page over Home, another tab) `refilter` publishes nothing, so Home draws nothing; what
    /// changed meanwhile — its own load, a library write — is applied once, by the `refilter` on appearing.
    @ObservationIgnored var onScreen = true
    /// Launch milestones are timed from process start, so only the first Home of a process reports them: one rebuilt
    /// after a TMDB key change would otherwise send a "launch" hours long.
    private static var launchReporter: ObjectIdentifier?
    let discovery: any Discovery
    private let preferences: UserPreferences
    let library: LibraryModel
    let reco: RecoPipeline
    private let episodeProgress: EpisodeProgressStore
    /// Continue Watching, built off the main thread (`WatchedProjection`); the newest ask wins.
    let projection: WatchedProjection
    @ObservationIgnored var continueTask: Task<Void, Never>?
    @ObservationIgnored var continueGeneration = 0
    let index: () -> IndexAccess
    /// Empty for Visitor: local stay activity can render Continue Watching, but never seeds or reshapes discovery.
    let personalizationRecords: () -> [LibraryRecord]
    /// The TMDB provider ids of the household's picked services, read when the rows are FETCHED rather than
    /// captured at init — the service directory resolves a moment after first paint, so a value read at init is
    /// empty on every cold launch and the spine would silently stay global until the next relaunch.
    private let servicedProviderIDs: () -> [Int]
    /// Combined arrivals + Coming Soon loader fetched in one concurrent pass when provided.
    private let serviceReleases: (() async -> HomeReleases.Releases)?
    /// What just landed on the household's services (`HomeArrivals`); empty leaves the row as TMDB's releases.
    private let serviceArrivals: () async -> [MediaItem]
    /// What is about to land on them (`HomeReleases.comingSoon`); empty means no Coming Soon row.
    private let serviceComing: () async -> [PooledTitle]
    /// The services each Coming Soon title is coming to, for its caption; the generation drops stale loads.
    private(set) var comingServices: [MediaIdentifier: [String]] = [:]
    private var comingGeneration = 0
    /// Home's rows as last drawn for this profile; nil keeps nothing (Visitor, tests that don't ask for it).
    /// The state below is `SavedHome.swift`'s.
    @ObservationIgnored var savedHome: SavedHome?
    /// The saved rows while the first load refreshes them: each row it has fetched so far is drawn in its saved
    /// place, and the fresh page replaces them whole once it settles. nil when nothing was saved, and after that.
    @ObservationIgnored var savedRows: [MediaRow]?
    /// The first load has finished every row, so what is drawn is the fresh page and may be kept.
    @ObservationIgnored var settled = false
    /// Waits for the saved page's off-main decode and draws it.
    @ObservationIgnored var savedLoad: Task<Void, Never>?
    /// The latest off-main write of the page; each waits for the one before it.
    @ObservationIgnored var saving: Task<Void, Never>?
    /// Continue Watching as this profile last saw it, drawn until the projection first answers — which waits for the
    /// episode store to open — and dropped then.
    @ObservationIgnored var keptContinue: [ContinueItem]?
    /// The projection has answered on screen, so the kept row is stale.
    @ObservationIgnored var continueLanded = false
    /// The latest off-main write of the Continue Watching row; each waits for the one before it.
    @ObservationIgnored var continueSaving: Task<Void, Never>?
    /// The last expensive visibility pass. Navigation appearances call `refilter`; equal inputs should be a no-op.
    @ObservationIgnored private var lastFilterInput: FilterInput?

    private struct FilterInput: Equatable {
        let rows: [MediaRow]
        let libraryRevision: Int
        let genres: Set<Int>
        let languages: Set<String>
        let hideAnime: Bool
        let hideWatched: Bool
        let minYear: Int?
    }
    init(discovery: any Discovery, preferences: UserPreferences,
         library: LibraryModel = LibraryModel(store: InMemoryLibraryStore()),
         reco: RecoPipeline = RecoPipeline([]),
         episodeProgress: EpisodeProgressStore = EpisodeProgressStore(),
         projection: WatchedProjection? = nil,
         index: @escaping () -> IndexAccess = { .none },
         personalizationRecords: (() -> [LibraryRecord])? = nil,
         servicedProviderIDs: @escaping () -> [Int] = { [] },
         serviceReleases: (() async -> HomeReleases.Releases)? = nil,
         serviceArrivals: @escaping () async -> [MediaItem] = { [] },
         serviceComing: @escaping () async -> [PooledTitle] = { [] },
         savedHome: SavedHome? = nil, kidsAtlas: (() async -> AtlasIndex?)? = nil) {
        self.discovery = discovery
        self.kidsAtlas = kidsAtlas
        self.savedHome = savedHome
        self.preferences = preferences
        self.library = library
        self.reco = reco
        self.episodeProgress = episodeProgress
        self.projection = projection ?? WatchedProjection(episodes: episodeProgress, library: library)
        self.index = index
        self.personalizationRecords = personalizationRecords ?? { library.allActiveRecords }
        self.servicedProviderIDs = servicedProviderIDs
        self.serviceReleases = serviceReleases
        self.serviceArrivals = serviceArrivals
        self.serviceComing = serviceComing
    }

    private func loadServiceReleases() async -> HomeReleases.Releases {
        if let serviceReleases { return await serviceReleases() }
        let arrivals = await serviceArrivals()
        let coming = await serviceComing()
        return HomeReleases.Releases(arrivals: arrivals, comingSoon: coming)
    }

    /// Re-pool Coming Soon for the current picks. A load overtaken by a newer one is discarded, so a slow
    /// answer for the old picks can never replace the row built for the new ones.
    func refreshComingSoon() async {
        guard hasLoaded else { return }
        comingGeneration &+= 1
        let generation = comingGeneration
        let pooled = await serviceComing()
        guard generation == comingGeneration else { return }
        pooledServices = Dictionary(pooled.map { ($0.item.identifier, $0.services) }) { first, _ in first }
        rawRows = HomeReleases.placingComingSoon(pooled.map(\.item), in: rawRows)
        refilter()
        keepRows()
    }

    /// Build the deep, taste-ordered category tail — Home mixes movies + TV, so it takes BOTH media types'
    /// feeds, interleaved. Cheap + pure (headers only); each row self-loads when it scrolls in.
    private func buildCatalog() {
        let index = index()
        builtCatalog = DiscoveryCatalog.homeCategories(
            currentYear: DiscoveryRowFactory.currentYear,
            preferredGenreIDs: LibraryInsights.homeGenres(personalizationRecords(), labels: index.labels),
            subgenreLabels: index.taxonomy.subgenres, moodLabels: index.taxonomy.moods,
            minYear: preferences.minReleaseYear, curatedRowIDs: Set(rawRows.map(\.id))
        )
    }

    /// A self-loading poster source for one catalog category (shared factory).
    func catalogFetch(for cat: DiscoveryCategory) -> (Int) async throws -> [MediaItem] {
        DiscoveryRowFactory.loader(for: cat, discovery: discovery, atlas: index().atlas)
    }

    /// Re-fetch the curated spine and service releases together in one pass when the household's services change,
    /// avoiding duplicate chart fetches and back-to-back reshuffles.
    func refreshForServices() async {
        guard hasLoaded, kidsAtlas == nil else { return }
        comingGeneration &+= 1
        let generation = comingGeneration
        let providerIDs = servicedProviderIDs()
        async let fetchedSpine = try? discovery.homeRows(providerIDs: providerIDs)
        async let fetchedReleases = loadServiceReleases()
        let (fetched, releases) = await (fetchedSpine, fetchedReleases)
        guard generation == comingGeneration else { return }
        if let fetched {
            let spineIDs = Set(fetched.map(\.id))
            var rebuilt = HomeReleases.merged(
                into: fetched.map { MediaRow(id: $0.id, heading: $0.heading, items: $0.items) },
                arrivals: releases.arrivals
            )
            rebuilt.append(contentsOf: rawRows.filter {
                !spineIDs.contains($0.id) && $0.id != HomeReleases.comingSoonRowID
            })
            rawRows = HomeReleases.placingComingSoon(releases.comingSoon.map(\.item), in: rebuilt)
        } else {
            rawRows = HomeReleases.placingComingSoon(
                releases.comingSoon.map(\.item),
                in: HomeReleases.merged(into: rawRows, arrivals: releases.arrivals)
            )
        }
        pooledServices = Dictionary(releases.comingSoon.map { ($0.item.identifier, $0.services) }) { first, _ in first }
        refilter()
        keepRows()
    }

    /// Re-fetch the curated spine alone, for when the household's services become known AFTER it loaded.
    ///
    /// `load()` won't refetch once it has run, so without this the first launch after picking a service keeps
    /// an unscoped New Releases row until a relaunch. Personalized rows and the catalog tail are left alone:
    /// rebuilding them would reshuffle a page the viewer is already reading.
    func refreshSpine() async {
        guard hasLoaded else { return }
        guard let fetched = try? await discovery.homeRows(providerIDs: servicedProviderIDs()) else { return }
        let spineIDs = Set(fetched.map(\.id))
        // Replace the spine rows in place and keep everything else exactly where it was.
        var rebuilt = HomeReleases.merged(into: fetched.map { MediaRow(id: $0.id, heading: $0.heading, items: $0.items) },
                                          arrivals: await serviceArrivals())
        rebuilt.append(contentsOf: rawRows.filter { !spineIDs.contains($0.id) && $0.id != HomeReleases.comingSoonRowID })
        // Coming Soon keeps its place beside New Releases rather than sinking below the rows appended above.
        let coming = rawRows.first { $0.id == HomeReleases.comingSoonRowID }?.items ?? []
        rawRows = HomeReleases.placingComingSoon(coming, in: rebuilt)
        refilter()
        keepRows()
    }

    /// A launch milestone, from the first Home model of the process only (`launchReporter`).
    func reportLaunch(_ stage: PerformanceAudit.Stage) {
        if Self.launchReporter == nil { Self.launchReporter = ObjectIdentifier(self) }
        guard Self.launchReporter == ObjectIdentifier(self) else { return }
        PerformanceAudit.report(journey: .launch, stage: stage, route: .home, durationMs: Perf.sinceProcessStart)
    }

    func load() async {
        // Re-entry: refresh the library, don't refetch the rows. Appearing already re-filtered (`onAppear`), and a library
        // the refresh changes re-filters through `LibraryRevisionGate`: a second pass here redrew the page on each return.
        guard !hasLoaded else { await library.refresh(); await continueTask?.value; return }
        if let kidsAtlas { await loadKidsHome(kidsAtlas); return }
        if savedRows == nil { state = .loading }
        drawSavedWhenDecoded { [weak self] in self?.reportLaunch(.content) }
        let spineSpan = Perf.begin("home: spine on screen")
        let pageSpan = Perf.begin("home: all rows")
        do {
            // The library read, the episode store's open and the row fetch don't depend on each other — only
            // `refilter()` needs them all — so they run together instead of the network waiting on local storage.
            async let libraryRefresh: Void = library.refresh()
            async let episodesOpen: Void = episodeProgress.ready()
            rawRows = try await discovery.homeRows(providerIDs: servicedProviderIDs())
                .map { MediaRow(id: $0.id, heading: $0.heading, items: $0.items) }
            await libraryRefresh
            await episodesOpen
            hasLoaded = true
            refilter()   // core rows paint immediately (the spine); the second wave fills in below/above
            Perf.end(spineSpan, "\(rawRows.count) rows · \(Perf.sinceProcessStartText)")
            if savedRows == nil { reportLaunch(.content) }
            await loadSecondWave()
            buildCatalog()   // DT-K: the endless, taste-ordered tail (rendered windowed below the curated rows)
            settle()
            await continueTask?.value
            Perf.end(pageSpan, "\(rawRows.count) rows, \(catalog.count) categories")
            reportLaunch(.settled)
        } catch {
            guard !keepsSaved(after: error) else { return }
            // A missing or rejected TMDB key → show the empty state's "Add TMDB key" CTA, not a
            // re-failing Retry that can't fix anything (AUD-13).
            state = DenErrorCopy.indicatesMissingKey(error) ? .empty : .failed(DenErrorCopy.listPageMessage(for: error))
        }
    }

    private func loadSecondWave() async {
        // Arrivals, Coming Soon, and the second wave all run concurrently in one pass so Home settles once
        // without extra intermediate reshuffles or repeated `byRecency()` sorts.
        comingGeneration &+= 1
        let releaseGeneration = comingGeneration
        let recent = await byRecency()
        async let releasesTask = loadServiceReleases()
        async let recipes = discovery.homeRecipeRows()
        async let aggregate = makeYouMightAlsoLike(recent: recent)
        async let seedRows = makeSeedRows(recent: recent)
        async let people = makePeopleRows(recent: recent)
        let (releases, recipeRows, ymlItems, seeded, peopleRows) = await (
            releasesTask, recipes, aggregate, seedRows, people
        )
        if releaseGeneration == comingGeneration {
            pooledServices = Dictionary(
                releases.comingSoon.map { ($0.item.identifier, $0.services) }
            ) { first, _ in first }
            rawRows = HomeReleases.placingComingSoon(
                releases.comingSoon.map(\.item),
                in: HomeReleases.merged(into: rawRows, arrivals: releases.arrivals)
            )
        }
        rawRows.append(contentsOf: recipeRows)
        let (bywRows, watchlistedRows) = seeded
        var personalized = bywRows
        let bywIDs = Set(bywRows.flatMap { $0.items.map(\.identifier) })
        let yml = (ymlItems ?? []).filter { !bywIDs.contains($0.identifier) }
        if !yml.isEmpty {
            personalized.append(MediaRow(id: "you-might-also-like",
                heading: .fixed("shelf.you_might_also_like", "You Might Also Like"), items: yml))
        }
        personalized.append(contentsOf: watchlistedRows)
        personalized.append(contentsOf: peopleRows)
        if !personalized.isEmpty { rawRows.insert(contentsOf: personalized, at: 0) }
    }

    /// Re-apply visibility filters (hidden genres/languages, hide-watched) from the unfiltered rows. Called on
    /// load + on every re-appearance, so a preference changed elsewhere applies when you return.
    func refilter() {
        // Don't touch state before the first load has rows to draw: its fetch, or the saved page.
        guard hasLoaded || savedRows != nil, onScreen else { return }
        if catalog != builtCatalog { catalog = builtCatalog }
        if comingServices != pooledServices { comingServices = pooledServices }
        refreshContinueItems()
        let rawRows = drawnRows
        let input = FilterInput(rows: rawRows, libraryRevision: library.contentRevision,
                                genres: preferences.excludedGenreIDs,
                                languages: preferences.excludedLanguages,
                                hideAnime: preferences.hideAnime, hideWatched: preferences.hideWatched,
                                minYear: preferences.minReleaseYear)
        guard input != lastFilterInput else { return }
        lastFilterInput = input
        let saved = library.watchlist.map(\.displayItem)   // owned: unfiltered; written only on a change (a write redraws)
        if saved != watchlistItems { watchlistItems = saved }
        let rows = rawRows
            .map { row in
                let visible = preferences.visible(row.items)
                return MediaRow(id: row.id, heading: row.heading,
                                items: library.hidingWatched(visible, when: preferences.hideWatched))
            }
            .filter { !$0.items.isEmpty }
        filteredToEmpty = Self.isFilteredToEmpty(rawRows: rawRows, visible: rows, hideWatched: preferences.hideWatched)
        // Don't fall to the empty state just because Hide-Watched emptied the curated spine when there are
        // still hundreds of catalog rows to browse — but that only applies when there *was* content to
        // filter. Testing `catalog` instead was wrong: its categories are a static taxonomy built from the
        // subgenre index, so it is non-empty even when discovery returns nothing, and the empty state could
        // never be reached. When the spine came back empty the catalog rows draw from the same discovery
        // source and will be empty too, so there is genuinely nothing to show.
        // A restricted profile's curated spine is deliberately empty (TMDB lists carry no maturity evidence); its
        // shelves are the catalogue tail, which loads from atlas, or a Kid's reviewed rows. That is not the missing-key
        // empty state.
        let spineless = discovery.restrictsToEligible || kidsAtlas != nil
        let next: Loadable<[MediaRow]> = rows.isEmpty && rawRows.isEmpty && !spineless ? .empty : .loaded(rows)
        // `Loadable` isn't Equatable, so the observation can't skip an equal page: each return redrew the whole page.
        if !Self.sameRows(state, next) { state = next }
    }

    /// Retire exact personal membership in the same turn as the control replacement. Discovery rows remain warm;
    /// only owned rows and the whole-page snapshot are reprojected under the new authority.
    func presentationAuthorityChanged(savedHome nextSavedHome: SavedHome?) {
        continueItems.removeAll { !library.permitsPresentation($0.id) }
        let watchlist = library.watchlist.map(\.displayItem)
        if watchlist != watchlistItems { watchlistItems = watchlist }
        savedLoad?.cancel()
        savedLoad = nil
        savedRows = nil
        keptContinue = nil
        savedHome = nextSavedHome
        drawSavedWhenDecoded({})
        refilter()
    }

    /// Whether two states draw the same page: both empty, or the same rows of the same titles.
    static func sameRows(_ lhs: Loadable<[MediaRow]>, _ rhs: Loadable<[MediaRow]>) -> Bool {
        if case .empty = lhs, case .empty = rhs { return true }
        return lhs.loadedValue.map { $0 == rhs.loadedValue } ?? false
    }

    /// Hide-Watched emptied a surface that did have content (AUD-06) — vs genuinely no content.
    static func isFilteredToEmpty(rawRows: [MediaRow], visible: [MediaRow], hideWatched: Bool) -> Bool {
        visible.isEmpty && hideWatched && !rawRows.flatMap(\.items).isEmpty
    }
}

/// Home — the personalized landing: trending / popular / top-rated rows.
/// Continue Watching + AI "you might also like" arrive with M4/M5.
struct HomeView: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: HomeModel?
    @State private var libraryGate = LibraryRevisionGate()
    @State private var continueGate = LibraryRevisionGate()

    /// atlas's ranking for Home's billboard, once atlas can rank or has ranked before; nil draws it from a row.
    private var ranking: FeaturedRanking? {
        let ranking = FeaturedRanking(surface: .home, app: app)
        return ranking.base != nil || ranking.hasKept ? ranking : nil
    }

    /// Per-row infinite-scroll source — every curated row pages, filtered the same way the model filters
    /// the first page. Trending especially: it is the only "what's hot now" shelf, and a heavy Hide-Watched
    /// user can lose most of a page to filtering, leaving a stunted rail that reads as broken.
    private func pager(for row: MediaRow) -> ((Int) async throws -> [MediaItem])? {
        let app = self.app
        // Page 2 carries the same service scope as page 1 (`HomeDiscoveryCatalog.homePageRequest`) — otherwise
        // scrolling a scoped row silently widens it back out to everything.
        if let request = HomeDiscoveryCatalog.homePageRequest(rowID: row.id, providerIDs: myServices.providerIDs) {
            return app.pagedSource { try await app.discovery.page(request, page: $0) }
        }
        // Recipe rows are the TV's own Home rows (`homeRecipeRows`).
        guard row.id.hasPrefix("recipe-"),
              let recipe = RecipeCatalog.recipe(id: String(row.id.dropFirst("recipe-".count))) else { return nil }
        return app.pagedSource { try await app.discovery.discover(recipe.query, page: $0) }
    }

    /// The user's picked services, resolved against the country each was picked in (SVC-2) — so a service
    /// added from another country gets its own tile rather than silently disappearing. Empty until they pick
    /// some (or while the directory loads) — the shelf hides rather than showing an empty rail.
    private var myServices: [ServiceDirectory.Resolved] {
        app.serviceCatalog.myServices(app.preferences)
    }

    var body: some View {
        Group {
            if let model {
                VStack(spacing: 0) {
                LoadableView(
                    state: model.state,
                    emptyMessage: model.filteredToEmpty
                        ? "Everything here is watched. Turn off Hide Watched to see it."
                        : MetadataOnboarding.message(for: app.activeProfile.mode),
                    emptyActionLabel: model.filteredToEmpty
                        ? "Turn off Hide Watched" : MetadataOnboarding.primaryLabel(for: app.activeProfile.mode),
                    emptyAction: model.filteredToEmpty
                        ? { app.preferences.setHideWatched(false); Task { await model.load() } }
                        : {
                            MetadataOnboarding.primaryAction(for: app.activeProfile.mode, router: router)
                        },
                    secondaryActionLabel: model.filteredToEmpty
                        ? nil : MetadataOnboarding.secondaryLabel(for: app.activeProfile.mode),
                    secondaryAction: model.filteredToEmpty ? nil : {
                        MetadataOnboarding.secondaryAction(for: app.activeProfile.mode, router: router)
                    },
                    retry: { retryTask() },
                    loadingContent: AnyView(homeSkeleton),
                    content: { rows in
                        let ranking = model.kidsAtlas == nil ? self.ranking : nil
                        // The row the billboard is drawn from, dropped from the shelves below so it isn't shown
                        // twice. atlas's ranking is a pool of its own, so with it every row stays a shelf.
                        let heroRowID = ranking == nil ? Self.heroRow(from: rows)?.id : nil
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                // Kept OUT of the LazyVStack so the billboard isn't recycled while its bottom fade
                                // is still on screen (a LazyVStack culls a mostly-scrolled-off child, making the
                                // billboard vanish mid-fade).
                                if !model.kidsShelves.isEmpty {
                                    HomeKidsHero(model: model)
                                } else if let ranking {
                                    // Until atlas answers: the slides it picked last time, else the row the
                                    // billboard would otherwise be drawn from.
                                    let fallback = Self.heroRow(from: rows)?.items ?? []
                                    FeaturedHero(images: app.images,
                                                 load: { let kept = ranking.kept().items; return kept.isEmpty ? fallback : kept },
                                                 surfaceKey: "home", maxItems: 40, ranking: ranking,
                                                 newEpisode: app.newEpisodes.first)
                                        .equatable().id("home")
                                        .task { app.releaseFeaturedSurfaces(prefix: "home", keeping: "home") }
                                } else if let featured = Self.heroRow(from: rows) {
                                    // 40, matching the Browse tabs: Home was the only surface left on the
                                    // default 8, so its billboard looped after eight slides while Movies and
                                    // Series carried on to forty. The source row already holds ~100, so this
                                    // costs no extra request — it just stops truncating so early.
                                    //
                                    // Identified by the row it is built from, and caching under that row's own
                                    // key. Home paints its core rows first and inserts the personalized ones a
                                    // moment later, so WHICH row `heroRow` picks changes after the first paint.
                                    // Without an identity the hero keeps the `.task` it ran — and the items it
                                    // cached — back when Trending was the only candidate, so the billboard went
                                    // on showing Trending for the rest of the session while the "Because you
                                    // watched" row it was supposed to be sat directly beneath it.
                                    FeaturedHero(images: app.images, load: { featured.items },
                                                 surfaceKey: "home-\(featured.id)", maxItems: 40,
                                                 newEpisode: app.newEpisodes.first)
                                        .equatable().id(featured.id)
                                        .task(id: featured.id) {
                                            app.releaseFeaturedSurfaces(prefix: "home", keeping: "home-\(featured.id)")
                                        }
                                }
                                LazyVStack(alignment: .leading, spacing: 40) {
                                    if !model.continueItems.isEmpty {
                                        ContinueWatchingRow(items: model.continueItems,
                                                            onDismiss: { _ in model.refilter() })
                                    }
                                    // What the followed titles brought; each leaves once opened or played.
                                    HomeFollowRow()
                                    // Below Continue Watching (which is what you can watch NOW) and above
                                    // everything else, because a download is the one thing on this page
                                    // with a clock on it. Absent whenever the queue is empty.
                                    HomeDownloadsShelf()
                                    if !model.watchlistItems.isEmpty {
                                        PosterRow(title: "Your Watchlist",
                                                  heading: .fixed("shelf.your_watchlist", "Your Watchlist"),
                                                  items: model.watchlistItems,
                                                  images: app.images, owned: true)
                                    }
                                    // The followed series' schedule, from den-atlas: what airs in the next seven
                                    // days, then the seasons starting within a month. Absent when there is none.
                                    HomeAiringRows()
                                    // Entry into each picked service's catalog (SVC-1). A NAVIGATION shelf of
                                    // brand tiles, not a curated content row — so Home stays curated
                                    // (ADDON-01) while still answering "just let me go look at HBO". Type-
                                    // agnostic on purpose: "what's on HBO" cuts across Movies/Series, so
                                    // making the user pick a type first would be backwards. Hidden until the
                                    // region directory resolves at least one picked service.
                                    if !myServices.isEmpty {
                                        ServiceRow(services: myServices, images: app.images)
                                    }
                                    ForEach(rows.filter { $0.id != heroRowID }) { row in
                                        PosterRow(title: row.title, heading: row.heading,
                                                  items: row.items, images: app.images,
                                                  loadMore: pager(for: row),
                                                  caption: HomeArrivals.caption(for: row, services: model.comingServices))
                                    }
                                    ForEach(model.kidsShelves) { shelf in
                                        PosterRow(title: shelf.row.title, heading: shelf.row.heading, items: [],
                                                  images: app.images, initialLoader: shelf.pages)
                                    }
                                    HomeAddonCatalogShelves()
                                    // DT-K — the endless, taste-ordered category tail. In a LazyVStack, only rows
                                    // near the viewport realize, so these self-loading rows cost nothing until
                                    // scrolled to (vertical infinite scroll). PosterRow gates the loaded pages
                                    // itself, so the fetch is passed raw (no double discoveryVisible pass).
                                    ForEach(model.catalog) { cat in
                                        PosterRow(title: cat.title, items: [], images: app.images,
                                                  initialLoader: model.catalogFetch(for: cat), primaryGenre: DiscoveryRowFactory.primaryGenre(for: cat))
                                    }
                                }
                                // Up into the billboard's faded foot; a Kid's Home without reviewed rows has none.
                                .padding(.top, model.kidsAtlas != nil && model.kidsShelves.isEmpty ? 0 : -300)
                            }
                            .padding(.bottom, 40)
                        }
                    }
                )
                }
            } else {
                ProgressView()
                    .accessibilityLabel("Loading")
            }
        }
        .accessibilityIdentifier(AppTab.home.accessibilityID)
        .countsRenders("HomeView")
        // Keep the model across a detail pop (so FocusMemoryRow keeps its focus); only build it
        // once here.
        .task {
            if model == nil { model = HomeModel.live(app: app) }
            await model?.load()
        }
        // Rebuild against the current discovery when a new TMDB key is applied (UX-03).
        .onChange(of: app.discoveryReloads) { _, _ in
            model = HomeModel.live(app: app)
            Task { await model?.load() }
        }
        // The service directory resolves after first paint and changes in Settings. In either case, re-fetch the
        // four curated rows and service releases together in one pass while leaving the rest of the page as it is.
        .onChange(of: myServices.map(\.id)) { _, _ in
            Task { await model?.refreshForServices() }
        }
        // The follows row is reconciled when Home opens, when the follows change and on coming back to the
        // foreground; never on a timer. The profile is part of the key: its policy decides what the row may show.
        .task(id: "\(app.activeProfile.identity.rawValue):"
              + app.preferences.follows.keys.sorted().joined(separator: ",")) { await app.followUpdates.reconcile(app) }
        .task(id: "\(app.activeProfile.runtimeAuthorityID):\(app.addonRevision)") {
            await app.refreshAddonReadCatalogs()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await app.followUpdates.reconcile(app) } }
        }
        // New release dates can keep a caught-up series on Continue Watching, or let one go.
        .onChange(of: app.followedAiring) { _, _ in model?.refilter() }
        // Persist Continue Watching in its `leadingNew` display order so the next launch paints the same order.
        .onChange(of: app.newEpisodes) { _, episodes in
            guard let model, !model.continueItems.isEmpty else { return }
            let ordered = ContinueItem.leadingNew(model.continueItems, new: Set(episodes.map(\.identifier)))
            model.keepContinue(ordered)
        }
        .onChange(of: app.library.presentationRevision) { _, _ in
            model?.presentationAuthorityChanged(savedHome: app.activeProfile.savedHome)
        }
        // Re-apply hide filters on return without removing anything live mid-screen.
        .onAppear {
            // Library writes (tracker and shared-log pulls land after first paint) re-filter Home's copied rows now
            // if Home is on screen, else when it is next shown (`LibraryRevisionGate`), followed outside `body`.
            libraryGate.follow(revision: { [app] in app.library.contentRevision },
                               playerShown: { [router] in router.playRoute != nil }, refilter: { model?.refilter() })
            libraryGate.appeared()
            continueGate.follow(revision: { [app] in app.watchedProjection.continueRevision },
                                playerShown: { [router] in router.playRoute != nil }, refilter: { model?.refilter() })
            continueGate.appeared()
            model?.onScreen = true
            model?.refilter()
        }
        .onDisappear { libraryGate.disappeared(); continueGate.disappeared(); model?.onScreen = false }
    }

    private func retryTask() {
        Task { await model?.load() }
    }
}

/// Home's Coming up row, in a view of its own so a new-episode pass redraws this row and not the whole page. Each
/// card's menu removes its series the way Continue Watching's does: the same dismissal, until it is watched again.
private struct HomeAiringRows: View {
    @Environment(AppModel.self) private var app
    @Environment(\.locale) private var locale

    var body: some View {
        let row = app.comingUpRow(locale: locale)
        if !row.items.isEmpty {
            PosterRow(title: "Coming Up", heading: .fixed("shelf.coming_up", "Coming Up"),
                      items: row.items, images: app.images, owned: true,
                      menu: { item in
                          UIMenu(children: [
                              UIAction(title: AppLocalization.string("Remove from Coming Up", locale: locale),
                                       image: UIImage(systemName: "eye.slash")) { _ in
                                  app.episodeProgress.dismiss(item.identifier)
                                  // The pass reads the dismissal back: off Coming up and every announcement.
                                  Task { await app.checkNewEpisodes() }
                              },
                          ])
                      },
                      caption: { row.captions[$0.identifier] })
        }
    }
}

/// Home's downloads shelf, in a view of its own so the download poll's status changes redraw this shelf and not the
/// whole page.
private struct HomeDownloadsShelf: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let downloading = app.canManageDownloads ? app.downloads.pending : []
        if !downloading.isEmpty {
            DownloadsRow(entries: downloading)
        }
    }
}
