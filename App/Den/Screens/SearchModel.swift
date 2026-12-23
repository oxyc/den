import DenKit
import SwiftUI

@MainActor
@Observable
final class SearchModel {
    struct PageFailure: Equatable {
        let page: Int
        let message: String
    }

    private struct ApprovedLookupContext: Equatable {
        let generation: Int
        let query: String
    }

    /// Starts searches from its own edits — typed, dictated or set by a deep link — so no view has to watch it.
    var query = "" { didSet { if query != oldValue { queryChanged(from: oldValue) } } }
    var destination: Destination = .titles
    var presentsFilters = false
    var selectedFacets: [SearchFacet] = []
    var scope: SearchScope = .all
    var state: Loadable<[SearchItem]> = .empty
    /// True when the last load hit a missing/rejected TMDB key. The search empty state is overloaded
    /// (idle / no-results), so the view uses this to show the "Add TMDB key" onboarding instead of
    /// "No results" — search inherently needs a key.
    var needsKey = false
    /// Set by the view: warms the given items' poster images through Nuke's shared pipeline. Awaited before
    /// the popular→suggestions swap so the personalized grid doesn't flash a second wave of blank cards
    /// (that double image-load was the "search is slow" churn).
    var warmPosters: ((_ items: [MediaItem]) async -> Void)?
    var activeGenre: Genre?
    /// The active recipe category (DT-A), mutually exclusive with `activeGenre`.
    var activeRecipe: Recipe?
    /// The "Your Suggestions" feed is open — an infinite-scroll popular/top-rated feed, the default landing
    /// category. Mutually exclusive with `activeGenre`/`activeRecipe`.
    var activeSuggestions = false
    /// Accumulated browse results (with their ids, so a page is checked and appended alone) + paging cursor
    /// (infinite scroll). Shared by genre + recipe browse.
    private var genreResults: [SearchItem] = []
    private var genreIDs: Set<MediaIdentifier> = []
    /// Moves whenever `state`'s results are replaced rather than extended (`SearchResultsSlice`,
    /// `FocusMemoryGrid.growing`). Not observed: it only moves with `state`. `browseGeneration`: the browse's own.
    @ObservationIgnored var resultsGeneration = 0
    @ObservationIgnored private var browseGeneration = 0
    private var genrePage = 0
    private var genreExhausted = false
    var pageFailure: PageFailure?
    /// The `browseID` whose page fetch is in flight. Keyed to the browse (not a bare flag) so a load that was
    /// abandoned by `resetBrowse` can't block the new browse's first page while it winds down.
    private var pagingBrowseID: Int?
    /// Cap on TMDB pages fetched per reach-end. Normally one page adds cards and the loop stops; the cap only
    /// bites when consecutive pages filter entirely to watched/hidden titles — bounding the catch-up so it's a
    /// few requests, not a burst, before yielding back to the scroll.
    private static let maxPagesPerLoad = 3
    /// Bumped on each explore/exploreRecipe; a late page only applies if the browse hasn't changed since.
    var browseID = 0   // bumped on every category/recipe/scope switch; the view scrolls to top on change

    /// DT-I — a PURE attribute query ("spanish series") browses like a category: this holds its discover query
    /// so the paginated, infinite-scroll browse machinery serves it — from atlas's filter over the whole corpus,
    /// TMDB discover behind it (`browseFeed`). nil for text/theme queries, which take the normal search path.
    var activeFacetQuery: DiscoverQuery?

