import DenKit
import SwiftUI

enum BrowseKind: String {
    case movies, series
    var mediaType: MediaType { self == .movies ? .movie : .tv }
    var title: String { self == .movies ? "Movies" : "Series" }
}

/// A Browse row's identity + how to fetch its posters, built entirely from LOCAL data (no network) so
/// every header can paint on frame 1 (UX-09). `loader` fetches page `n` (page 1 = the initial strip); it
/// runs per-row, in parallel, when the row appears — a slow or failing one never holds up its neighbours.
struct BrowseRowDef: Identifiable {
    let id: String
    let title: String
    var heading: ShelfHeading? = nil
    var owned = false
    /// A genre shelf admits only titles whose resolved primary genre is this id.
    var primaryGenre: Int?
    let loader: (Int) async throws -> [MediaItem]
}

@MainActor
@Observable
final class BrowseModel {
    /// The row DEFINITIONS (headers + per-row loaders) for the network rows — Popular · "Because you watch
    /// <Genre>" · subgenre/mood. Built locally so it paints immediately; each row self-loads its posters.
    var state: Loadable<[BrowseRowDef]> = .loading

    /// Continue Watching for this facet only (movies on Movies, episodes on Series).
    var continueItems: [ContinueItem] = []
    /// The watchlist for this facet ("Your Watchlist") — the user's own picks, local + never
    /// availability-filtered, so it renders
    /// instantly and updates live (add/remove) rather than self-loading like the network rows.
    var myListItems: [MediaItem] = []

    private let kind: BrowseKind
    private let discovery: any Discovery
    private let library: LibraryModel
    private let preferences: UserPreferences
    /// Continue Watching, built off the main thread (`WatchedProjection`); the newest ask wins.
    private let projection: WatchedProjection
    @ObservationIgnored private var continueTask: Task<Void, Never>?
    @ObservationIgnored private var continueGeneration = 0
    /// The feature-store index (DT-E), read LAZILY — it loads async after launch, so a Browse tab shown during
    /// the load must pick it up when its rows stream in, not capture `nil` at init. nil until bundled/synced;
    /// drives the subgenre/mood category rows.
    private let index: () -> IndexAccess
    private let personalizationRecords: () -> [LibraryRecord]
    /// The TMDB provider ids of the household's picked services, read when a row FETCHES rather than captured
    /// here — the service directory resolves after first paint, so a value read at init is empty on a cold
    /// launch. Row definitions are built once and synchronously, so the closure is what keeps the scope current.
    private let servicedProviderIDs: () -> [Int]
    init(kind: BrowseKind, discovery: any Discovery, library: LibraryModel, preferences: UserPreferences,
         episodeProgress: EpisodeProgressStore, projection: WatchedProjection? = nil,
         index: @escaping () -> IndexAccess = { .none },
         personalizationRecords: (() -> [LibraryRecord])? = nil,
         servicedProviderIDs: @escaping () -> [Int] = { [] }) {
        self.kind = kind
        self.discovery = discovery
        self.library = library
        self.preferences = preferences
        self.projection = projection ?? WatchedProjection(episodes: episodeProgress, library: library)
        self.index = index
        self.personalizationRecords = personalizationRecords ?? { library.allActiveRecords }
        self.servicedProviderIDs = servicedProviderIDs
    }

    private var hasLoaded = false

    func load() async {
        // Re-entry: refresh the library + recompute the local rows (so a title you just watched updates in
        // Continue Watching / My List), but keep the network row definitions — the rows self-refresh.
        // Appearing already recomputed them (`onAppear`), and a library the refresh changes does so again through the
        // view's `LibraryRevisionGate`.
        guard !hasLoaded else { await library.refresh(); return }
        state = .loading
        await library.refresh()
        recomputeLocalRows()
        // Headers now: the row definitions are pure LOCAL data (the genre list from taste, the subgenre and
        // mood names from the taxonomy already fetched at launch), so they render on frame 1 without
        // awaiting a single item fetch (UX-09 AC1).
        // Each row then loads its own posters in parallel (see PosterRow.initialLoader).
        hasLoaded = true
        state = .loaded(rowDefinitions())
        // Whole-tab safety net (does NOT gate the headers above): the rows fail-soft individually, but if the
        // discovery spine can't load at all AND there's nothing local to show, surface the onboarding / Retry
        // instead of a wall of hidden rows. Fire-and-forget so first paint never waits on it. It waits for
        // Continue Watching, which counts as local content.
        Task {
            await self.continueTask?.value
            await self.probeSpine()
        }
    }

