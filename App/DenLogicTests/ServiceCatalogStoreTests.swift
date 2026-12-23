import DenKit
import Foundation
import Testing
@testable import Den

/// SVC-1 — the service-directory store: per-region caching, "empty is a valid state", and the load
/// bookkeeping that a superseded load must not clobber.
@MainActor
@Suite("ServiceCatalogStore (SVC-1)")
struct ServiceCatalogStoreTests {
    /// A `Discovery` whose `watchServices()` we control, counting calls so we can prove caching.
    private final class StubDiscovery: Discovery, @unchecked Sendable {
        var result: Result<ServiceCatalog, any Error> = .success(.empty)
        var callCount = 0
        /// Held until released, so a load can be observed mid-flight.
        var gate: CheckedContinuation<Void, Never>?
        var waitForGate = false

        func watchServices() async throws -> ServiceCatalog {
            callCount += 1
            if waitForGate {
                await withCheckedContinuation { self.gate = $0 }
            }
            return try result.get()
        }
        func releaseGate() { gate?.resume(); gate = nil }

        // Unused by these tests — the protocol's extension defaults cover the rest.
        func homeRows() async throws -> [MediaRow] { [] }
        func homeRecipeRows() async -> [MediaRow] { [] }
        func movies(_ catalog: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func series(_ catalog: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { [] }
        func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] { [] }
        func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem] { [] }
        func search(_ query: String) async throws -> [SearchItem] { [] }
        func detail(_ id: MediaIdentifier) async throws -> DetailBundle { try await MockDiscovery().detail(id) }
        func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
            try await MockDiscovery().person(id)
        }
        func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { [] }
    }

    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "svc-\(UUID().uuidString)")!
    }

    /// The region the store will actually resolve — a stub must answer for the SAME region the store asks
    /// about, exactly as the real discovery layer does, or the per-region cache can never hit.
    private var activeRegion: String { UserPreferences.effectiveWatchRegion() ?? "" }

    private func catalog(_ region: String, _ ids: [Int]) -> ServiceCatalog {
        ServiceCatalog(region: region, services: ids.enumerated().map { index, id in
            WatchService(id: id, name: "Service \(id)", logoPath: nil,
                         displayPriority: index, mediaTypes: [.movie, .tv])
        })
    }

    @Test("a successful load publishes the directory and caches it per region")
    func test_store_loadsAndCaches() async {
        let shared = defaults()
        let stub = StubDiscovery()
        stub.result = .success(catalog(activeRegion, [8, 1899]))

        let store = ServiceCatalogStore(defaults: shared)
        store.load(using: stub)
        await store.loaded()
        #expect(store.catalog.services.count == 2)
        #expect(store.isLoading == false)

        // A fresh store over the same defaults serves the cache without a second fetch.
        let reopened = ServiceCatalogStore(defaults: shared)
        let coldStub = StubDiscovery()
        coldStub.result = .success(.empty)
        reopened.load(using: coldStub)
        await reopened.loaded()
        #expect(reopened.catalog.services.count == 2, "should paint from cache before any network answer")
    }

    @Test("a repeat load with a populated catalog does not refetch")
    func test_store_repeatLoadIsNoOp() async {
        let stub = StubDiscovery()
        stub.result = .success(catalog(activeRegion, [8]))
        let store = ServiceCatalogStore(defaults: defaults())
        store.load(using: stub)
        await store.loaded()
        store.load(using: stub)
        store.load(using: stub)
        await store.loaded()
        #expect(stub.callCount == 1)
    }

    /// A failure must keep whatever we had and never leave `isLoading` stuck — the surfaces hide on empty,
    /// so a wedged spinner would be the visible symptom.
    @Test("a failed load keeps the prior catalog and clears isLoading")
    func test_store_failureKeepsPriorAndUnsticks() async {
        let shared = defaults()
        let good = StubDiscovery()
        good.result = .success(catalog(activeRegion, [8]))
        let store = ServiceCatalogStore(defaults: shared)
        store.load(using: good)
        await store.loaded()

        let reopened = ServiceCatalogStore(defaults: shared)
        let failing = StubDiscovery()
        failing.result = .failure(URLError(.notConnectedToInternet))
        reopened.load(using: failing)
        await reopened.loaded()
        #expect(reopened.catalog.services.count == 1, "cache retained across a failure")
        #expect(reopened.isLoading == false)
    }

    @Test("a failed home load retries successfully in the same store")
    func test_store_homeFailureRecovers() async {
        let stub = StubDiscovery()
        stub.result = .failure(URLError(.notConnectedToInternet))
        let store = ServiceCatalogStore(defaults: defaults())

        store.load(using: stub)
        await store.loaded()
        #expect(store.directoryState(for: activeRegion) == .failed)
        #expect(ServiceChannelDirectoryPresentation.resolve(
            service: nil, state: store.directoryState(for: activeRegion)) == .failed)

        stub.result = .success(catalog(activeRegion, [8]))
        store.load(using: stub)
        await store.loaded()
        #expect(stub.callCount == 2)
        #expect(store.directoryState(for: activeRegion) == .loaded)
        #expect(store.catalog.services.map(\.id) == [8])
    }

    @Test("a cold home deep link changes identity and presentation when its delayed directory resolves")
    func test_store_delayedHomeResolutionRebuildsChannel() async throws {
        let stub = StubDiscovery()
        stub.waitForGate = true
        stub.result = .success(catalog(activeRegion, [8]))
        let store = ServiceCatalogStore(defaults: defaults())
        let coldKey = ServiceChannelLoadKey(service: nil, serviceID: 8,
                                            country: activeRegion, filter: .all)

        store.load(using: stub)
        while stub.gate == nil { await Task.yield() }
        #expect(store.directoryState(for: activeRegion) == .loading)
        #expect(ServiceChannelDirectoryPresentation.resolve(
            service: nil, state: store.directoryState(for: activeRegion)) == .loading)

        stub.releaseGate()
        await store.loaded()
        let resolved = try #require(store.catalog.service(id: 8))
        let resolvedKey = ServiceChannelLoadKey(service: resolved, serviceID: 8,
                                                country: activeRegion, filter: .all)
        #expect(resolvedKey != coldKey, "SwiftUI must restart the mounted channel's row task")
        #expect(ServiceChannelDirectoryPresentation.resolve(
            service: resolved, state: store.directoryState(for: activeRegion)) == .content)
    }

    @Test("a successful empty home directory is authoritative absence")
    func test_store_emptyHomeIsGenuineAbsence() async {
        let stub = StubDiscovery()
        stub.result = .success(.empty)
        let store = ServiceCatalogStore(defaults: defaults())

        store.load(using: stub)
        await store.loaded()
        #expect(store.directoryState(for: activeRegion) == .loaded)
        #expect(ServiceChannelDirectoryPresentation.resolve(
            service: nil, state: store.directoryState(for: activeRegion)) == .absent)
    }

    @Test("a cached home directory stays visible while its refresh is delayed")
    func test_store_cachedContentSurvivesRefresh() async {
        let shared = defaults()
        let seed = StubDiscovery()
        seed.result = .success(catalog(activeRegion, [8]))
        let first = ServiceCatalogStore(defaults: shared)
        first.load(using: seed)
        await first.loaded()

        let delayed = StubDiscovery()
        delayed.waitForGate = true
        delayed.result = .failure(URLError(.timedOut))
        let reopened = ServiceCatalogStore(defaults: shared)
        reopened.load(using: delayed)
        while delayed.gate == nil { await Task.yield() }
        while reopened.directoryState(for: activeRegion) != .refreshing { await Task.yield() }
        #expect(reopened.catalog.services.map(\.id) == [8])

        delayed.releaseGate()
        await reopened.loaded()
        #expect(reopened.catalog.services.map(\.id) == [8])
        #expect(reopened.directoryState(for: activeRegion) == .failed)
    }

    /// An empty answer is "this region lists nothing", not an error — and must not overwrite a cached list.
    @Test("an empty answer does not clobber a cached directory")
    func test_store_emptyAnswerDoesNotClobber() async {
        let shared = defaults()
        let good = StubDiscovery()
        good.result = .success(catalog(activeRegion, [8]))
        // Retained: the load Task captures `[weak self]`, so a temporary store would deallocate before it
        // could write the cache.
        let seeded = ServiceCatalogStore(defaults: shared)
        seeded.load(using: good)
        await seeded.loaded()
        #expect(seeded.catalog.services.count == 1)

        let reopened = ServiceCatalogStore(defaults: shared)
        let empty = StubDiscovery()
        empty.result = .success(.empty)
        reopened.load(using: empty)
        await reopened.loaded()
        #expect(reopened.catalog.services.count == 1)
    }

    /// The bug this guards: a superseded load's cleanup used to nil the NEWER task's handle and report
    /// "finished" while it was still running, which let a further call start a duplicate concurrent load.
    @Test("a superseded load does not report done for the load that replaced it")
    func test_store_supersededLoadDoesNotClearNewer() async {
        let slow = StubDiscovery()
        slow.waitForGate = true
        slow.result = .success(catalog(activeRegion, [8]))
        let store = ServiceCatalogStore(defaults: defaults())

        store.load(using: slow)
        // Released only once the load is parked on the gate: a release sent before it got there resumed
        // nothing and left the load waiting forever.
        while slow.gate == nil { await Task.yield() }
        #expect(store.isLoading)

        slow.releaseGate()
        await store.loaded()
        #expect(store.isLoading == false)
        #expect(store.catalog.services.count == 1)
    }

    @Test("myServices resolves the user's picks against the country each was made in")
    func test_store_myServicesResolvesAgainstRegion() async {
        let stub = StubDiscovery()
        stub.result = .success(catalog(activeRegion, [8, 1899]))
        let store = ServiceCatalogStore(defaults: defaults())
        store.load(using: stub)
        await store.loaded()

        let preferences = UserPreferences(defaults: defaults())
        // 350 isn't in this region, so it has no shelf — but it stays picked and is reported, not dropped.
        preferences.setMyServicePicks([ServicePick(serviceID: 1899, country: activeRegion)!,
                                       ServicePick(serviceID: 350, country: activeRegion)!])
        #expect(store.myServices(preferences).map(\.service.id) == [1899])
        #expect(store.unresolvedPicks(preferences).map(\.serviceID) == [350])
    }
}