    let discovery: any Discovery
    let preferences: UserPreferences
    let library: LibraryModel
    let approvedTitleIDs: () -> Set<MediaIdentifier>
    private let resolveApprovedTitle: (MediaIdentifier) async -> MediaItem?
    private let reco: RecoPipeline
    var searchTask: Task<Void, Never>?
    /// The pending select-on-focus load. Readable so a test can await it rather than race its debounce.
    private(set) var focusTask: Task<Void, Never>?
    /// Bumped per search so a slow out-of-order response can't overwrite a newer query.
    var generation = 0
    /// Exact-approved personal matches merged beside Atlas search. Their origin is retained so revocation can remove
    /// one title without rebuilding or restarting the remote query, while a policy-eligible remote duplicate stays.
    var remoteResultIDs: Set<MediaIdentifier> = []
    var personalResultIDs: Set<MediaIdentifier> = []
    private(set) var approvedItems: [MediaIdentifier: MediaItem] = [:]
    private var resolvingApprovedTitles: [MediaIdentifier: ApprovedLookupContext] = [:]
    private(set) var approvalRefreshTask: Task<Void, Never>?
    /// What started the searches and how they went (`SearchModel+Timing`).
    @ObservationIgnored var input = SearchInput()

    /// The corpus, read lazily (the taxonomy and the dataset origin resolve async after launch). Drives the
    /// on-shelf genre check.
    private let index: () -> IndexAccess
    private let personalizationRecords: () -> [LibraryRecord]
    /// The paged source for the active genre, recipe or facet browse, built in `resetBrowse`: atlas's filter where
    /// atlas can express `activeQuery` (a genre, decade, country, language), TMDB discover otherwise and whenever
    /// atlas does not answer. nil for the suggestions feed.
    private var browseFeed: AtlasFilterFeed?

    init(discovery: any Discovery, preferences: UserPreferences, reco: RecoPipeline = RecoPipeline([]),
         library: LibraryModel = LibraryModel(store: InMemoryLibraryStore()),
         index: @escaping () -> IndexAccess = { .none },
         personalizationRecords: (() -> [LibraryRecord])? = nil,
         approvedTitleIDs: (() -> Set<MediaIdentifier>)? = nil,
         resolveApprovedTitle: ((MediaIdentifier) async -> MediaItem?)? = nil) {
        self.discovery = discovery
        self.preferences = preferences
        self.reco = reco
        self.library = library
        self.approvedTitleIDs = approvedTitleIDs ?? { [] }
        self.resolveApprovedTitle = resolveApprovedTitle ?? { id in await library.resolveDisplay?(id) }
        self.index = index
        self.personalizationRecords = personalizationRecords ?? { library.allActiveRecords }
    }

    /// The rail's chips as last built (`SearchModel+Rail`).
    let chipsMemo = Derived<ChipsKey, [Genre]>()
    let recipeChipsMemo = Derived<SearchScope, [Recipe]>()

    /// The library's titles as recommendation seeds, taken again only once the library has changed: opening
    /// Search, and every return to the suggestions feed, asked for them, and each ask copied every record.
    private var seedIDs: [MediaIdentifier] {
        seedsMemo(library.contentRevision) { _ in personalizationRecords().map(\.id) }
    }
    private let seedsMemo = Derived<Int, [MediaIdentifier]>()

