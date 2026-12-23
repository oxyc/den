import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("SearchModel exact-authority races")
struct SearchModelAuthorityRaceTests {
    @MainActor
    private struct Rig {
        let id: MediaIdentifier
        let model: SearchModel
        let library: LibraryModel
        let resolver: PairedTitleMetadataResolver
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 7, unknownRatings: .block)

        func setApproved(_ approved: Set<MediaIdentifier>) throws -> LibraryModel.PresentationChange {
            _ = resolver.activateKid(identity: "kid", policy: policy, approved: approved)
            return library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        }
    }

    private static func makeRig(_ rawID: Int) async throws -> (Rig, HeldApprovedResolver) {
        let id = MediaIdentifier(rawID, .movie)
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let resolver = PairedTitleMetadataResolver()
        let gate = HeldApprovedResolver(item: MediaItem(
            identifier: id, title: "Held Approved Match", overview: "", posterPath: "/held.jpg",
            backdropPath: nil, voteAverage: 0, releaseDate: nil
        ))
        let restricted = PolicyGatedDiscovery(
            base: MockDiscovery(),
            policy: AtlasPolicyScope(.init(maximumAge: 7, unknownRatings: .block, kidAudience: .child))
        )
        let model = SearchModel(
            discovery: restricted, preferences: UserPreferences(), library: library,
            approvedTitleIDs: { resolver.explicitlyAuthorizedIdentifiers() },
            resolveApprovedTitle: { await gate.resolve($0) }
        )
        let rig = Rig(id: id, model: model, library: library, resolver: resolver)
        _ = try rig.setApproved([id])
        return (rig, gate)
    }

    @Test("revocation while an approved-title lookup is held never paints, then restoration reuses it")
    func heldApprovedLookupRevokesBeforePublishAndRestoresWarm() async throws {
        let (rig, gate) = try await Self.makeRig(990_401)
        rig.model.query = "Held Approved"
        await gate.started()

        rig.model.presentationAuthorityChanged(try rig.setApproved([]))
        await gate.release()
        await rig.model.searchTask?.value
        #expect(Self.resultIDs(rig.model).isEmpty, "the stale resolver answer never paints while revoked")
        let generationWhileRevoked = rig.model.resultsGeneration

        rig.model.presentationAuthorityChanged(try rig.setApproved([rig.id]))
        await rig.model.approvalRefreshTask?.value
        #expect(Self.resultIDs(rig.model) == [rig.id])
        #expect(await gate.callCount == 1, "restoration reuses the resolved display without another lookup")
        #expect(rig.model.resultsGeneration == generationWhileRevoked + 1,
                "the narrow restoration performs one visible update and does not restart remote results")
    }

    @Test("restoration before a held stale lookup returns publishes under current exact authority")
    func heldApprovedLookupUsesRestoredCurrentAuthority() async throws {
        let (rig, gate) = try await Self.makeRig(990_402)
        rig.model.query = "Held Approved"
        await gate.started()

        rig.model.presentationAuthorityChanged(try rig.setApproved([]))
        rig.model.presentationAuthorityChanged(try rig.setApproved([rig.id]))
        await Task.yield()
        #expect(await gate.callCount == 1, "restoration joins the active lookup instead of duplicating it")
        await gate.release()
        await rig.model.searchTask?.value

        #expect(Self.resultIDs(rig.model) == [rig.id])
        #expect(await gate.callCount == 1)
        #expect(rig.model.resultsGeneration == 1, "authority edits did not churn or restart the remote query")
    }

    @Test("a superseded held lookup cannot replace the newer query, including its remote results")
    func heldApprovedLookupCannotPublishSupersededQuery() async throws {
        let approved = MediaIdentifier(990_403, .movie)
        let alphaRemote = Self.item(990_404, "Alpha Remote")
        let betaRemote = Self.item(990_405, "Beta Remote")
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let resolver = PairedTitleMetadataResolver()
        _ = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 7, unknownRatings: .block), approved: [approved]
        )
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let gate = FirstHeldApprovedResolver(item: Self.item(approved.id.rawValue, "Alpha Beta Approved"))
        let model = SearchModel(
            discovery: QueryResultDiscovery(results: ["Alpha": [.media(alphaRemote)], "Beta": [.media(betaRemote)]]),
            preferences: UserPreferences(), library: library,
            approvedTitleIDs: { resolver.explicitlyAuthorizedIdentifiers() },
            resolveApprovedTitle: { await gate.resolve($0) }
        )

        model.query = "Alpha"
        await gate.firstStarted()
        let alphaTask = model.searchTask
        model.query = "Beta"
        await model.searchTask?.value

        let betaIDs: Set<MediaIdentifier> = [betaRemote.identifier, approved]
        #expect(Self.resultIDs(model) == betaIDs)
        #expect(await gate.callCount == 2,
                "the newer generation performs its own same-id lookup while the older context is held")

        await gate.releaseFirst()
        await alphaTask?.value
        #expect(Self.resultIDs(model) == betaIDs, "Alpha's late remote and personal tail never replace Beta")
        #expect(!Self.resultIDs(model).contains(alphaRemote.identifier))
    }

    private static func item(_ rawID: Int, _ title: String) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(rawID, .movie), title: title, overview: "",
                  posterPath: "/\(rawID).jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    private static func resultIDs(_ model: SearchModel) -> Set<MediaIdentifier> {
        Set(model.state.loadedValue?.compactMap(\.mediaIdentifier) ?? [])
    }
}

