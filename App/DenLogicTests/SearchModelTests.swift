import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("SearchModel")
struct SearchModelTests {
    private func model() -> SearchModel {
        SearchModel(discovery: MockDiscovery(), preferences: UserPreferences(),
                    library: LibraryModel(store: InMemoryLibraryStore()))
    }

    @Test("tvOS offers the same facet catalog and selection rules as the iPhone: the shared DenKit one")
    func facetCatalogIsTheSharedOne() async {
        let model = model()
        #expect(model.facetCatalog == SearchFacet.catalog(mediaType: nil))
        #expect(Set(model.facetCatalog.map(\.group)) == Set(SearchFacet.Group.allCases))
        model.scope = .movies
        #expect(model.facetCatalog == SearchFacet.catalog(mediaType: .movie))

        // Moods stack on tvOS as they do on the iPhone; a single-choice group replaces its own pick.
        let catalog = model.facetCatalog
        let moods = catalog.filter { $0.group == .mood }.prefix(2)
        let languages = catalog.filter { $0.group == .language }.prefix(2)
        for facet in moods + languages { await model.toggle(facet) }
        #expect(model.selectedFacets == Array(moods) + [languages[languages.startIndex + 1]])
    }

    @Test("People is a separate destination and never retains title cards")
    func peopleDestinationIsUniform() async {
        let model = model()
        model.setDestination(.people)
        model.query = "Spanish"
        await model.searchTask?.value
        guard case .loaded(let results) = model.state else {
            Issue.record("People search did not load")
            return
        }
        #expect(!results.isEmpty)
        #expect(results.allSatisfy { if case .person = $0 { return true } else { return false } })
    }

