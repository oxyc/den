import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

/// Home opens on the rows this profile last saw, before any row is fetched, and the fresh page replaces them.
@MainActor
@Suite("Home saved rows")
struct HomeSavedRowsTests {
    private static let fresh = ["trending", "new-releases", "top-series", "recipe-romantic-comedy", "recipe-nordic-noir"]
    private static let kidPolicy = AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block).cacheIdentity

    @Test("Home watchlist revokes and restores in place with exact approval authority")
    func watchlistRevokesAndRestoresInPlace() async throws {
        let item = MediaItem(identifier: MediaIdentifier(990_401, .movie), title: "Owned", overview: "",
                             posterPath: "/owned.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil)
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.addToWatchlist(item)
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 7, unknownRatings: .block)
        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [item.identifier])
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let model = HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(), library: library)
        await model.load()
        #expect(model.watchlistItems.map(\.identifier) == [item.identifier])

        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [])
        _ = library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        model.presentationAuthorityChanged(savedHome: nil)
        #expect(model.watchlistItems.isEmpty)

        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [item.identifier])
        _ = library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        model.presentationAuthorityChanged(savedHome: nil)
        #expect(model.watchlistItems.map(\.identifier) == [item.identifier])
    }

    @Test("The saved page is drawn before any row request completes, and the fresh page replaces it")
    func savedDrawnFirstThenReplaced() async throws {
        let directory = Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        await Self.store(.existingOwner, directory: directory).save(Self.savedRows, heroRowID: nil)

        let discovery = HeldDiscovery()
        let model = HomeModel(discovery: discovery, preferences: UserPreferences(),
                              savedHome: SavedHome(store: Self.store(.existingOwner, directory: directory)))
        let load = Task { await model.load() }
        await discovery.gate.waitUntilEntered()
        await model.savedLoad?.value

        // The row request is still held: what is on screen is the saved page.
        #expect(Self.rowIDs(model.state) == ["trending", "gone-row"])
        #expect(Self.rows(model.state).first?.items.map(\.title) == ["Saved Title"])

        await discovery.gate.open()
        await load.value
        #expect(Self.rowIDs(model.state) == Self.fresh, "the fresh page replaces the saved one whole")
        #expect(Self.rows(model.state).first?.items.map(\.title) == ["Mock Heat", "Mock Drive", "Mock Arrival"])
        // ...and is what the next launch opens on.
        await model.saving?.value
        #expect(await Self.store(.existingOwner, directory: directory).load()?.map(\.id) == Self.fresh)
    }

    @Test("A restricted profile never draws another profile's saved rows, nor its own from a looser policy")
    func restrictedProfileIsolated() async throws {
        let directory = Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        await Self.store(.existingOwner, directory: directory).save(Self.savedRows, heroRowID: nil)
        let kid = ProfileIdentity(rawValue: "kid")
        #expect(await Self.store(kid, policy: Self.kidPolicy, directory: directory).load() == nil,
                "Owner's file is not the Kid's")

        // The Kid's own page, kept before its policy tightened, is not opened under the tighter one.
        await Self.store(kid, directory: directory).save(Self.savedRows, heroRowID: nil)
        #expect(await Self.store(kid, policy: Self.kidPolicy, directory: directory).load() == nil)

        // Home for the Kid shows its loading state, not someone's saved page, while the rows are fetched.
        let discovery = HeldDiscovery()
        let model = HomeModel(discovery: discovery, preferences: UserPreferences(),
                              savedHome: SavedHome(store: Self.store(kid, policy: Self.kidPolicy, directory: directory)))
        let load = Task { await model.load() }
        await discovery.gate.waitUntilEntered()
        await model.savedLoad?.value
        let stillLoading = if case .loading = model.state { true } else { false }
        #expect(stillLoading, "expected the loading state, got \(model.state)")
        await discovery.gate.open()
        await load.value
    }

    @Test("An unchanged page is not written again; re-filtering never writes")
    func unchangedPageNotRewritten() async throws {
        let directory = Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(),
                              savedHome: SavedHome(store: Self.store(.existingOwner, directory: directory)))
        await first.load()
        await first.saving?.value
        let file = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let marked = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: marked], ofItemAtPath: file.path)

        // The next launch fetches the same page: drawn from the file, refreshed, and left as it was.
        let second = HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(),
                               savedHome: SavedHome(store: Self.store(.existingOwner, directory: directory)))
        await second.load()
        second.refilter()
        await second.load()   // re-entry: a library refresh and a re-filter
        await second.saving?.value
        let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        #expect(modified == marked)
    }

    @Test("Home only assigns the page decoded off the main actor; it never reads the file itself")
    func modelAssignsDecodedPage() async throws {
        let directory = Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        await Self.store(.existingOwner, directory: directory).save(Self.savedRows, heroRowID: nil)
        // The store is an actor: the read and decode run on its executor, from the moment the session opens it.
        let saved = SavedHome(store: Self.store(.existingOwner, directory: directory))
        #expect(await saved.page.value?.map(\.id) == ["trending", "gone-row"])
        // With the file gone, Home can only draw the page by being handed the decoded rows.
        try FileManager.default.removeItem(at: directory)

        let discovery = HeldDiscovery()
        let model = HomeModel(discovery: discovery, preferences: UserPreferences(), savedHome: saved)
        let load = Task { await model.load() }
        await discovery.gate.waitUntilEntered()
        await model.savedLoad?.value
        #expect(Self.rowIDs(model.state) == ["trending", "gone-row"])
        await discovery.gate.open()
        await load.value
    }

    @Test("A saved card keeps its TMDB score for six months from when it was first seen, and an unchanged score keeps the file")
    func test_scoresAreKeptForSixMonths() async throws {
        let directory = Self.directory()
        let profile = ProfileIdentity(rawValue: "owner")
        let clock = Clock(Date(timeIntervalSince1970: 1_000_000))
        let scored = [MediaRow(id: "trending", title: "Trending", items: [
            MediaItem(identifier: MediaIdentifier(9, .movie), title: "Rated", overview: "", posterPath: "/r.jpg",
                      backdropPath: nil, voteAverage: 7.5, releaseDate: nil)])]
        func store() -> SavedHomeStore {
            SavedHomeStore(profile: profile, policy: "", currentPolicy: { "" }, directory: directory, now: { clock.now })
        }

        let first = store()
        await first.save(scored, heroRowID: nil)
        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let written = try Data(contentsOf: file)

        clock.now = clock.now.addingTimeInterval(179 * 86_400)
        let later = store()
        #expect(await later.load()?.first?.items.first?.voteAverage == 7.5, "drawn with its badge")
        await later.save(scored, heroRowID: nil)
        #expect(try Data(contentsOf: file) == written, "the same score keeps its first-seen date, so nothing is rewritten")

        clock.now = clock.now.addingTimeInterval(2 * 86_400)
        #expect(await store().load()?.first?.items.first?.voteAverage == 0, "past six months the score is dropped")
    }

    @Test("Continue Watching is drawn from the saved row before the episode store opens, then the projection replaces it")
    func savedContinueDrawnBeforeEpisodesOpen() async throws {
        let directory = Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let film = MediaItem(identifier: MediaIdentifier(77, .movie), title: "Half Watched", overview: "",
                             posterPath: "/h.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil)
        let series = MediaItem(identifier: MediaIdentifier(88, .tv), title: "Mid Season", overview: "",
                               posterPath: "/m.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil)
        let kept: [ContinueItem] = [
            .episode(EpisodeProgressStore.Entry(series: series, coord: EpisodeCoord(season: 2, episode: 3), fraction: 0.5,
                                                stillPath: "/s.jpg", resumeSeconds: 900, chosenStreamID: nil,
                                                updatedAt: Date(timeIntervalSince1970: 2_000_000))),
            .movie(film, fraction: 0.4, timeSeconds: 600),
        ]
        let writer = Self.store(.existingOwner, directory: directory)
        await writer.save(Self.savedRows, heroRowID: nil)
        await writer.saveContinue(kept)
        #expect(await Self.store(ProfileIdentity(rawValue: "kid"), directory: directory).loadContinue() == nil,
                "another profile never reads this one's row")
        #expect(await Self.store(.existingOwner, policy: Self.kidPolicy, directory: directory).loadContinue() == nil,
                "nor does a tighter policy")

        // An episode store still opening: its worker waits until the test lets it finish.
        let opening = DispatchSemaphore(value: 0)
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let episodes = EpisodeProgressStore(opening: { opening.wait(); return nil }, defaults: defaults)
        let discovery = HeldDiscovery()
        let model = HomeModel(discovery: discovery, preferences: UserPreferences(defaults: defaults),
                              episodeProgress: episodes,
                              savedHome: SavedHome(store: Self.store(.existingOwner, directory: directory)))
        let load = Task { await model.load() }
        await discovery.gate.waitUntilEntered()
        await model.savedLoad?.value

        #expect(model.continueItems.map(\.id) == kept.map(\.id), "drawn while the episode store is still opening")
        if case .episode(let entry) = model.continueItems.first {
            #expect(entry.coord == EpisodeCoord(season: 2, episode: 3) && entry.resumeSeconds == 900)
        } else {
            Issue.record("the series card did not come back as an episode")
        }

        opening.signal()
        await discovery.gate.open()
        await load.value
        #expect(model.continueItems.isEmpty, "the projection of this empty library replaces the kept row")
        await model.continueSaving?.value
        #expect(await Self.store(.existingOwner, directory: directory).loadContinue()?.isEmpty == true,
                "and is what the next launch opens on")
    }

    @Test("a staged Continue writer cannot overwrite restored authority after A→B→A")
    func heldContinueWriterCannotWinAuthorityABA() async throws {
        let directory = Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let authority = SavedPresentationWriteAuthority()
        let gate = Gate()
        let oldItem = MediaItem(identifier: MediaIdentifier(70, .movie), title: "Old", overview: "",
                                posterPath: "/old.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil)
        let currentItem = MediaItem(identifier: MediaIdentifier(71, .movie), title: "Current", overview: "",
                                    posterPath: "/current.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil)
        let old = SavedHomeStore(
            profile: .init(rawValue: "kid"), policy: "approval-a", currentPolicy: { "approval-a" },
            directory: directory, writeLease: authority.lease(), beforeContinueInstall: { await gate.enter() }
        )
        let held = Task { await old.saveContinue([.movie(oldItem, fraction: 0.2, timeSeconds: 100)]) }
        await gate.waitUntilEntered()

        authority.invalidate()
        authority.invalidate()
        let current = SavedHomeStore(
            profile: .init(rawValue: "kid"), policy: "approval-a", currentPolicy: { "approval-a" },
            directory: directory, writeLease: authority.lease()
        )
        await current.saveContinue([.movie(currentItem, fraction: 0.4, timeSeconds: 200)])
        await gate.open()
        await held.value

        #expect(await current.loadContinue()?.map(\.id) == [currentItem.identifier])
    }

    // MARK: - Fixtures

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private static let savedRows = [
        MediaRow(id: "trending", title: "Trending This Week", items: [
            MediaItem(identifier: MediaIdentifier(9, .movie), title: "Saved Title", overview: "",
                      posterPath: "/saved.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil)]),
        MediaRow(id: "gone-row", title: "Gone", items: [
            MediaItem(identifier: MediaIdentifier(10, .movie), title: "Gone Title", overview: "",
                      posterPath: "/gone.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil)])
    ]

    private static func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("den-home-\(UUID().uuidString)")
    }

    private static func store(_ profile: ProfileIdentity, policy: String = "", directory: URL) -> SavedHomeStore {
        SavedHomeStore(profile: profile, policy: policy, currentPolicy: { policy }, directory: directory)
    }

    private static func rows(_ state: Loadable<[MediaRow]>) -> [MediaRow] {
        if case .loaded(let rows) = state { return rows }
        return []
    }

    private static func rowIDs(_ state: Loadable<[MediaRow]>) -> [String] { rows(state).map(\.id) }
}

/// Holds `homeRows` until opened, and says when it was asked.
private actor Gate {
    private var entered = false
    private var opened = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        entered = true
        enteredWaiters.forEach { $0.resume() }
        enteredWaiters = []
        guard !opened else { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func open() {
        opened = true
        openWaiters.forEach { $0.resume() }
        openWaiters = []
    }
}

/// `MockDiscovery` whose Home row request is held at the gate.
private struct HeldDiscovery: Discovery {
    let gate = Gate()
    private let base = MockDiscovery()

    func homeRows() async throws -> [MediaRow] {
        await gate.enter()
        return try await base.homeRows()
    }
    func homeRecipeRows() async -> [MediaRow] { await base.homeRecipeRows() }
    func trending(_ mediaType: MediaType, _ window: TMDBClient.TrendingWindow, page: Int) async throws -> Page<MediaItem> {
        try await base.trending(mediaType, window, page: page)
    }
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
    func search(_ query: String) async throws -> [SearchItem] { try await base.search(query) }
    func detail(_ id: MediaIdentifier) async throws -> DetailBundle { try await base.detail(id) }
    func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
        try await base.person(id)
    }
    func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] {
        try await base.episodes(seriesID: seriesID, season: season)
    }
}
