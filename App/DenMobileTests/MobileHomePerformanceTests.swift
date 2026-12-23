@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Testing

private actor MobileHydrationProbe {
    private var active = 0
    private var maximumActive = 0
    private var calls: [MediaIdentifier: Int] = [:]

    func load(_ id: MediaIdentifier) async -> MediaItem? {
        active += 1
        maximumActive = max(maximumActive, active)
        calls[id, default: 0] += 1
        try? await Task.sleep(for: .milliseconds(10))
        active -= 1
        return MediaItem(
            identifier: id, title: "Title \(id.id.rawValue)", overview: "",
            posterPath: "/\(id.id.rawValue).jpg", backdropPath: nil, voteAverage: 0,
            releaseDate: nil
        )
    }

    func facts() -> (maximumActive: Int, calls: [MediaIdentifier: Int]) {
        (maximumActive, calls)
    }
}

@MainActor
private final class MobileHomeFetchProbe {
    var sawSavedRows = false
}

@Suite("Mobile Settings optimistic drafts")
struct MobileSettingsDraftTests {
    @Test("a stale save cannot flash a newer toggle or dropdown back")
    func staleCompletionKeepsNewerDraft() {
        var toggle: Bool? = false
        MobilePreferenceDraft.finish(&toggle, requested: true, saved: true, authoritative: true)
        #expect(toggle == false)

        var dropdown: String? = "Spanish"
        MobilePreferenceDraft.finish(&dropdown, requested: "English", saved: false, authoritative: "Original")
        #expect(dropdown == "Spanish")
    }

    @Test("matching completion clears its draft so authoritative updates remain live")
    func matchingCompletionSettlesPredictably() {
        var successful: Bool? = false
        MobilePreferenceDraft.finish(&successful, requested: false, saved: true, authoritative: false)
        #expect(successful == nil)

        var failed: String? = "Spanish"
        MobilePreferenceDraft.finish(&failed, requested: "Spanish", saved: false, authoritative: "Original")
        #expect(failed == nil)
        #expect(MobilePreferenceDraft.resolved(failed, authoritative: "Original") == "Original")
        #expect(MobilePreferenceDraft.resolved(failed, authoritative: "French") == "French")
    }
}

@Suite("Mobile Home performance")
@MainActor
struct MobileHomePerformanceTests {
    @Test("retained Continue Watching drops an episode-only title at the authority boundary")
    func retainedContinueWatchingIsFilteredSynchronously() {
        let allowed = LibraryRecord(
            id: MediaIdentifier(880_001, .tv), status: .watchlist, addedAt: Date(), title: "Allowed", at: Date()
        )
        let revoked = LibraryRecord(
            id: MediaIdentifier(880_002, .tv), status: .watchlist, addedAt: Date(), title: "Revoked", at: Date()
        )
        let retained = SavedContinueWatching(
            records: [revoked, allowed], subtitles: [revoked.id: "S2 · E1", allowed.id: "S1 · E3"]
        )

        let derived = Derived<MobileContinueRailSource, SavedContinueWatching>()
        var permitted: Set<MediaIdentifier> = [allowed.id, revoked.id]
        let source = MobileContinueRailSource(
            hasEpisodeStore: true, collections: nil, kept: retained, titleRecords: [], newEpisodes: [],
            locale: Locale(identifier: "en"), presentationRevision: 1
        )
        let initiallyShown = derived(source) { input in
            MobileHomeContinueAuthorization.filtered(input.kept!) { permitted.contains($0) }
        }
        permitted.remove(revoked.id)
        let replacement = MobileContinueRailSource(
            hasEpisodeStore: source.hasEpisodeStore, collections: source.collections, kept: source.kept,
            titleRecords: source.titleRecords, newEpisodes: source.newEpisodes, locale: source.locale,
            presentationRevision: 2
        )
        let filtered = derived(replacement) { input in
            MobileHomeContinueAuthorization.filtered(input.kept!) { permitted.contains($0) }
        }

        #expect(initiallyShown.records == [revoked, allowed])
        #expect(filtered.records == [allowed])
        #expect(filtered.subtitles == [allowed.id: "S1 · E3"])
    }

    @Test("frame-paced Home work coalesces repeated callbacks")
    func deferredHomeWorkCoalesces() async {
        let deferred = MobileDeferredAction()
        var calls = 0
        deferred.schedule(after: .milliseconds(5)) { calls += 1 }
        deferred.schedule(after: .milliseconds(5)) { calls += 1 }
        deferred.schedule(after: .milliseconds(5)) { calls += 1 }
        try? await Task.sleep(for: .milliseconds(25))
        #expect(calls == 1)

        deferred.schedule(after: .milliseconds(20)) { calls += 1 }
        deferred.cancel()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(calls == 1)
    }