    /// The network row definitions — Popular, personalized genre rows, and index subgenre/mood rows. PURE +
    /// synchronous over what is already in hand (taste, and the taxonomy fetched at launch): produced without
    /// awaiting any item loader, so the caller can paint headers immediately. The loaders fetch each row's
    /// posters later, in parallel.
    func rowDefinitions() -> [BrowseRowDef] {
        let type = kind.mediaType
        let discovery = self.discovery
        // The tab's leading shelves, shared with the phone (`HomeDiscoveryCatalog.browseSpecs`): Popular, Trending,
        // New Releases, Top Rated and Upcoming/Coming Soon, each scoped to this tab's type.
        //
        // The service scope is read ONCE here rather than per fetch. That is safe in a way it would not be on
        // Home: these definitions are built synchronously, and a tab is entered after launch — by which time the
        // directory has resolved — whereas Home's spine is fetched during the first paint. A new TMDB key or a
        // changed key rebuilds this model anyway (`app.discoveryReloads`).
        var defs = HomeDiscoveryCatalog.browseSpecs(for: type, providerIDs: servicedProviderIDs()).map { spec in
            BrowseRowDef(id: spec.id, title: spec.heading.fallback, heading: spec.heading) { page in
                try await discovery.page(spec.request, page: page)
            }
        }
        defs.append(contentsOf: genreDefinitions(type))
        defs.append(contentsOf: catalogDefinitions(type))  // DT-K: the deep, endless tail
        return defs
    }

    private var hiddenGenres: Set<Int> { preferences.excludedGenreIDs }

    /// DT-K — the deep, endless category tail (`BrowseCatalog.tail`), without the taste rows' genres or a hidden
    /// genre. Each row is built by the shared factory.
    private func catalogDefinitions(_ type: MediaType) -> [BrowseRowDef] {
        let index = index()
        let cats = BrowseCatalog.tail(
            for: type, records: personalizationRecords(), labels: index.labels, hiddenGenres: hiddenGenres,
            subgenres: index.taxonomy.subgenres, moods: index.taxonomy.moods,
            minYear: preferences.minReleaseYear, currentYear: DiscoveryRowFactory.currentYear)
        return cats.map { cat in
            BrowseRowDef(id: cat.id, title: cat.title, heading: cat.heading,
                         primaryGenre: DiscoveryRowFactory.primaryGenre(for: cat),
                         loader: DiscoveryRowFactory.loader(for: cat, discovery: discovery, atlas: index.atlas))
        }
    }

    /// "Because you watch <Genre>" rows (`BrowseCatalog.genreRows`). Each loader pages that genre — atlas's
    /// filter first, TMDB discover behind it.
    private func genreDefinitions(_ type: MediaType) -> [BrowseRowDef] {
        let index = index()
        let discovery = self.discovery
        return BrowseCatalog.genreRows(for: type, records: personalizationRecords(), labels: index.labels,
                                       hiddenGenres: hiddenGenres).compactMap { cat in
            guard case .discover(let query) = cat.source, let id = query.genres.first else { return nil }
            let feed = AtlasFilterFeed(query: query, atlas: index.atlas) {
                try await discovery.discover(genreID: id, mediaType: type, page: $1)
            }
            return BrowseRowDef(id: cat.id, title: cat.title, heading: cat.heading,
                                primaryGenre: id) { page in try await feed.page(page) }
        }
    }