private struct QueryResultDiscovery: Discovery {
    let results: [String: [SearchItem]]
    private let base = MockDiscovery()

    var restrictsToEligible: Bool { true }

    func eligibleSearchStream(_ query: String) -> AsyncThrowingStream<[SearchItem], Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(results[query] ?? [])
            continuation.finish()
        }
    }

    func search(_ query: String) async throws -> [SearchItem] { results[query] ?? [] }
    func homeRows() async throws -> [MediaRow] { try await base.homeRows() }
    func homeRecipeRows() async -> [MediaRow] { await base.homeRecipeRows() }
    func movies(_ catalog: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> {
        try await base.movies(catalog, page: page)
    }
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
    func detail(_ id: MediaIdentifier) async throws -> DetailBundle { try await base.detail(id) }
    func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
        try await base.person(id)
    }
    func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] {
        try await base.episodes(seriesID: seriesID, season: season)
    }
}

private actor HeldApprovedResolver {
    let item: MediaItem
    private var continuation: CheckedContinuation<Void, Never>?
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var didStart = false
    private var released = false
    private(set) var callCount = 0

    init(item: MediaItem) { self.item = item }

    func resolve(_ id: MediaIdentifier) async -> MediaItem? {
        callCount += 1
        didStart = true
        startedContinuation?.resume()
        startedContinuation = nil
        if !released { await withCheckedContinuation { continuation = $0 } }
        return id == item.identifier ? item : nil
    }

    func started() async {
        guard !didStart else { return }
        await withCheckedContinuation { startedContinuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor FirstHeldApprovedResolver {
    let item: MediaItem
    private var firstContinuation: CheckedContinuation<Void, Never>?
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var didStart = false
    private var released = false
    private(set) var callCount = 0

    init(item: MediaItem) { self.item = item }

    func resolve(_ id: MediaIdentifier) async -> MediaItem? {
        callCount += 1
        if callCount == 1 {
            didStart = true
            startedContinuation?.resume()
            startedContinuation = nil
            if !released { await withCheckedContinuation { firstContinuation = $0 } }
        }
        return id == item.identifier ? item : nil
    }

    func firstStarted() async {
        guard !didStart else { return }
        await withCheckedContinuation { startedContinuation = $0 }
    }

    func releaseFirst() {
        released = true
        firstContinuation?.resume()
        firstContinuation = nil
    }
}