    /// A text query is active (≥2 chars) → show search results instead of browse — UNLESS it's a pure attribute
    /// query ("spanish series"), which browses (infinite scroll) via `activeFacetQuery`.
    var isSearchingText: Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return false }
        if destination == .people { return true }
        let fq = FacetQuery.parse(trimmed)
        return !(fq.hasStrongFacet && fq.leftover.isEmpty)   // pure facet ⇒ browse, not text-search
    }

    /// Per-keystroke: start the search at once and cancel the one it supersedes (last query wins), as Den Web does.
    /// Edits in one main-actor turn (a paste, dictation's provisional and final words) start one search: each earlier
    /// task is cancelled before it runs. Below 2 chars, fall back to recommendations rather than a blank grid.
    func queryChanged(from old: String = "") {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        input.note(old, query)
        // Dictation can deliver a provisional string and then the same words again; a trailing space does the same.
        guard trimmed != input.scheduled else { return }
        searchTask?.cancel()
        input.scheduled = trimmed.count >= 2 ? trimmed : nil
        guard trimmed.count >= 2 else {
            input.started = nil
            if destination == .people {
                generation += 1
                state = .empty
                return
            }
            if resumePicks(clearedFrom: old) { return }
            // Back to the default suggestions feed — but ONLY if it isn't already showing. Otherwise typing
            // the first character (e.g. "p") re-ran the whole heavy recommendations load (reset the grid,
            // refetched popular, re-kicked personalized recs) on every sub-2-char keystroke, stalling input.
            if !activeSuggestions { Task { await exploreSuggestions() } }
            return
        }
        if destination == .people {
            searchTask = Task { [weak self] in
                guard !Task.isCancelled else { return }
                await self?.timedRun()
            }
            return
        }
        let fq = FacetQuery.parse(trimmed)
        if fq.hasStrongFacet && fq.leftover.isEmpty {   // pure attribute query → infinite-scroll browse
            searchTask = Task { [weak self] in
                guard !Task.isCancelled else { return }
                await self?.startFacetBrowse(fq)
            }
            return
        }
        searchTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.timedRun()
        }
    }

    /// DT-I — a pure attribute query ("spanish series", "80s korean") browses with infinite scroll: atlas's
    /// filter (`country:ES`, `decade:1980`), TMDB discover when atlas does not answer. Auto-selects the
    /// Series/Movies scope when the query names the type; otherwise keeps the current scope (falling back to Movies).
    func startFacetBrowse(_ fq: FacetQuery) async {
        focusTask?.cancel()
        if let mt = fq.mediaType { scope = (mt == .tv ? .series : .movies) }   // reflect a detected type in the sidebar
        // The discover query (vote floor + non-fiction exclusions) is built in DenKit, and `resetBrowse` turns it
        // into atlas's filter; the current scope supplies the media type when the query didn't name one.
        activeFacetQuery = fq.discoverQuery(defaultMediaType: scope.mediaType)
        activeGenre = nil; activeRecipe = nil; activeSuggestions = false
        resetBrowse()
        await loadMoreGenre(initial: true)
    }

    /// Keep the results already on screen while a new query runs; the skeleton is only for a grid with
    /// nothing in it. Dropping to `.loading` on every keystroke-debounced search swapped the results grid
    /// out for the skeleton and back, tearing down its `UICollectionView` and rebuilding it — and a rebuilt
    /// grid re-asserts its remembered focus, pulling focus off the search field. On tvOS that lands
    /// mid-dictation and takes the recording with it.
    private func showLoadingIfNothingToKeep() {
        if case .loaded = state { return }
        state = .loading
    }

    func run() async {
        activeGenre = nil
        activeRecipe = nil
        activeSuggestions = false
        activeFacetQuery = nil
        pageFailure = nil
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { state = .empty; return }
        guard !peopleUnavailable else { state = .empty; return }
        remoteResultIDs = []
        personalResultIDs = []
        generation += 1
        let gen = generation
        showLoadingIfNothingToKeep()
        needsKey = false
        do {
            // Progressive: paint the results the moment TMDB names them, cards without a
            // poster yet, then repaint as the fused tail and each title's details land. Perceived latency is the
            // first hop, not the slowest request; the settled snapshot is the final list.
            var last: [SearchItem] = []
            var painted = false
            var receivedSnapshot = false
            for try await snapshot in searchSnapshots(trimmed) {
                guard gen == generation else { return }   // superseded by a newer query
                receivedSnapshot = true
                let remote = narrowedByPicks(filter(snapshot.items, settled: snapshot.settled))
                noteRemoteResults(remote, query: trimmed)
                last = narrowedByPicks(await mergePersonalMatches(into: remote, query: trimmed, generation: gen))
                if !last.isEmpty { replaceResults(last); painted = true }
                input.noteSnapshot(shown: !last.isEmpty, settled: snapshot.settled)
            }
            guard gen == generation else { return }
            // A restricted Atlas search can legitimately finish without yielding a batch. Exact approvals are
            // separate authority, so still search those ids once instead of treating an empty stream as final.
            if !receivedSnapshot {
                last = narrowedByPicks(await mergePersonalMatches(into: [], query: trimmed, generation: gen))
            }
            if last.isEmpty { state = .empty } else if !painted { replaceResults(last) }
        } catch {
            // Cancelled by the next keystroke, whose search has not started yet: leave the screen to it.
            guard gen == generation, !Task.isCancelled else { return }
            // Missing/rejected key → the onboarding empty state (the view reads `needsKey`), not a
            // "Couldn't load" that a Retry can't fix.
            if DenErrorCopy.indicatesMissingKey(error) {
                needsKey = true; state = .empty
            } else {
                state = .failed(DenErrorCopy.listPageMessage(for: error))
            }
        }
    }

    func explore(_ genre: Genre, fromFocus: Bool = false) async {
        guard destination == .titles else { return }
        if !fromFocus { focusTask?.cancel() }
        selectedFacets = []
        activeGenre = genre
        activeRecipe = nil
        activeSuggestions = false
        activeFacetQuery = nil
        resetBrowse()
        await loadMoreGenre(initial: true)
    }

    /// Open a recipe category (DT-A) — runs its `DiscoverQuery` through the same paged browse machinery.
    func exploreRecipe(_ recipe: Recipe, fromFocus: Bool = false) async {
        guard destination == .titles else { return }
        if !fromFocus { focusTask?.cancel() }
        selectedFacets = []
        activeRecipe = recipe
        activeGenre = nil
        activeSuggestions = false
        activeFacetQuery = nil
        resetBrowse()
        await loadMoreGenre(initial: true)
    }

    /// Open the "Your Suggestions" feed — titles related to what you've watched (reco pipeline aggregated over
    /// your library seeds), then popular/top-rated to fill the infinite scroll. Falls back entirely to popular
    /// when there's no watch history or the tiers return nothing. The default landing category.
    func exploreSuggestions(fromFocus: Bool = false) async {
        guard destination == .titles else { return }
        if !fromFocus { focusTask?.cancel() }
        selectedFacets = []
        activeSuggestions = true
        activeGenre = nil
        activeRecipe = nil
        activeFacetQuery = nil
        resetBrowse()
        let token = browseID
        let seeds = seedIDs
        // Race the slow personalized recs against the fast Popular feed: kick `youMightAlsoLike` off, paint
        // Popular/Top-Rated as soon as it lands (skeleton → real cards quickly), then swap the personalized
        // feed in the moment it resolves. Time-to-content is now Popular's latency, not the reco's.
        // Below UI priority: this is a background upgrade over the Popular feed already on screen, so it must
        // yield to the user's scroll (its 8 seed fetches + poster prewarm otherwise contend for the first ~5s).
        // Few seeds (was 8): each is a TMDB fetch through the shared 6-slot cap, so a big fan-out starves the
        // request slots the user's scroll needs to page in more cards for ~3s. Three seeds still fill a 60-item
        // personalized feed (the popular tail continues it) while leaving slots free for the scroll.
        let recsTask: Task<[MediaItem]?, Never>? = seeds.isEmpty ? nil : Task(priority: .utility) {
            try? await reco.youMightAlsoLike(seeds: seeds, excluding: Set(seeds), limit: 60, maxSeeds: 3)
        }
        await loadMoreGenre(initial: true)            // popular/top-rated page 1 → first paint
        guard let recsTask, token == browseID else { return }
        guard let recs = await recsTask.value, token == browseID else { return }
        let scoped = recs.filter { scope.mediaType == nil || $0.mediaType == scope.mediaType }
        let visible = preferences.visible(scoped)
        guard !visible.isEmpty else { return }        // no personalized result → keep the popular feed
        // Warm the above-the-fold recs' posters before swapping the grid — popular stays on screen meanwhile,
        // so the personalized feed slides in already-loaded instead of flashing blank cards.
        await warmPosters?(Array(visible.prefix(18)))
        guard token == browseID else { return }        // scope/category changed while warming
        genreResults = visible.map { .media($0) }
        genreIDs = Set(visible.map(\.identifier))
        genrePage = 0                                  // infinite scroll resumes from popular page 1 as the tail
        genreExhausted = false
        replaceResults(genreResults)
        browseGeneration = resultsGeneration
    }

    /// Show `results` as a new list, not an extension of the one on screen.
    private func replaceResults(_ results: [SearchItem]) {
        guard state.loadedValue != results else { return }   // the list on screen already: nothing to redraw
        (resultsGeneration, state) = (resultsGeneration &+ 1, .loaded(results))
    }

    /// Reconcile only the approval ids that changed. Unrelated edits produce no state write, lookup, or query restart.
    func presentationAuthorityChanged(_ change: LibraryModel.PresentationChange?) {
        guard destination == .titles else { return }
        guard let change, !change.policyChanged, !change.changedTitles.isEmpty else { return }
        let current: [SearchItem]
        switch state {
        case .loaded(let visible): current = visible
        case .empty: current = []
        default: return
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var next = current
        let revokedPersonal = change.revokedTitles.intersection(personalResultIDs)
            .subtracting(remoteResultIDs)
        if !revokedPersonal.isEmpty {
            next.removeAll { item in item.mediaIdentifier.map(revokedPersonal.contains) == true }
            personalResultIDs.subtract(revokedPersonal)
        }
        if next != current { replaceResults(next) }
        let lookupContext = ApprovedLookupContext(generation: generation, query: trimmed)
        let activeLookups = Set(resolvingApprovedTitles.compactMap { id, context in
            context == lookupContext ? id : nil
        })
        let restoredCandidates = change.restoredTitles.subtracting(activeLookups)
        guard trimmed.count >= 2, !restoredCandidates.isEmpty else { return }
        let expectedGeneration = generation
        approvalRefreshTask?.cancel()
        approvalRefreshTask = Task { [weak self] in
            guard let self else { return }
            let added = await self.mergePersonalMatches(into: [], query: trimmed,
                                                        candidates: restoredCandidates,
                                                        generation: expectedGeneration)
            guard !Task.isCancelled, expectedGeneration == self.generation,
                  self.query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
            let visible: [SearchItem]
            switch self.state {
            case .loaded(let current): visible = current
            case .empty: visible = []
            default: return
            }
            self.replaceResults(self.mergeUnique(visible, added))
        }
    }

    private func mergePersonalMatches(into remote: [SearchItem], query: String,
                                      candidates: Set<MediaIdentifier>? = nil,
                                      generation expectedGeneration: Int) async -> [SearchItem] {
        guard discovery.restrictsToEligible else { personalResultIDs = []; return remote }
        let needle = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        var existing = Set(remote.compactMap(\.mediaIdentifier))
        let exactCandidates = candidates ?? approvedTitleIDs()
        var matches = library.searchableItems.filter { item in
            exactCandidates.contains(item.identifier)
                && !existing.contains(item.identifier)
                && item.title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                    .contains(needle)
        }
        existing.formUnion(matches.map(\.identifier))
        for id in exactCandidates.sorted(by: Self.identifierOrder) where !existing.contains(id) {
            guard !Task.isCancelled else { return remote }
            let item: MediaItem?
            if let cached = approvedItems[id] {
                item = cached
            } else {
                let context = ApprovedLookupContext(generation: expectedGeneration, query: query)
                resolvingApprovedTitles[id] = context
                item = await resolveApprovedTitle(id)
                if resolvingApprovedTitles[id] == context { resolvingApprovedTitles[id] = nil }
                guard !Task.isCancelled, expectedGeneration == generation,
                      self.query.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return [] }
                if let item { approvedItems[id] = item }
            }
            guard let item,
                  item.title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                    .contains(needle) else { continue }
            matches.append(item)
            existing.insert(id)
        }
        // A resolver can suspend while an exact approval is revoked. The query generation intentionally stays warm
        // for that narrow edit, so fence the personal tail against authority again in the same main-actor turn that
        // records and returns it. Resolved display may stay cached for a later restoration; it is never published
        // while its id is absent from the current authenticated approval set.
        let currentApprovals = approvedTitleIDs()
        matches.removeAll { !currentApprovals.contains($0.identifier) }
        guard !matches.isEmpty else { return remote }
        personalResultIDs.formUnion(matches.map(\.identifier))
        return remote + matches.map(SearchItem.media)
    }

    private func mergeUnique(_ first: [SearchItem], _ second: [SearchItem]) -> [SearchItem] {
        var ids = Set(first.compactMap(\.mediaIdentifier))
        return first + second.filter { item in
            guard let id = item.mediaIdentifier else { return true }
            return ids.insert(id).inserted
        }
    }

    private static func identifierOrder(_ lhs: MediaIdentifier, _ rhs: MediaIdentifier) -> Bool {
        (lhs.mediaType.rawValue, lhs.id.rawValue) < (rhs.mediaType.rawValue, rhs.id.rawValue)
    }

    /// How long focus must rest on a rail item before it loads. `--focus-settle-ms` overrides it for UI
    /// tests: a test that queries focus between presses dwells ~200 ms per step, close enough to 250 ms
    /// that passing over an item sometimes opened it and sometimes didn't.
    static let focusSettle: Duration = {
        let args = ProcessInfo.processInfo.arguments
        if let flag = args.firstIndex(of: "--focus-settle-ms"), args.indices.contains(flag + 1),
           let ms = Int(args[flag + 1]) {
            return .milliseconds(ms)
        }
        return .milliseconds(250)
    }()

    /// Select-on-focus for the Suggestions rail item (mirrors `focusGenre`).
    func focusSuggestions() {
        focusTask?.cancel()
        guard !activeSuggestions else { return }
        focusTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.focusSettle) } catch { return }
            await self?.exploreSuggestions(fromFocus: true)
        }
    }

    func resetBrowse() {
        remoteResultIDs = []
        personalResultIDs = []
        browseID += 1
        resultsGeneration &+= 1
        browseGeneration = resultsGeneration
        genreResults = []
        genreIDs = []
        genrePage = 0
        genreExhausted = false
        pageFailure = nil
        state = .loading
        let index = index()
        let fallback: AtlasFilterFeed.Fallback = { [discovery] query, page in
            try await discovery.discover(query, page: page)
        }
        if picksApply {
            browseFeed = SearchFacet.feed(
                selectedFacets, mediaType: scope.mediaType, atlas: index.atlas,
                restrictsToEligible: discovery.restrictsToEligible, fallback: fallback
            )
        } else {
            browseFeed = activeQuery.map {
                DiscoveryRowFactory.discoverFeed(
                    $0, recipe: activeFacetQuery == nil ? activeRecipe : nil,
                    discovery: discovery, atlas: index.atlas
                )
            }
        }
    }

    /// Select-on-focus for the category rail — moving onto a category starts loading its posters, after
    /// a short debounce so skimming the list doesn't fire a request per step (only the one you settle on).
    func focusGenre(_ genre: Genre) {
        // Cancel any pending focus-load FIRST — even when re-focusing the active category. Returning to
        // the rail lands geometrically on a neighbour (which started a load) before snapping to the
        // active one; without this, that neighbour's load fires and clobbers the active posters.
        focusTask?.cancel()
        guard activeRecipe != nil || activeGenre?.id != genre.id else { return }
        focusTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.focusSettle) } catch { return }
            await self?.explore(genre, fromFocus: true)
        }
    }

    /// Focus settled on a scope filter: drop any pending select-on-focus. "Your Suggestions" sits between
    /// the categories and the filters, so moving from an open genre up to Series passes over it — and
    /// without this its debounced load fired anyway, replacing the genre the filter was about to re-scope.
    func focusScope() {
        focusTask?.cancel()
    }

    /// Select-on-focus for a recipe chip (DT-A).
    func focusRecipe(_ recipe: Recipe) {
        focusTask?.cancel()
        guard activeRecipe?.id != recipe.id else { return }
        focusTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.focusSettle) } catch { return }
            await self?.exploreRecipe(recipe, fromFocus: true)
        }
    }

    /// Append the next page of the active genre — drives the infinite scroll. Re-entrant calls (the
    /// grid fires this as several near-end cells appear) are ignored while a page is in flight or once
    /// the genre is exhausted, so it loads one page per scroll-to-bottom.
    /// One page of the active browse source: the suggestions feed, or the active discover query.
    /// Returns nil when neither is active, which ends the paging loop.
    private func fetchGenrePage(_ page: Int) async throws -> [MediaItem]? {
        if activeSuggestions {
            // Suggestions = popular movies / top-rated series for the current facet (no personalized
            // paged feed exists; the reco tiers are seed-by-title).
            let fetched = scope.mediaType == .tv
                ? try await discovery.series(.topRated, page: page)
                : try await discovery.movies(.popular, page: page)
            return fetched.items
        }
        guard let browseFeed else { return nil }
        return try await browseFeed.page(page)
    }

    /// Filter a fetched page against watched/hidden + what's already shown, and
    /// append. Returns how many cards it actually added — the paging loop keeps going while that is zero.
    private func appendGenrePage(_ fetched: [MediaItem], browse token: Int) async -> Int {
        let genre = activeQuery?.primaryGenre
        let labels = index().labels
        let onShelf = genre.map { target in
            fetched.filter { IndexPrimaryGenre.matches($0, genreID: target, labels: labels) }
        } ?? fetched
        let visible = library.hidingWatched(preferences.visible(onShelf), when: preferences.hideWatched)
        guard token == browseID else { return 0 }
        let fresh = visible.filter { genreIDs.insert($0.identifier).inserted }
        genreResults.append(contentsOf: fresh.map { .media($0) })
        return fresh.count
    }

    /// A failed page stops automatic reach-end requests without pretending the source reached EOF. The first
    /// page uses the full-area error state; later pages retain the existing grid and its exact retry target.
    private func handleGenrePageFailure(_ error: Error, page: Int, initial: Bool) {
        guard initial else {
            pageFailure = PageFailure(page: page, message: DenErrorCopy.listPageMessage(for: error))
            return
        }
        if DenErrorCopy.indicatesMissingKey(error) {
            needsKey = true
            state = .empty
        } else {
            state = .failed(DenErrorCopy.listPageMessage(for: error))
        }
    }

    private func loadMoreGenre(initial: Bool, retrying retainedFailure: PageFailure?) async {
        let token = browseID
        guard activeSuggestions || activeQuery != nil, !genreExhausted, ownsPageFailure(retainedFailure),
              pagingBrowseID != token else { return }
        pagingBrowseID = token
        defer { if pagingBrowseID == token { pagingBrowseID = nil } }
        if initial { needsKey = false }
        // Page until this reach-end adds at least one card OR the SOURCE is exhausted. Exhaustion is the RAW
        // page being empty (past TMDB's last page) — NOT the *filtered* page: a page whose titles all drop out
        // (watched / hidden / already-seen dupes) must skip to the next page rather than end the scroll, which
        // is what stopped heavy watchers and hide-watched users short of "results run out". Bounded per call so
        // one reach-end fetches a few pages at most, never a burst.
        var added = 0
        var pages = 0
        while added == 0, !genreExhausted, pages < Self.maxPagesPerLoad {
            pages += 1
            let next = genrePage + 1
            do {
                guard let fetched = try await fetchGenrePage(next) else { return }
                guard ownsBrowse(token) else { return }
                clearPageFailure(afterSuccessfulRetry: retainedFailure)
                genrePage = next
                if fetched.isEmpty {
                    genreExhausted = true                  // past TMDB's last page → the source is out
                } else {
                    added += await appendGenrePage(fetched, browse: token)
                    guard token == browseID else { return }
                }
            } catch {
                // A provider may still throw after its task was cancelled. The success path above fences every
                // mutation by browseID; failures need the same ownership check or an old category can replace the
                // current first page, or mark the current category exhausted after a later-page failure.
                guard token == browseID, !Task.isCancelled else { return }
                handleGenrePageFailure(error, page: next, initial: initial)
                return
            }
        }
        publishBrowse()
    }

    func loadMoreGenre(initial: Bool = false) async {
        await loadMoreGenre(initial: initial, retrying: nil)
    }

    private func ownsPageFailure(_ retainedFailure: PageFailure?) -> Bool {
        guard let retainedFailure else { return pageFailure == nil }
        return pageFailure == retainedFailure
    }

    private func ownsBrowse(_ token: Int) -> Bool {
        token == browseID && !Task.isCancelled
    }

    private func clearPageFailure(afterSuccessfulRetry retainedFailure: PageFailure?) {
        guard let retainedFailure, pageFailure == retainedFailure else { return }
        pageFailure = nil
    }

    /// Retry only the retained failed page. `genrePage` advances after success, so this asks for the same
    /// cursor and cannot omit or duplicate an intervening page.
    func retryFailedPage() async {
        guard let failure = pageFailure, failure.page == genrePage + 1,
              pagingBrowseID != browseID else { return }
        await loadMoreGenre(initial: false, retrying: failure)
    }

    /// Show the browse's list: its new pages appended to the list on screen, or replacing a text search's results.
    private func publishBrowse() {
        if genreResults.isEmpty, needsKey { return }   // the missing-key state is already showing
        if resultsGeneration != browseGeneration { resultsGeneration &+= 1; browseGeneration = resultsGeneration }
        state = genreResults.isEmpty ? .empty : .loaded(genreResults)
    }

    func clearExplore() {
        Task { await exploreSuggestions() }   // back to the default suggestions feed, not a blank screen
    }

    /// Switch the Movies/Series/All facet. If a genre is active, remap it to the closest equivalent in the new
    /// type (TMDB splits genres differently — movie "Action" has no TV id) so the toggle lands on a related
    /// category instead of 0 results; clear it only when there's genuinely no match.
    func setScope(_ newScope: SearchScope) async {
        let oldType = scope.mediaType ?? .movie
        let newType = newScope.mediaType ?? .movie
        scope = newScope
        if !selectedFacets.isEmpty {
            let valid = Set(facetCatalog.map(\.id))
            selectedFacets.removeAll { !valid.contains($0.id) }
        }
        if oldType != newType, let genre = activeGenre {
            if let id = GenreCatalog.equivalent(genre.id, from: oldType, to: newType),
               let name = GenreCatalog.name(id, newType) {
                activeGenre = Genre(id: id, name: name)
            } else {
                activeGenre = nil
            }
        }
        await scopeChanged()
    }

    func scopeChanged() async {
        if picksApply {
            await applyFacets()
        } else if let activeRecipe {
            await exploreRecipe(activeRecipe)   // recipe carries its own media type; just reload
        } else if let activeGenre {
            await explore(activeGenre)
        } else if isSearchingText {
            await run()
        } else {
            await exploreSuggestions()   // suggestions feed or empty default → the suggestions feed
        }
    }

}

private extension SearchItem {
    var mediaIdentifier: MediaIdentifier? {
        guard case .media(let item) = self else { return nil }
        return item.identifier
    }
}