    private var hasLocalContent: Bool { !myListItems.isEmpty || !continueItems.isEmpty }

    /// Whole-tab fallback. The rows self-load and fail-soft on their own, so this only steps in when the
    /// discovery spine (Popular) can't load AT ALL and there's no local content to fill the tab: a missing/
    /// rejected TMDB key → the onboarding empty state (Add-key CTA); a transport error → Retry. A single
    /// cheap probe; the Popular row fetches its own page in parallel.
    func probeSpine() async {
        guard !hasLocalContent else { return }   // My List / Continue Watching already fill the tab
        // A restricted profile's TMDB spine is empty by design; its rows come from atlas, so an empty Popular is
        // not a missing key.
        guard !discovery.restrictsToEligible else { return }
        do {
            let pop = try await popularItems(kind.mediaType)
            if pop.isEmpty, !hasLocalContent { state = .empty }
        } catch {
            state = DenErrorCopy.indicatesMissingKey(error) ? .empty : .failed(DenErrorCopy.listPageMessage(for: error))
        }
    }

    private func popularItems(_ type: MediaType) async throws -> [MediaItem] {
        (kind == .movies ? try await discovery.movies(.popular, page: 1)
                         : try await discovery.series(.popular, page: 1)).items
    }

    /// Recompute the LOCAL rows (load + on every re-appearance), so Continue Watching progress and My List
    /// membership reflect a title you just watched / added — and newly-unavailable titles drop on return.
    /// Continue Watching is built off the main thread and lands when ready; an older answer never replaces a newer.
    func recomputeLocalRows() {
        let type = kind.mediaType
        // A new model draws the row as last projected straight away; the fresh one replaces it when it lands.
        if continueItems.isEmpty { continueItems = projection.lastContinueItems(mediaType: type) }
        continueGeneration &+= 1
        let generation = continueGeneration
        continueTask = Task { [weak self, projection] in
            let items = await projection.continueItems(mediaType: type)
            guard let self, generation == continueGeneration, items != continueItems else { return }
            continueItems = items
        }
        // Every return asks again; an unchanged answer is not written, which would redraw the whole tab.
        let mine = library.watchlist.filter { $0.id.mediaType == type }.map(\.displayItem)
        if mine != myListItems { myListItems = mine }
    }

    /// Kept for the view's on-appear hook (name preserved): recompute the local rows.
    func refilter() { recomputeLocalRows() }
}

/// Movies / Series — grouped, personalized rows (no second-level menu, so the top nav
/// stays reachable and content isn't pushed down).
struct BrowseView: View {
    let kind: BrowseKind
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @State private var model: BrowseModel?
    @State private var libraryGate = LibraryRevisionGate()
    /// Catalog rows from installed `catalog` addons (ADDON-01). Loaded off the initial-paint path — a slow
    /// or down addon must never delay the genre rows — so they stream in one-by-one as each resolves.
    @State private var catalogRows: [AddonCatalogRow] = []
    @State private var didLoadCatalogs = false