    @Test("restricted People is an honest unsupported state without a provider request")
    func restrictedPeopleDoesNotSearch() async {
        let searches = Searches()
        var base = MockDiscovery()
        base.onSearch = { searches.record($0) }
        let restricted = PolicyGatedDiscovery(
            base: base,
            policy: AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block,
                                                       kidAudience: .child))
        )
        let model = SearchModel(discovery: restricted, preferences: UserPreferences(),
                                library: LibraryModel(store: InMemoryLibraryStore()))
        model.setDestination(.people)
        model.query = "Spanish"
        await model.searchTask?.value
        #expect(model.peopleUnavailable)
        #expect(searches.all.isEmpty)
        if case .empty = model.state {} else { Issue.record("restricted People must remain unsupported") }
    }

    @Test("exact-approved search result revokes synchronously and restores from its warm item")
    func exactApprovalRevokesAndRestoresRetainedSearch() async throws {
        let id = MediaIdentifier(990_101, .movie)
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 7, unknownRatings: .block)
        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [id])
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        var lookups = 0
        let restricted = PolicyGatedDiscovery(
            base: MockDiscovery(),
            policy: AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block,
                                                       kidAudience: .child))
        )
        let model = SearchModel(
            discovery: restricted, preferences: UserPreferences(), library: library,
            approvedTitleIDs: { resolver.explicitlyAuthorizedIdentifiers() },
            resolveApprovedTitle: { requested in
                lookups += 1
                let title = requested == id ? "Approved Search Result" : "Different Title"
                return MediaItem(identifier: requested, title: title, overview: "",
                                 posterPath: "/approved.jpg", backdropPath: nil, voteAverage: 0,
                                 releaseDate: nil)
            }
        )
        model.query = "Approved"
        await model.searchTask?.value
        #expect(Self.resultIDs(model).contains(id))
        #expect(lookups == 1)

        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [])
        let revoked = library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        model.presentationAuthorityChanged(revoked)
        #expect(!Self.resultIDs(model).contains(id), "revocation filters the retained result in the same turn")

        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [id])
        let restored = library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        model.presentationAuthorityChanged(restored)
        for _ in 0..<20 where !Self.resultIDs(model).contains(id) { await Task.yield() }
        #expect(Self.resultIDs(model).contains(id))
        #expect(lookups == 1, "restoration reuses the retained approved item without another lookup")

        let unrelated = MediaIdentifier(990_102, .movie)
        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [id, unrelated])
        let addedUnrelated = library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        model.presentationAuthorityChanged(addedUnrelated)
        await model.approvalRefreshTask?.value
        let lookupsBeforeUnrelatedRevocation = lookups
        let resultsBeforeUnrelatedRevocation = model.resultsGeneration
        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [id])
        let removedUnrelated = library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        model.presentationAuthorityChanged(removedUnrelated)
        #expect(lookups == lookupsBeforeUnrelatedRevocation)
        #expect(model.resultsGeneration == resultsBeforeUnrelatedRevocation,
                "an unrelated revocation does not rebuild the retained result")
    }

    @Test("an empty retained search restores a newly approved matching title")
    func exactApprovalRestoresEmptySearch() async throws {
        let id = MediaIdentifier(990_201, .movie)
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 7, unknownRatings: .block)
        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [])
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        var lookups = 0
        let restricted = PolicyGatedDiscovery(
            base: MockDiscovery(),
            policy: AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block,
                                                       kidAudience: .child))
        )
        let model = SearchModel(
            discovery: restricted, preferences: UserPreferences(), library: library,
            approvedTitleIDs: { resolver.explicitlyAuthorizedIdentifiers() },
            resolveApprovedTitle: { requested in
                lookups += 1
                return MediaItem(identifier: requested, title: "Newly Approved Match", overview: "",
                                 posterPath: "/approved.jpg", backdropPath: nil, voteAverage: 0,
                                 releaseDate: nil)
            }
        )
        model.query = "Newly Approved"
        await model.searchTask?.value
        #expect(Self.resultIDs(model).isEmpty)
        #expect(lookups == 0)

        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [id])
        let restored = library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        model.presentationAuthorityChanged(restored)
        await model.approvalRefreshTask?.value

        #expect(Self.resultIDs(model) == Set([id]))
        #expect(lookups == 1)
    }

    @Test("policy-admitted local records are not exact-approved search candidates")
    func localSearchCandidatesRequireExactApproval() async throws {
        let approved = MediaIdentifier(990_301, .movie)
        let admittedOnly = MediaIdentifier(990_302, .movie)
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.addToWatchlist(MediaItem(identifier: admittedOnly, title: "Policy Local Match", overview: "",
                                               posterPath: "/local.jpg", backdropPath: nil, voteAverage: 0,
                                               releaseDate: nil))
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 7, unknownRatings: .block)
        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [approved])
        let authorization = try #require(resolver.presentationAuthorization())
        library.authorizePresentation(authorization)
        _ = library.admitPresentation(admittedOnly, scope: authorization.scope,
                                      ifCurrent: library.presentationAuthorityRevision(for: admittedOnly))
        let restricted = PolicyGatedDiscovery(
            base: MockDiscovery(),
            policy: AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block,
                                                       kidAudience: .child))
        )
        let model = SearchModel(
            discovery: restricted, preferences: UserPreferences(), library: library,
            approvedTitleIDs: { resolver.explicitlyAuthorizedIdentifiers() },
            resolveApprovedTitle: { requested in
                MediaItem(identifier: requested, title: "Different Approved Title", overview: "",
                          posterPath: "/approved.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil)
            }
        )

        model.query = "Policy Local"
        await model.searchTask?.value

        #expect(!Self.resultIDs(model).contains(admittedOnly))
    }

    private static func resultIDs(_ model: SearchModel) -> Set<MediaIdentifier> {
        guard case .loaded(let items) = model.state else { return [] }
        return Set(items.compactMap { item in
            guard case .media(let media) = item else { return nil }
            return media.identifier
        })
    }

    /// Returning to the rail lands geometrically on a neighbour category first (which starts a
    /// select-on-focus load) before snapping to the active one. Re-focusing the active category must
    /// cancel that pending neighbour load, or it fires and clobbers the active posters (the "couldn't
    /// reach TMDB" reload after returning to a category you were already on).
    @Test("re-focusing the active category cancels a pending neighbour load")
    func test_search_refocusActiveCancelsPendingLoad() async throws {
        let model = model()
        model.scope = .movies
        await model.explore(Genre(id: 35, name: "Comedy"))   // active = Comedy
        model.focusGenre(Genre(id: 28, name: "Action"))      // queue a debounced Action load
        model.focusGenre(Genre(id: 35, name: "Comedy"))      // re-focus the active → must cancel it
        await model.focusTask?.value                          // the Action load ran to its end, or was cancelled
        #expect(model.activeGenre?.id == 35, "stayed on Comedy; the pending Action load was cancelled")
    }

    @Test("focusing a different category does still load it")
    func test_search_focusNeighbourLoadsIt() async throws {
        let model = model()
        model.scope = .movies
        await model.explore(Genre(id: 35, name: "Comedy"))
        model.focusGenre(Genre(id: 28, name: "Action"))
        // Await the debounced load itself: a poll with a deadline lost to a busy simulator, which took longer
        // than the deadline to schedule it, leaving activeGenre on Comedy → "35≠28".
        await model.focusTask?.value
        #expect(model.activeGenre?.id == 28, "settling on Action loads it")
        guard case .loaded(let results) = model.state else {
            Issue.record("settling on Action must finish its first page instead of cancelling itself")
            return
        }
        #expect(!results.isEmpty, "select-on-focus publishes Action's posters")
    }

    /// atlas's `/index/filter/…/titles.json`, answering one card — or `status`, for an atlas without the routes.
    private final class FilterServer: HTTPClient, @unchecked Sendable {
        let status: Int
        private(set) var asked: [String] = []
        init(status: Int = 200) { self.status = status }
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await boundedData(for: request, maxBytes: .max)
        }
        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            asked.append(url.absoluteString)
            let body = #"{"titles":[{"type":"movie","id":7001,"title":"Atlas 7001","posterPath":"/a.jpg","year":1986}],"#
                + #""total":1,"order":"o","ignored":[]}"#
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }

    private func browsed(_ server: FilterServer, _ text: String) async -> [MediaIdentifier] {
        let atlas = AtlasIndex(httpClient: server, baseURL: URL(string: "https://atlas.example")!)
        let model = SearchModel(discovery: MockDiscovery(), preferences: UserPreferences(),
                                library: LibraryModel(store: InMemoryLibraryStore()),
                                index: { IndexAccess(atlas: atlas) })
        await model.startFacetBrowse(FacetQuery.parse(text))
        guard case .loaded(let items) = model.state else { return [] }
        return items.compactMap { if case .media(let item) = $0 { item.identifier } else { nil } }
    }

    @Test("a pure facet browse is atlas's filter, and TMDB discover's where atlas has no filter routes")
    func test_facetBrowseAsksAtlas() async {
        let server = FilterServer()
        #expect(await browsed(server, "80s korean movies") == [MediaIdentifier(7001, .movie)])
        #expect(server.asked == ["https://atlas.example/index/filter/movie/titles.json?sel=country:KR,decade:1980"])

        let old = FilterServer(status: 404)
        let fallback = await browsed(old, "80s korean movies")
        #expect(!fallback.isEmpty)
        #expect(!fallback.contains(MediaIdentifier(7001, .movie)), "the browse came from TMDB, not a 404's body")
    }

    /// The queries the mock discovery was asked to search, in order.
    private final class Searches: @unchecked Sendable {
        private let lock = NSLock()
        private var queries: [String] = []
        func record(_ query: String) { lock.withLock { queries.append(query) } }
        var all: [String] { lock.withLock { queries } }
    }

    private func counting() -> (SearchModel, Searches) {
        let searches = Searches()
        var discovery = MockDiscovery()
        discovery.onSearch = { searches.record($0) }
        let model = SearchModel(discovery: discovery, preferences: UserPreferences(),
                                library: LibraryModel(store: InMemoryLibraryStore()))
        return (model, searches)
    }

    @Test("keys typed before the search can start run one search, for the whole word")
    func test_typing_oneSearchAfterThePause() async throws {
        let (model, searches) = counting()
        for text in ["m", "mo", "moc", "mock", "mock ", "mock h", "mock he", "mock hea", "mock heat"] {
            model.query = text   // the field writes the model directly; the page no longer relays it
        }
        await model.searchTask?.value   // the one search left pending; every earlier one was cancelled unrun
        #expect(searches.all == ["mock heat"])
    }

    /// Dictation can put a provisional string in the field, replace it with the final words, commit them with a
    /// trailing space, and press the search key — four changes for one thing said.
    @Test("dictation's provisional text, final words, commit and submit run one search, for the final words")
    func test_dictation_oneSearchForTheFinalText() async throws {
        let (model, searches) = counting()
        model.query = "mock he"
        model.query = "mock heat"
        model.query = "mock heat "
        model.submitSearch()
        await model.searchTask?.value
        #expect(searches.all == ["mock heat"])
        if case .loaded(let items) = model.state { #expect(!items.isEmpty) } else { Issue.record("no results shown") }
    }

    /// A `Discovery` whose popular-movies page (the Suggestions feed's first page) holds until `release()`,
    /// standing in for a slow network on the landing load.
    private final class HeldPopular: Discovery, @unchecked Sendable {
        private let base = MockDiscovery()
        private let lock = NSLock()
        private var held: CheckedContinuation<Void, Never>?
        private var waiting: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var isHolding = false

        func release() {
            lock.withLock { released = true; held?.resume(); held = nil }
        }

        /// Returns once the page is being held.
        func holding() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if isHolding { lock.unlock(); continuation.resume(); return }
                waiting = continuation
                lock.unlock()
            }
        }

        func movies(_ catalog: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if released { lock.unlock(); continuation.resume(); return }
                held = continuation
                isHolding = true
                waiting?.resume()
                waiting = nil
                lock.unlock()
            }
            return try await base.movies(catalog, page: page)
        }

        func homeRows() async throws -> [MediaRow] { try await base.homeRows() }
        func homeRecipeRows() async -> [MediaRow] { await base.homeRecipeRows() }
        func series(_ catalog: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> {
            try await base.series(catalog, page: page)
        }
        func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] {
            try await base.discover(genreID: genreID, mediaType: mediaType, page: page)
        }
        func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] {
            try await base.discover(query, page: page)
        }
        func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem] {
            try await base.recommendations(identifier, page: page)
        }
        func search(_ query: String) async throws -> [SearchItem] { try await base.search(query) }
        func detail(_ id: MediaIdentifier) async throws -> DetailBundle { try await base.detail(id) }
        func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
            try await base.person(id)
        }
        func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] {
            try await base.episodes(seriesID: seriesID, season: season)
        }
    }

    /// The Suggestions landing load is still in flight when a genre is opened (focus moved onto a category
    /// and Select pressed before the first page came back). The genre's load used to find the paging guard
    /// held by the abandoned one and return without loading, and the abandoned load then dropped its own
    /// result as stale — so nothing ever set `state` and the grid sat on its skeleton for good.
    @Test("opening a genre while the landing feed is still loading still loads the genre")
    func test_explore_whileSuggestionsInFlight() async throws {
        let discovery = HeldPopular()
        let model = SearchModel(discovery: discovery, preferences: UserPreferences(),
                                library: LibraryModel(store: InMemoryLibraryStore()))
        let landing = Task { await model.exploreSuggestions() }
        await discovery.holding()
        #expect(discovery.isHolding, "the landing load is in flight")

        await model.explore(Genre(id: 35, name: "Comedy"))
        discovery.release()
        await landing.value

        #expect(model.activeGenre?.id == 35)
        if case .loaded(let items) = model.state { #expect(!items.isEmpty) } else {
            Issue.record("the genre's first page never loaded: \(model.state)")
        }
    }
}