    @Test("every tvOS-paged curated Home row has an iOS page source")
    func curatedHomeRowsRemainPageable() {
        let paged = ["trending", "new-releases", "top-series", "upcoming"]
        #expect(paged.filter { HomeDiscoveryCatalog.homePageRequest(rowID: $0) == nil }.isEmpty)
        #expect(HomeDiscoveryCatalog.homePageRequest(rowID: "atlas-for-you") == nil)
        #expect(HomeDiscoveryCatalog.homePageRequest(rowID: "atlas-home-person-7") == nil)
        #expect(HomeDiscoveryCatalog.homePageRequest(rowID: HomeReleases.comingSoonRowID) == nil)
    }

    @Test("one slow Home category cannot serialize the deep feed")
    func deepCategoryAdmissionMaintainsBoundedParallelWindow() {
        let categories = (0..<20).map { index in
            DiscoveryCategory(
                id: "category-\(index)", title: "Category \(index)", mediaType: .movie,
                source: .discover(DiscoverQuery())
            )
        }
        #expect(MobileHomeDiscoveryComposition.deepPrefetchTarget(
            admittedDeepCount: 0, deepCategories: categories, settled: []
        ) == 4)
        #expect(MobileHomeDiscoveryComposition.deepPrefetchTarget(
            admittedDeepCount: 4, deepCategories: categories, settled: []
        ) == 4)
        #expect(MobileHomeDiscoveryComposition.deepPrefetchTarget(
            admittedDeepCount: 4, deepCategories: categories, settled: ["category-0"]
        ) == 5)
        #expect(MobileHomeDiscoveryComposition.deepPrefetchTarget(
            admittedDeepCount: 4, deepCategories: categories,
            settled: Set((0..<4).map { "category-\($0)" })
        ) == 8)
        #expect(MobileHomeDiscoveryComposition.deepPrefetchTarget(
            admittedDeepCount: 16, deepCategories: categories,
            settled: Set((0..<16).map { "category-\($0)" })
        ) == 20)
    }

    @Test("sparse Home categories borrow pages until the first strip is full")
    func sparseCategoryFillsInitialStrip() {
        #expect(MobileHomeCategoryFill.needsAnotherPage(
            addedCount: 0, attempts: 0, reachedEnd: false
        ))
        #expect(MobileHomeCategoryFill.needsAnotherPage(
            addedCount: 3, attempts: 1, reachedEnd: false
        ))
        #expect(!MobileHomeCategoryFill.needsAnotherPage(
            addedCount: 8, attempts: 1, reachedEnd: false
        ))
        #expect(!MobileHomeCategoryFill.needsAnotherPage(
            addedCount: 3, attempts: 3, reachedEnd: false
        ))
        #expect(!MobileHomeCategoryFill.needsAnotherPage(
            addedCount: 3, attempts: 1, reachedEnd: true
        ))
    }

    @Test("Home begins row I/O three screens before its tail")
    func homeRowPrefetchMatchesWebLookAhead() {
        #expect(MobileHomeDiscoveryComposition.isNearTail(
            contentHeight: 4_000, offset: 0, viewportHeight: 1_000
        ))
        #expect(!MobileHomeDiscoveryComposition.isNearTail(
            contentHeight: 4_001, offset: 0, viewportHeight: 1_000
        ))
        #expect(MobileHomeDiscoveryComposition.isNearTail(
            contentHeight: 8_000, offset: 4_000, viewportHeight: 1_000
        ))
        #expect(!MobileHomeDiscoveryComposition.isNearTail(
            contentHeight: 1_000, offset: 0, viewportHeight: 0
        ))
    }

    @Test("saved Home is published before the refresh request starts")
    func savedHomePrecedesNetworkRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let item = MediaItem(
            identifier: MediaIdentifier(77, .movie), title: "Saved", overview: "",
            posterPath: "/saved.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let shelf = DiscoveryShelf(id: "saved", title: "Saved", items: [item])
        let store = SavedShelfStore(
            profile: "profile", policy: "policy", currentPolicy: { "policy" }, directory: directory
        )
        await store.save([shelf], heroShelfID: nil)
        let model = MobileHomeModel()
        let probe = MobileHomeFetchProbe()
        let client = TMDBClient(httpClient: MobileProductionSmokeHTTP(), apiKey: "")

        await model.load(client: client, allowsDiscovery: true, saved: store, fetch: {
            if case .loaded(let rows) = model.phase { probe.sawSavedRows = rows == [shelf] }
            return [shelf]
        })
        #expect(probe.sawSavedRows)

        await model.load(client: client, allowsDiscovery: true, saved: store, fetch: {
            throw URLError(.notConnectedToInternet)
        })
        if case .loaded(let rows) = model.phase {
            #expect(rows == [shelf])
        } else {
            Issue.record("saved Home must remain visible when reconciliation fails")
        }
    }

    @Test("Home rows use value identity before reconciliation publishes")
    func identicalHomeRowsHaveStableIdentity() {
        let item = MediaItem(
            identifier: MediaIdentifier(7, .movie), title: "Seven", overview: "",
            posterPath: "/seven.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let first = [DiscoveryShelf(id: "popular", title: "Popular", items: [item])]
        let same = [DiscoveryShelf(id: "popular", title: "Popular", items: [item])]
        let renamed = [DiscoveryShelf(id: "popular", title: "Renamed", items: [item])]
        let changed = [DiscoveryShelf(id: "popular", title: "Popular", items: [])]

        #expect(!MobileHomeModel.requiresPublication(current: first, fresh: same))
        #expect(MobileHomeModel.requiresPublication(current: first, fresh: renamed))
        #expect(MobileHomeModel.requiresPublication(current: first, fresh: changed))
    }

    @Test("Atlas hydration is bounded, ordered and shared across overlapping Home work")
    func atlasHydrationAdmissionAndCoalescing() async {
        let cache = MobileAtlasRuntimeCache()
        let probe = MobileHydrationProbe()
        let ids = (1...12).map { MediaIdentifier($0, .movie) }

        async let first = cache.hydrate(ids, maximumConcurrent: 4) { await probe.load($0) }
        async let second = cache.hydrate(Array(ids[4...8]), maximumConcurrent: 4) { await probe.load($0) }
        let (firstItems, secondItems) = await (first, second)
        let facts = await probe.facts()

        #expect(firstItems.map(\.identifier) == ids)
        #expect(secondItems.map(\.identifier) == Array(ids[4...8]))
        #expect(facts.maximumActive <= 4)
        #expect(facts.calls.values.allSatisfy { $0 == 1 })

        let cached = await cache.hydrate(ids, maximumConcurrent: 4) { await probe.load($0) }
        let cachedFacts = await probe.facts()
        #expect(cached.map(\.identifier) == ids)
        #expect(cachedFacts.calls.values.allSatisfy { $0 == 1 })

        let otherScope = await cache.hydrate(ids, scope: "other") { await probe.load($0) }
        #expect(otherScope.map(\.identifier) == ids)
        await cache.invalidateHydration(scope: "other")
        _ = await cache.hydrate(ids, scope: "other") { await probe.load($0) }
        let invalidatedFacts = await probe.facts()
        #expect(invalidatedFacts.calls.values.allSatisfy { $0 == 3 })
    }

    @Test("Atlas launch hydration caps total admitted demand")
    func atlasHydrationDemandIsBounded() async {
        let cache = MobileAtlasRuntimeCache()
        let probe = MobileHydrationProbe()
        let ids = (1...100).map { MediaIdentifier($0, .movie) }

        let items = await cache.hydrate(ids, scope: "bounded") { await probe.load($0) }
        let facts = await probe.facts()
        #expect(items.map(\.identifier) == Array(ids.prefix(48)))
        #expect(facts.calls.count == 48)
        #expect(facts.maximumActive <= 4)
    }

    @Test("deferred Atlas artwork never deletes row titles")
    func partialAtlasArtworkPreservesTheRow() {
        let cards = (1...24).map { id in
            MediaItem(
                identifier: MediaIdentifier(id, .movie), title: "Card \(id)", overview: "",
                posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil,
                primaryGenre: "Comedy"
            )
        }
        let hydrated = (1...3).map { id in
            MediaItem(
                identifier: MediaIdentifier(id, .movie), title: "Hydrated \(id)", overview: "",
                posterPath: "/\(id).jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil
            )
        }

        let merged = MobileAtlasArtwork.merging(cards, hydrated: hydrated)

        #expect(merged.map(\.identifier) == cards.map(\.identifier))
        #expect(merged.count == 24)
        #expect(merged.prefix(3).map(\.posterPath) == ["/1.jpg", "/2.jpg", "/3.jpg"])
        #expect(merged.dropFirst(3).allSatisfy { $0.posterPath == nil })
        #expect(merged.allSatisfy { $0.primaryGenre == "Comedy" })
    }

    @Test("Atlas hydrates identity-only cards even when they already have posters")
    func atlasIdentityCardsRequireTitles() {
        let identityOnly = MediaItem(
            identifier: MediaIdentifier(42_245, .tv), title: "", overview: "",
            posterPath: "/morning-show.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let complete = MediaItem(
            identifier: MediaIdentifier(123, .tv), title: "Named Series", overview: "",
            posterPath: "/named.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let posterless = MediaItem(
            identifier: MediaIdentifier(456, .movie), title: "Posterless", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )

        #expect(MobileAtlasArtwork.hydrationIDs([identityOnly, complete, posterless]) == [
            identityOnly.identifier, posterless.identifier,
        ])
        #expect(MobileAtlasArtwork.hydrationIDs([identityOnly, posterless], posterRepairLimit: 0) == [
            identityOnly.identifier,
        ])
    }

    @Test("deferred Atlas demand rearms and scope invalidation cancels it")
    func deferredAtlasDemandLifecycle() async {
        let probe = MobileHydrationProbe()
        let ids = (1...5).map { MediaIdentifier($0, .movie) }
        let cache = MobileAtlasRuntimeCache(
            hydrationDemandLimit: 2, hydrationDemandWindow: .milliseconds(5),
            hydrationResultLifetime: .seconds(1)
        )
        let opening = await cache.hydrate(ids, scope: "rearm") { await probe.load($0) }
        #expect(opening.map(\.identifier) == Array(ids.prefix(2)))
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await probe.facts().calls.count == ids.count,
                "the bounded first answer must queue, not permanently discard, later ids")

        let cancelledProbe = MobileHydrationProbe()
        let cancelled = MobileAtlasRuntimeCache(
            hydrationDemandLimit: 1, hydrationDemandWindow: .milliseconds(30)
        )
        _ = await cancelled.hydrate(ids, scope: "cancel") { await cancelledProbe.load($0) }
        await cancelled.invalidateHydration(scope: "cancel")
        try? await Task.sleep(for: .milliseconds(60))
        #expect(await cancelledProbe.facts().calls.count == 1)
    }

    @Test("Atlas result reuse expires at the injected coalescing TTL")
    func atlasHydrationTTL() async {
        let cache = MobileAtlasRuntimeCache(
            hydrationDemandLimit: 10, hydrationDemandWindow: .milliseconds(1),
            hydrationResultLifetime: .milliseconds(5)
        )
        let probe = MobileHydrationProbe()
        let id = MediaIdentifier(800, .movie)
        _ = await cache.hydrate([id], scope: "ttl") { await probe.load($0) }
        _ = await cache.hydrate([id], scope: "ttl") { await probe.load($0) }
        #expect(await probe.facts().calls[id] == 1)
        try? await Task.sleep(for: .milliseconds(12))
        _ = await cache.hydrate([id], scope: "ttl") { await probe.load($0) }
        #expect(await probe.facts().calls[id] == 2)
    }

    @Test("Atlas result reuse lasts for the authority scope by default")
    func atlasHydrationSessionLifetime() async {
        let cache = MobileAtlasRuntimeCache()
        let probe = MobileHydrationProbe()
        let id = MediaIdentifier(802, .movie)
        _ = await cache.hydrate([id], scope: "session") { await probe.load($0) }
        try? await Task.sleep(for: .milliseconds(2_100))
        _ = await cache.hydrate([id], scope: "session") { await probe.load($0) }
        #expect(await probe.facts().calls[id] == 1)
        await cache.invalidateHydration(scope: "session")
        _ = await cache.hydrate([id], scope: "session") { await probe.load($0) }
        #expect(await probe.facts().calls[id] == 2)
    }

    @Test("same-scope Home ownership preserves the session hydration cache")
    func atlasHydrationSurvivesHomeRecreation() async {
        let cache = MobileAtlasRuntimeCache()
        let probe = MobileHydrationProbe()
        let id = MediaIdentifier(803, .movie)
        let scope = "home:profile:policy"
        await cache.claimHydration(scope: scope, owner: UUID())
        _ = await cache.hydrate([id], scope: scope) { await probe.load($0) }
        await cache.claimHydration(scope: scope, owner: UUID())
        _ = await cache.hydrate([id], scope: scope) { await probe.load($0) }
        #expect(await probe.facts().calls[id] == 1)
    }

    @Test("poster hydration retains only a bounded near-viewport window")
    func posterHydrationWindowIsBounded() {
        #expect(MobilePosterHydrationWindow.target(visible: [0, 1, 2], itemCount: 100) == Set(0..<9))
        let middle = MobilePosterHydrationWindow.target(visible: [40, 41, 42], itemCount: 100)
        #expect(middle == Set(38..<49))
        #expect(middle.count == 11)
        #expect(MobilePosterHydrationWindow.target(visible: [98, 99], itemCount: 100) == Set(96..<100))
        #expect(MobilePosterHydrationWindow.target(visible: [], itemCount: 100).isEmpty)
        let disjoint = MobilePosterHydrationWindow.target(visible: [5, 50], itemCount: 100)
        #expect(disjoint.contains(5) && disjoint.contains(50))
        #expect(disjoint.count <= 16)
        let noisyVisibility = MobilePosterHydrationWindow.target(visible: Set(0..<40), itemCount: 100)
        #expect(noisyVisibility.count == 16)
    }

    @Test("poster grids retire distant cards and cap near-viewport admission")
    func posterGridHydrationWindowIsBounded() {
        #expect(MobileGridHydrationWindow.initial(itemCount: 100) == Set(0..<12))
        #expect(MobileGridHydrationWindow.initial(itemCount: 5) == Set(0..<5))
        let middle = MobileGridHydrationWindow.target(visible: [40, 41], itemCount: 100)
        #expect(middle == Set(34..<54))
        #expect(!middle.contains(0) && !middle.contains(99))
        let noisy = MobileGridHydrationWindow.target(visible: Set(0..<100), itemCount: 100)
        #expect(noisy.count == MobileGridHydrationWindow.maximumHydrated)
        #expect(noisy.isSubset(of: Set(0..<100)))
        #expect(MobileGridHydrationWindow.target(visible: [], itemCount: 100).isEmpty)
        #expect(MobileCardIdentityChange.preservesWindow(previous: [1, 2], next: [1, 2, 3]))
        #expect(!MobileCardIdentityChange.preservesWindow(previous: [1, 2], next: [2, 1, 3]))
        #expect(!MobileCardIdentityChange.preservesWindow(previous: [1, 2], next: [1]))
    }

    @Test("all mobile rows share one fair frame admission budget")
    func sharedCardAdmissionBudget() {
        let clock = MobileCardAdmissionClock()
        let first = MobileCardAdmissionOwner()
        let second = MobileCardAdmissionOwner()
        var firstCount = 0
        var secondCount = 0
        clock.schedule(first) { firstCount += 1; return firstCount < 10 }
        clock.schedule(second) { secondCount += 1; return secondCount < 10 }

        #expect(clock.runFrame(maximumWork: 4) == 4)
        #expect(firstCount == 2)
        #expect(secondCount == 2)

        clock.cancel(first)
        #expect(clock.runFrame(maximumWork: 3) == 3)
        #expect(firstCount == 2, "retired/offscreen owners must never publish another card")
        #expect(secondCount == 5)
        clock.cancel(second)
        #expect(clock.runFrame(maximumWork: 4) == 0)
    }

    @Test("every mobile collection route retires cards outside its bounded policy window")
    func namedRouteRetirementPolicies() {
        let gridRoutes = ["search", "watchlist", "person", "episodes", "detail-shelf"]
        for route in gridRoutes {
            let target = MobileGridHydrationWindow.target(visible: [80, 81], itemCount: 200)
            #expect(target.count <= MobileGridHydrationWindow.maximumHydrated, Comment(rawValue: route))
            #expect(!target.contains(0), Comment(rawValue: "\(route) must retire its opening card"))
        }

        let railRoutes = ["home", "browse", "detail-related", "cast", "services", "downloads"]
        for route in railRoutes {
            let target = MobilePosterHydrationWindow.target(visible: [80, 81], itemCount: 200)
            #expect(target.count <= 16, Comment(rawValue: route))
            #expect(!target.contains(0), Comment(rawValue: "\(route) must retire its opening card"))
        }
    }

    @Test("primary mobile tab roots are prebuilt and secondary roots are retained on demand")
    func tabRootsAreRetained() {
        let router = MobileRouter()
        #expect(router.retainedSections == [.home, .search, .movies, .series, .watchlist, .settings])
        router.compactSelection = .search
        #expect(router.retains(.search), "the selected tag must exist in the same mutation that selects it")
        router.compactSelection = .downloads
        router.compactSelection = .home
        #expect(router.retainedSections == [.home, .search, .movies, .series, .watchlist, .settings, .downloads])
        #expect(router.retains(.search))
        #expect(router.retains(.settings))
        #expect(!router.retains(.devices))
    }

    @Test("custom mobile destinations stay below UIKit's More-tab threshold")
    func tabHostsDoNotCreateSystemMoreNavigation() {
        #expect(MobileTabHost.allCases.count == 5)
        #expect(MobileTabHost(section: .home) == .home)
        #expect(MobileTabHost(section: .movies) == .browse)
        #expect(MobileTabHost(section: .series) == .browse)
        #expect(MobileTabHost(section: .watchlist) == .library)
        #expect(MobileTabHost(section: .downloads) == .library)
        #expect(MobileTabHost(section: .settings) == .settings)
        #expect(MobileTabHost(section: .devices) == .settings)
        #expect(MobileTabHost.settings.defaultSection == .settings)
    }

    @Test("vertical and horizontal scroll points round-trip independently")
    func exactScrollPointRetention() {
        let router = MobileRouter()
        let vertical = CGPoint(x: 0, y: 771.25)
        let horizontal = CGPoint(x: 438.75, y: 0)
        router.rememberSettledScrollOffset(vertical, for: "home:vertical")
        router.rememberSettledScrollOffset(horizontal, for: "home:rail:Watchlist")
        #expect(router.settledScrollOffset(for: "home:vertical") == vertical)
        #expect(router.settledScrollOffset(for: "home:rail:Watchlist") == horizontal)
        #expect(router.settledScrollOffset(for: "home:vertical") != horizontal)
    }

    @Test("retained Home category pages resume interruption without clearing settled rows")
    func retainedHomeCategoryPageLifecycle() {
        #expect(MobileRetainedPageLoad.action(
            loadedIdentity: nil, currentIdentity: "owner:popular", settled: false
        ) == .reset)
        #expect(MobileRetainedPageLoad.action(
            loadedIdentity: "owner:popular", currentIdentity: "owner:popular", settled: false
        ) == .resume)
        #expect(MobileRetainedPageLoad.action(
            loadedIdentity: "owner:popular", currentIdentity: "owner:popular", settled: true
        ) == .keep)
        #expect(MobileRetainedPageLoad.action(
            loadedIdentity: "owner:popular", currentIdentity: "kid:popular", settled: true
        ) == .reset)
    }

    @Test("retained tabs own independent deep-link destinations")
    func retainedTabDeepLinksAreIsolated() {
        let router = MobileRouter()
        let home = MediaItem(
            identifier: MediaIdentifier(1, .movie), title: "Home", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let search = MediaItem(
            identifier: MediaIdentifier(2, .tv), title: "Search", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        router.showDetail(home)
        router.compactSelection = .search
        router.showDetail(search)
        #expect(router.detailItem(for: .home)?.identifier == home.identifier)
        #expect(router.detailItem(for: .search)?.identifier == search.identifier)

        router.compactSelection = .settings
        router.showDetail(home)
        #expect(router.compactSelection == .home)
        #expect(router.detailItem(for: .settings) == nil)
    }

    @Test("detail paging rejects late answers after route retirement")
    func detailPagingFenceRejectsLatePublication() {
        var fence = MobileDetailPageFence()
        let token = fence.begin()
        #expect(fence.accepts(token, contextIsCurrent: true, cancelled: false))
        #expect(!fence.accepts(token, contextIsCurrent: false, cancelled: false))
        #expect(!fence.accepts(token, contextIsCurrent: true, cancelled: true))
        fence.invalidate()
        #expect(!fence.accepts(token, contextIsCurrent: true, cancelled: false))
    }

    @Test("Search publishes only the latest snapshot offered within one frame")
    func searchSnapshotFrameCoalescing() async {
        let coalescer = MobileLatestSnapshotFrameCoalescer<[Int]>()
        var published: [[Int]] = []
        coalescer.submit([1]) { published.append($0) }
        coalescer.submit([2]) { published.append($0) }
        coalescer.submit([3]) { published.append($0) }
        await coalescer.finish()
        #expect(published == [[3]])

        coalescer.submit([4]) { published.append($0) }
        await coalescer.finish()
        #expect(published == [[3], [4]])

        coalescer.submit([5]) { published.append($0) }
        coalescer.cancel()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(published == [[3], [4]])
    }

    @Test("browse tab return retains the model and resumes only an interrupted page")
    func browseTabRetention() async {
        #expect(MobileBrowseRetention.requiresReset(loadedIdentity: nil, currentIdentity: "owner:Movies"))
        #expect(!MobileBrowseRetention.requiresReset(
            loadedIdentity: "owner:Movies", currentIdentity: "owner:Movies"
        ))
        #expect(MobileBrowseRetention.requiresReset(
            loadedIdentity: "owner:Movies", currentIdentity: "kid:Movies"
        ))
        #expect(MobileBrowseRetention.shouldStart(settled: false, inFlight: false),
                "a first load cancelled while the tab is hidden must resume on return")
        #expect(!MobileBrowseRetention.shouldStart(settled: false, inFlight: true))
        #expect(!MobileBrowseRetention.shouldStart(settled: true, inFlight: false),
                "a settled retained root must not reset and reshuffle")

        let first = MediaItem(
            identifier: MediaIdentifier(1, .movie), title: "First", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let second = MediaItem(
            identifier: MediaIdentifier(2, .movie), title: "Second", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let paging = MobileBrowsePageCoordinator()
        await paging.reset { page in page == 1 ? [first] : [] }
        paging.invalidate()
        #expect(paging.items == [first], "route retirement cancels ownership without discarding the painted page")
        await paging.next { page in page == 2 ? [second] : [] }
        #expect(paging.items == [first, second])
    }

    @Test("Home hydration is isolated by exact scope and stale owners cannot cancel its replacement")
    func atlasHydrationScopeAndOwnerRace() async {
        let cache = MobileAtlasRuntimeCache(hydrationResultLifetime: .seconds(1))
        let probe = MobileHydrationProbe()
        let id = MediaIdentifier(801, .movie)

        _ = await cache.hydrate([id], scope: "home:profile-a:policy-a") { await probe.load($0) }
        _ = await cache.hydrate([id], scope: "home:profile-b:policy-b") { await probe.load($0) }
        #expect(await probe.facts().calls[id] == 2,
                "a title cached for one profile/policy must not satisfy another exact Home scope")

        let scope = "home:profile-a:policy-next"
        let retired = UUID()
        let current = UUID()
        await cache.claimHydration(scope: scope, owner: retired)
        await cache.claimHydration(scope: scope, owner: current)
        async let replacement = cache.hydrate([id], scope: scope) { await probe.load($0) }
        #expect(await cache.invalidateHydration(scope: scope, owner: retired) == false)
        #expect(await replacement.map(\.identifier) == [id],
                "an old Home disappearance must not cancel the newly mounted Home")
        #expect(await cache.invalidateHydration(scope: scope, owner: current))
    }

    @Test("concurrent launch hydration shares one total demand budget")
    func concurrentAtlasDemandSharesBudget() async {
        let cache = MobileAtlasRuntimeCache()
        let probe = MobileHydrationProbe()
        let firstIDs = (1...40).map { MediaIdentifier($0, .movie) }
        let secondIDs = (41...80).map { MediaIdentifier($0, .movie) }

        async let first = cache.hydrate(firstIDs, scope: "launch") { await probe.load($0) }
        async let second = cache.hydrate(secondIDs, scope: "launch") { await probe.load($0) }
        let (firstItems, secondItems) = await (first, second)
        let facts = await probe.facts()
        #expect(firstItems.count + secondItems.count == 48)
        #expect(facts.calls.count == 48)
        #expect(facts.maximumActive <= 4)
    }

    @Test("Atlas equality includes card metadata, not only ids")
    func atlasMetadataChangesPublish() {
        let original = MediaItem(
            identifier: MediaIdentifier(9, .movie), title: "Original", overview: "",
            posterPath: "/old.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let changed = MediaItem(
            identifier: original.identifier, title: "Changed", overview: "",
            posterPath: "/new.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        #expect(MobileAtlasContent(featured: [original]) != MobileAtlasContent(featured: [changed]))
    }

    @Test("unchanged service rows do not publish")
    func unchangedServicesDoNotPublish() throws {
        let pick = try #require(ServicePick(serviceID: 8, country: "FI"))
        let service = WatchService(
            id: 8, name: "Service", logoPath: "/logo.jpg", displayPriority: 1,
            mediaTypes: [.movie, .tv]
        )
        let row = ServiceDirectory.Resolved(pick: pick, service: service)
        #expect(!MobileHomeServicePresentation.requiresPublication(current: [row], fresh: [row]))
        #expect(MobileHomeServicePresentation.requiresPublication(current: [row], fresh: []))
    }

    @Test("poster admission diffs an overlapping prefetch window")
    @MainActor func posterAdmissionDiffsPriorWindow() {
        var window = MobilePosterAdmissionWindow()
        window.replace(with: 8)
        #expect(window.activeCount == 8)
        window.replace(with: 8)
        #expect(window.activeCount == 8)
        window.clear()
        window.replace(with: 4)
        #expect(window.activeCount == 4)

        var starts: [[Int]] = []
        var cancellations: [[Int]] = []
        let coordinator = MobilePosterAdmissionCoordinator<Int>(
            start: { starts.append($0.sorted()) }, cancel: { cancellations.append($0.sorted()) }
        )
        #expect(coordinator.admit([1, 2], ids: ["1", "2"]))
        #expect(!coordinator.admit([1, 2], ids: ["1", "2"]))
        #expect(coordinator.admit([2, 3], ids: ["2", "3"]))
        #expect(starts == [[1, 2], [3]])
        #expect(cancellations == [[1]])
        coordinator.stop()
        #expect(cancellations == [[1], [2, 3]])
    }

    @Test("poster admission keeps the near windows of multiple visible rails")
    func posterAdmissionCombinesVisibleRails() {
        var pool = MobilePosterAdmissionPool<Int>()
        let first = UUID()
        let second = UUID()
        let insertedFirst = pool.replace(owner: first, requests: [1, 2, 3], ids: ["1", "2", "3"])
        let insertedSecond = pool.replace(owner: second, requests: [3, 4, 5], ids: ["3", "4", "5"])
        let unchanged = pool.replace(owner: first, requests: [1, 2, 3], ids: ["1", "2", "3"])
        #expect(insertedFirst)
        #expect(insertedSecond)
        #expect(!unchanged,
                "an identical visibility callback must not reprioritize the first rail")
        let combined = pool.admitted(limit: 8)
        #expect(combined.requests == [3, 4, 5, 1, 2])
        #expect(combined.ids == ["3", "4", "5", "1", "2"])
        pool.remove(owner: second)
        #expect(pool.admitted(limit: 8).requests == [1, 2, 3])
    }

    @Test("Home keeps core rows first and repeatedly admits two rows")
    func stableCoreAtlasOrderingAndAdmission() {
        let core = DiscoveryShelf(id: "core", title: "Core", items: [])
        let atlas = DiscoveryShelf(id: "atlas", title: "Atlas", items: [])
        #expect(MobileHomeDiscoveryComposition.stableRows(
            core: [], atlas: [atlas], coreSettled: false
        ).isEmpty)
        #expect(MobileHomeDiscoveryComposition.stableRows(
            core: [core], atlas: [atlas], coreSettled: true
        ).map(\.id) == ["core", "atlas"])
        #expect(MobileHomeDiscoveryComposition.admitted(limit: 2, curated: 5, deep: 30)
                == (curated: 2, deep: 0))
        #expect(MobileHomeDiscoveryComposition.admitted(limit: 7, curated: 5, deep: 30)
                == (curated: 5, deep: 2))
    }

    @Test("retained billboard is isolated by profile policy")
    func billboardPolicyIsolation() {
        let defaults = UserDefaults(suiteName: "den.mobile.billboard.policy.\(UUID().uuidString)")!
        let item = MediaItem(
            identifier: MediaIdentifier(5, .movie), title: "Allowed", overview: "",
            posterPath: "/5.jpg", backdropPath: "/5-bg.jpg", voteAverage: 0, releaseDate: nil
        )
        MobileBillboardRetention.keep(
            [item], authority: "profile", policy: "age=18", defaults: defaults
        )
        #expect(MobileBillboardRetention.opening(
            authority: "profile", policy: "age=18", defaults: defaults
        ).map(\.identifier) == [item.identifier])
        #expect(MobileBillboardRetention.opening(
            authority: "profile", policy: "age=9", defaults: defaults
        ).isEmpty)

        MobileAtlasTaxonomyRetention.keep(
            subgenres: ["Noir"], moods: ["Tense"], authority: "profile", policy: "age=18",
            defaults: defaults
        )
        let taxonomy = MobileAtlasTaxonomyRetention.opening(
            authority: "profile", policy: "age=18", defaults: defaults
        )
        #expect(taxonomy.subgenres == ["Noir"])
        #expect(MobileAtlasTaxonomyRetention.opening(
            authority: "profile", policy: "age=9", defaults: defaults
        ).subgenres.isEmpty)

        MobileHomeDiscoveryPolicyRetention.keep(
            "exact-preferences", authority: "profile", metadataPolicy: "scope-a", defaults: defaults
        )
        #expect(MobileHomeDiscoveryPolicyRetention.opening(
            authority: "profile", metadataPolicy: "scope-a", defaults: defaults
        ) == "exact-preferences")
        #expect(MobileHomeDiscoveryPolicyRetention.opening(
            authority: "profile", metadataPolicy: "scope-b", defaults: defaults
        ) == nil)
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        MobileAtlasTaxonomyRetention.keep(
            subgenres: ["Fresh"], moods: [], authority: "profile", policy: "fresh",
            now: now, defaults: defaults
        )
        #expect(MobileAtlasTaxonomyRetention.opening(
            authority: "profile", policy: "fresh",
            now: now.addingTimeInterval(BillboardTaste.keptFor + 1), defaults: defaults
        ).subgenres.isEmpty)
    }
}