    /// Row skeleton while the tab's first rows load — the eventual layout (titled poster strips) so the tab
    /// reads as "content loading" with its chrome up, not a bare spinner (UX-09). Mirrors Home's skeleton.
    private var browseSkeleton: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 40) {
                ForEach(0..<4, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 12) {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(.white.opacity(0.08)).frame(width: 260, height: 26).padding(.leading, 8)
                        HStack(spacing: 40) {
                            ForEach(0..<6, id: \.self) { _ in PosterSkeleton(width: 220, height: 330) }
                        }
                        .padding(.horizontal, 8)
                    }
                }
            }
            .padding(.vertical, 40)
        }
        .accessibilityHidden(true)
    }

    var body: some View {
        Group {
            if let model {
                LoadableView(
                    state: model.state,
                    emptyMessage: MetadataOnboarding.message(for: app.activeProfile.mode),
                    emptyActionLabel: MetadataOnboarding.primaryLabel(for: app.activeProfile.mode),
                    emptyAction: {
                        MetadataOnboarding.primaryAction(for: app.activeProfile.mode, router: router)
                    },
                    secondaryActionLabel: MetadataOnboarding.secondaryLabel(for: app.activeProfile.mode),
                    secondaryAction: {
                        MetadataOnboarding.secondaryAction(for: app.activeProfile.mode, router: router)
                    },
                    retry: { Task { await model.load() } },
                    loadingContent: AnyView(browseSkeleton),
                    content: { defs in
                        let ranking = FeaturedRanking(surface: kind == .movies ? .movies : .series, app: app)
                        let ranked = ranking.base != nil || ranking.hasKept
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                // Billboard as atlas ranks it, else from the leading catalog row ("Trending
                                // Everywhere") — an infinite trailer carousel at the top, like Home. Kept OUT of the
                                // LazyVStack so it isn't recycled while its bottom fade is still on screen (a
                                // LazyVStack culls a mostly-scrolled-off child).
                                if ranked, ranking.hasKept || !catalogRows.isEmpty {
                                    // Until atlas answers: the slides it picked last time, else that catalog row.
                                    let fallback = catalogRows.first?.items ?? []
                                    FeaturedHero(images: app.images,
                                                 load: { let kept = ranking.kept().items; return kept.isEmpty ? fallback : kept },
                                                 surfaceKey: kind == .movies ? "movies" : "series",
                                                 maxItems: 40, ranking: ranking)
                                        .equatable()
                                        .id("ranked")
                                } else if !ranked, let trending = catalogRows.first {
                                    FeaturedHero(images: app.images, load: { trending.items },
                                                 surfaceKey: kind == .movies ? "movies" : "series",
                                                 maxItems: 40)   // effectively "all of Trending Everywhere"
                                        .equatable()
                                        .id(trending.id)
                                }
                                LazyVStack(alignment: .leading, spacing: 40) {
                                    if !model.continueItems.isEmpty {
                                        ContinueWatchingRow(items: model.continueItems,
                                                            onDismiss: { _ in model.recomputeLocalRows() })
                                    }
                                    // The user's own saved titles, high up (same slot as Home): this used to
                                    // sit after "Popular on TMDb", which lands below every addon catalog row
                                    // — far enough down to read as "the tab doesn't show my watchlist".
                                    // Local + owned, so it renders instantly and updates live.
                                    if !model.myListItems.isEmpty {
                                        PosterRow(title: "Your Watchlist",
                                                  heading: .fixed("shelf.your_watchlist", "Your Watchlist"),
                                                  items: model.myListItems,
                                                  images: app.images, owned: true)
                                    }
                                    // Catalog-addon rows — "Trending Everywhere" leads and is kept as a row
                                    // even though it also seeds the billboard above (Netflix's hero + row).
                                    ForEach(catalogRows) { row in
                                        // Paged when the catalog declared `skip` — these rows used to stop at
                                        // the addon's first response (~99 items), which reads as "that's all
                                        // there is on Netflix". Rows without the extra stay single-response.
                                        PosterRow(title: row.title, heading: row.heading,
                                                  items: row.items, images: app.images,
                                                  loadMore: row.loadMore)
                                    }
                                    // The addon rows are den-atlas's JustWatch / Movie of the Night data: one
                                    // credit under the block, pulled up to sit as close under the last row as
                                    // ServiceRow's does. A ranked billboard already carries it at the top.
                                    if !ranked, !catalogRows.isEmpty {
                                        JustWatchCredit(withMovieOfTheNight: true)
                                            .padding(.leading, 8)
                                            .padding(.top, -28)
                                    }
                                    // Network rows: header up now, each self-loads its posters (UX-09).
                                    // The deep catalog renders in this LazyVStack, which only realizes rows near
                                    // the viewport — so the hundreds of self-loading rows cost nothing until
                                    // scrolled to (vertical infinite scroll, no manual windowing needed).
                                    ForEach(defs) { def in
                                        PosterRow(title: def.title, heading: def.heading, items: [], images: app.images,
                                                  initialLoader: def.loader, owned: def.owned,
                                                  primaryGenre: def.primaryGenre)
                                    }
                                }
                                .padding(.top, -300)
                            }
                            // .bottom, not .vertical: a top inset here pushed the whole Movies/Series stack
                            // 40pt below Home's, so the billboard and its first row sat lower than on Home
                            // for no reason anyone chose. Home has only ever padded the bottom.
                            .padding(.bottom, 40)
                        }
                    }
                )
            } else {
                ProgressView()
                    .accessibilityLabel("Loading")
            }
        }
        .accessibilityIdentifier(kind == .movies ? AppTab.movies.accessibilityID : AppTab.series.accessibilityID)
        .countsRenders("BrowseView")
        .task {
            if model == nil {
                model = BrowseModel(kind: kind, discovery: app.discovery,
                                    library: app.library, preferences: app.preferences,
                                    episodeProgress: app.episodeProgress, projection: app.watchedProjection,
                                    index: { app.indexAccess },
                                    personalizationRecords: { app.discoveryRecords },
                                    servicedProviderIDs: {
                                        app.serviceCatalog.myServices(app.preferences).providerIDs
                                    })
            }
            await model?.load()
        }
        .task {
            // Separate, non-blocking: never gate the genre rows on a (possibly slow) addon. Rows stream in
            // as each catalog resolves; runs once per view lifetime (a cancelled partial load retries).
            guard !didLoadCatalogs else { return }
            catalogRows = []
            let provider = AddonCatalogProvider(store: app.addonStore, clients: app.addonClients,
                                                registry: app.addonRegistry, metadataCache: app.titleMetadata)
            for await row in provider.rowStream(type: kind.mediaType) {
                // Insert at the manifest-order slot (rows resolve out of order) so "Trending Everywhere"
                // leads regardless of which catalog's fetch finishes first.
                // Gate the row here (once, off the render path): PosterRow no longer filters in `body`, so a
                // hidden genre/language/watched title must be dropped now rather than per-render.
                let gated = AddonCatalogRow(id: row.id, title: row.title, heading: row.heading,
                                            serviceIDs: row.serviceIDs,
                                            items: app.discoveryVisible(row.items),
                                            loadMore: row.loadMore, order: row.order)
                let idx = catalogRows.firstIndex { $0.order > gated.order } ?? catalogRows.count
                catalogRows.insert(gated, at: idx)
            }
            didLoadCatalogs = true
        }
        // Rebuild against the current discovery when a new TMDB key is applied (UX-03).
        .onChange(of: app.discoveryReloads) { _, _ in
            model = BrowseModel(kind: kind, discovery: app.discovery,
                                library: app.library, preferences: app.preferences,
                                episodeProgress: app.episodeProgress, projection: app.watchedProjection,
                                index: { app.indexAccess },
                                personalizationRecords: { app.discoveryRecords },
                                servicedProviderIDs: {
                                    app.serviceCatalog.myServices(app.preferences).providerIDs
                                })
            Task { await model?.load() }
        }
        // Re-apply hide filters on return without removing anything live mid-screen.
        .onAppear {
            // Tracker and shared-log pulls finish after first paint; rebuild Movies/Series' copied library rows
            // when published — the same hook Home uses, so a write that settles while this tab is on screen
            // doesn't need a second visit either. Off screen or under the player it waits (`LibraryRevisionGate`).
            // Every write reaches the library through a refresh that publishes `contentRevision` (#213's settling
            // write included), so there is nothing to re-read on appearance. Followed outside `body`, so a write
            // while this tab is hidden redraws nothing here.
            libraryGate.follow(revision: { [app] in app.library.contentRevision },
                               playerShown: { [router] in router.playRoute != nil },
                               refilter: { model?.refilter() })
            libraryGate.appeared()
            model?.refilter()
        }
        .onDisappear { libraryGate.disappeared() }
    }
}
