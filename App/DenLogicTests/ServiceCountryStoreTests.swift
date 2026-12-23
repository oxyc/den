import DenKit
import Foundation
import Testing
@testable import Den

/// SVC-2 — services picked from a country other than your own.
///
/// The bug every test here guards: a cross-country pick was written to preferences and then had nothing to
/// resolve it, so it silently vanished from Home on the next launch. "Persists" is therefore the assertion
/// that matters, not "the toggle flipped".
@MainActor
@Suite("Services from another country (SVC-2)")
struct ServiceCountryStoreTests {
    /// A `Discovery` answering for whatever country it's asked about, counting calls so caching is provable.
    private final class StubDiscovery: Discovery, @unchecked Sendable {
        var byCountry: [String: ServiceCatalog] = [:]
        var regions: [WatchRegion] = []
        var failingCountries: Set<String> = []
        var incompleteCountries: Set<String> = []
        var failRegions = false
        var delayedCountries: Set<String> = []

        /// The store's loads run in parallel, and these `nonisolated async` methods execute on the global
        /// executor, not the main actor — so the home fetch and a picked country's fetch append at the same
        /// time. An unguarded `Array.append` from two threads loses a write, which showed up as a country
        /// "fetched" zero times under CPU load. The lock makes the record exact.
        private let lock = NSLock()
        private var recordedCountryCalls: [String] = []
        private var recordedRegionCalls = 0
        private var countryGates: [String: CheckedContinuation<Void, Never>] = [:]
        var countryCalls: [String] { lock.withLock { recordedCountryCalls } }
        var regionCalls: Int { lock.withLock { recordedRegionCalls } }

        func watchServices() async throws -> ServiceCatalog {
            try await watchServices(country: UserPreferences.effectiveWatchRegion() ?? "")
        }
        func watchServices(country: String) async throws -> ServiceCatalog {
            lock.withLock { recordedCountryCalls.append(country) }
            if delayedCountries.contains(country) {
                await withCheckedContinuation { continuation in
                    lock.withLock { countryGates[country] = continuation }
                }
            }
            if failingCountries.contains(country) { throw URLError(.notConnectedToInternet) }
            return byCountry[country] ?? .empty
        }
        func watchServicesResult(country: String) async throws -> ServiceCatalogFetch {
            ServiceCatalogFetch(
                catalog: try await watchServices(country: country),
                complete: !incompleteCountries.contains(country))
        }
        func watchProviderRegions() async throws -> [WatchRegion] {
            lock.withLock { recordedRegionCalls += 1 }
            if failRegions { throw URLError(.notConnectedToInternet) }
            return regions
        }

        func isWaiting(for country: String) -> Bool { lock.withLock { countryGates[country] != nil } }
        func release(country: String) {
            let gate = lock.withLock { countryGates.removeValue(forKey: country) }
            gate?.resume()
        }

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

    private func defaults() -> UserDefaults { UserDefaults(suiteName: "svc2-\(UUID().uuidString)")! }
    private var home: String { UserPreferences.effectiveWatchRegion()?.uppercased() ?? "" }

    private func catalog(_ region: String, _ ids: [Int]) -> ServiceCatalog {
        ServiceCatalog(region: region, services: ids.enumerated().map { index, id in
            WatchService(id: id, name: "Service \(id) \(region)", logoPath: nil,
                         displayPriority: index, mediaTypes: [.movie, .tv])
        })
    }

    private func pick(_ id: Int, _ country: String) -> ServicePick { ServicePick(serviceID: id, country: country)! }

    /// Wait until the store has no load in flight.
    ///
    /// This was ten `Task.yield()`s, which is not a wait — it is a bet that the scheduler will run the
    /// store's detached loads within ten hops, and on a busy machine it loses. The suite then failed on a
    /// DIFFERENT test each run, with every assertion after the wait failing at once, which reads as a
    /// regression in whatever was being changed at the time rather than as the timing bug it is.
    ///
    /// The three flags are safe to wait on because the store raises them SYNCHRONOUSLY before starting the
    /// task (`loadingCountries.insert` at `ServiceCatalogStore.swift:180`) and lowers them in its `defer` —
    /// so "nothing in flight" cannot be observed in the window between the call and the task starting.
    private func settle(_ store: ServiceCatalogStore) async {
        let idle = { !store.isLoading && !store.isLoadingRegions && store.loadingCountries.isEmpty }
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            await Task.yield()
            if idle() { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    // MARK: - AC1 — a foreign pick survives a relaunch

    @Test("A service added from another country resolves after a relaunch")
    func foreignPickSurvivesRelaunch() async {
        let shared = defaults()
        let stub = StubDiscovery()
        let foreign = home == "US" ? "SE" : "US"
        stub.byCountry = [home: catalog(home, [8]), foreign: catalog(foreign, [15])]

        let store = ServiceCatalogStore(defaults: shared)
        store.load(using: stub)
        store.loadCountry(foreign, using: stub)
        await settle(store)

        let prefs = UserPreferences(defaults: shared)
        prefs.setMyServicePicks([pick(8, home), pick(15, foreign)])
        #expect(store.myServices(prefs).map(\.service.id) == [8, 15])

        // Relaunch: a brand-new store over the same defaults, and NO network at all.
        let reopened = ServiceCatalogStore(defaults: shared)
        let cold = StubDiscovery()
        let reloaded = UserPreferences(defaults: shared)
        reopened.hydrate(reloaded)
        #expect(reopened.myServices(reloaded).map(\.service.id) == [8, 15],
                "the US pick must resolve from cache — otherwise it silently disappears from Home")
        #expect(reopened.unresolvedPicks(reloaded).isEmpty)
        #expect(cold.countryCalls.isEmpty)
    }

    @Test("Home fetches the directory of a picked country nothing has cached, so its pick shows on the shelf")
    func launchLoadsUncachedPickedCountries() async {
        let shared = defaults()
        let stub = StubDiscovery()
        let foreign = home == "US" ? "SE" : "US"
        stub.byCountry = [home: catalog(home, [8]), foreign: catalog(foreign, [15])]
        let prefs = UserPreferences(defaults: shared)
        prefs.setMyServicePicks([pick(8, home), pick(15, foreign)])

        // A cold launch: no cached directory for the foreign region, and Home never opens My Services.
        let store = ServiceCatalogStore(defaults: shared)
        store.load(using: stub)
        store.loadPickedCountries(prefs, using: stub)
        await settle(store)

        #expect(store.myServices(prefs).map(\.service.id) == [8, 15],
                "the foreign pick must resolve, or Home shows only the services picked at home")
        #expect(stub.countryCalls.filter { $0 == foreign }.count == 1)
        #expect(stub.countryCalls.filter { $0 == home }.count == 1, "the home region is loaded once, by load()")
    }

    // MARK: - AC2 — the same service in two countries is two shelves

    @Test("Netflix at home and Netflix abroad resolve as two distinct shelves")
    func sameServiceTwoCountries() async {
        let shared = defaults()
        let stub = StubDiscovery()
        stub.byCountry = [home: catalog(home, [8]), "SE": catalog("SE", [8])]
        let store = ServiceCatalogStore(defaults: shared)
        store.load(using: stub)
        store.loadCountry("SE", using: stub)
        await settle(store)

        let prefs = UserPreferences(defaults: shared)
        prefs.setMyServicePicks([pick(8, home), pick(8, "SE")])
        let resolved = store.myServices(prefs)
        #expect(resolved.count == 2)
        #expect(Set(resolved.map(\.country)) == [home, "SE"])
        #expect(Set(resolved.map(\.id)).count == 2)   // distinct identity for SwiftUI
    }

    // MARK: - AC3 — changing region keeps foreign picks

    @Test("Switching the watch region does not drop a pick made elsewhere")
    func regionSwitchKeepsForeignPicks() async {
        let shared = defaults()
        let stub = StubDiscovery()
        stub.byCountry = ["FI": catalog("FI", [8]), "US": catalog("US", [15])]
        let prefs = UserPreferences(defaults: shared)
        prefs.setWatchRegion("FI")

        let store = ServiceCatalogStore(defaults: shared)
        store.loadCountry("FI", using: stub)
        store.loadCountry("US", using: stub)
        await settle(store)
        prefs.setMyServicePicks([pick(8, "FI"), pick(15, "US")])
        #expect(store.myServices(prefs).count == 2)

        prefs.setWatchRegion("US")
        let after = store.myServices(prefs)
        #expect(after.count == 2, "both picks survive the region change")
        #expect(Set(after.map(\.country)) == ["FI", "US"])
        #expect(store.unresolvedPicks(prefs).isEmpty)
        // Which country LEADS after the switch is `ServiceDirectory.resolve(_:home:)`'s job and is asserted
        // in `ServiceDirectoryTests.switchingHomeKeepsPicks` — the store reads its home region from
        // `.standard`, not from these test defaults, so it can't be exercised here.
        prefs.setWatchRegion(nil)
    }

    // MARK: - AC5 — no repeat fetch

    @Test("A country's directory is fetched once per launch, however often the picker opens")
    func countryFetchedOnce() async {
        let stub = StubDiscovery()
        stub.byCountry = ["SE": catalog("SE", [76])]
        let store = ServiceCatalogStore(defaults: defaults())
        store.loadCountry("SE", using: stub)
        await settle(store)
        store.loadCountry("SE", using: stub)
        store.loadCountry("se", using: stub)   // same country, different case
        await settle(store)
        #expect(stub.countryCalls == ["SE"])
        #expect(store.catalog(forCountry: "se")?.services.count == 1, "lookup is case-insensitive too")
    }

    @Test("A failed country load is retryable and a success clears the failure state")
    func countryFailureRecovers() async {
        let stub = StubDiscovery()
        stub.failingCountries = ["FI"]
        let store = ServiceCatalogStore(defaults: defaults())

        store.loadCountry("FI", using: stub)
        await settle(store)
        #expect(store.failedCountries == ["FI"])
        #expect(store.loadingCountries.isEmpty)
        #expect(stub.countryCalls == ["FI"])

        stub.failingCountries = []
        stub.byCountry["FI"] = catalog("FI", [8])
        store.loadCountry("FI", using: stub)
        await settle(store)
        #expect(store.catalog(forCountry: "FI")?.services.map(\.id) == [8])
        #expect(store.failedCountries.isEmpty)
        #expect(stub.countryCalls == ["FI", "FI"])
    }

    @Test("A cold foreign deep link changes identity after delayed directory resolution")
    func delayedForeignResolutionRebuildsChannel() async throws {
        let stub = StubDiscovery()
        stub.byCountry["FI"] = catalog("FI", [8])
        stub.delayedCountries = ["FI"]
        let store = ServiceCatalogStore(defaults: defaults())
        let coldKey = ServiceChannelLoadKey(service: nil, serviceID: 8, country: "FI", filter: .all)

        store.loadCountry("FI", using: stub)
        while !stub.isWaiting(for: "FI") { await Task.yield() }
        #expect(store.directoryState(for: "FI") == .loading)
        #expect(ServiceChannelDirectoryPresentation.resolve(
            service: nil, state: store.directoryState(for: "FI")) == .loading)

        stub.release(country: "FI")
        await settle(store)
        let resolved = try #require(store.catalog(forCountry: "FI")?.service(id: 8))
        let resolvedKey = ServiceChannelLoadKey(service: resolved, serviceID: 8,
                                                country: "FI", filter: .all)
        #expect(resolvedKey != coldKey)
        #expect(ServiceChannelDirectoryPresentation.resolve(
            service: resolved, state: store.directoryState(for: "FI")) == .content)
    }

    @Test("A successful empty foreign directory is absence, not failure")
    func emptyForeignDirectoryIsAuthoritative() async {
        let stub = StubDiscovery()
        let store = ServiceCatalogStore(defaults: defaults())
        store.loadCountry("FI", using: stub)
        await settle(store)

        #expect(store.directoryState(for: "FI") == .loaded)
        #expect(ServiceChannelDirectoryPresentation.resolve(
            service: nil, state: store.directoryState(for: "FI")) == .absent)
    }

    @Test("A partial country refresh keeps the cached half and remains retryable")
    func partialCountryRefreshKeepsLastGood() async {
        let shared = defaults()
        let initial = StubDiscovery()
        initial.byCountry["FI"] = catalog("FI", [8])
        let first = ServiceCatalogStore(defaults: shared)
        first.loadCountry("FI", using: initial)
        await settle(first)

        let partial = StubDiscovery()
        partial.byCountry["FI"] = catalog("FI", [15])
        partial.incompleteCountries = ["FI"]
        let reopened = ServiceCatalogStore(defaults: shared)
        reopened.loadCountry("FI", using: partial)
        await settle(reopened)
        #expect(Set(reopened.catalog(forCountry: "FI")?.services.map(\.id) ?? []) == [8, 15])
        #expect(reopened.failedCountries == ["FI"])

        partial.incompleteCountries = []
        partial.byCountry["FI"] = catalog("FI", [8, 15, 76])
        reopened.loadCountry("FI", using: partial)
        await settle(reopened)
        #expect(Set(reopened.catalog(forCountry: "FI")?.services.map(\.id) ?? []) == [8, 15, 76])
        #expect(reopened.failedCountries.isEmpty)
        #expect(partial.countryCalls == ["FI", "FI"])
    }

    @Test("The country list is fetched once and painted from cache on the next launch")
    func regionListCachedAcrossLaunches() async {
        let shared = defaults()
        let stub = StubDiscovery()
        stub.regions = [WatchRegion(code: "FI", name: "Finland")!, WatchRegion(code: "SE", name: "Sweden")!]

        let store = ServiceCatalogStore(defaults: shared)
        store.loadRegions(using: stub)
        await settle(store)
        store.loadRegions(using: stub)
        await settle(store)
        #expect(stub.regionCalls == 1)
        #expect(store.regions.map(\.code) == ["FI", "SE"])

        let reopened = ServiceCatalogStore(defaults: shared)
        let cold = StubDiscovery()
        reopened.loadRegions(using: cold)
        await settle(reopened)
        #expect(reopened.regions.map(\.code) == ["FI", "SE"], "paints from cache without a network answer")
    }

    @Test("A failed country list retries successfully in the same store")
    func regionListFailureRecovers() async {
        let stub = StubDiscovery()
        stub.failRegions = true
        let store = ServiceCatalogStore(defaults: defaults())

        store.loadRegions(using: stub)
        await settle(store)
        #expect(store.regionListState == .failed)

        stub.failRegions = false
        stub.regions = [WatchRegion(code: "FI", name: "Finland")!]
        store.loadRegions(using: stub)
        await settle(store)
        #expect(stub.regionCalls == 2)
        #expect(store.regionListState == .loaded)
        #expect(store.regions.map(\.code) == ["FI"])
    }

    // MARK: - A pick that can't resolve is reported, not swallowed

    @Test("A pick from a country with no directory is reported rather than silently gone")
    func unresolvedPickIsReported() async {
        let shared = defaults()
        let store = ServiceCatalogStore(defaults: shared)
        let prefs = UserPreferences(defaults: shared)
        prefs.setMyServicePicks([pick(8, "JP")])
        store.hydrate(prefs)
        #expect(store.myServices(prefs).isEmpty)
        #expect(store.unresolvedPicks(prefs) == [pick(8, "JP")])
    }

    // MARK: - Migration

    @Test("Pre-SVC-2 bare ids become picks in the region they were made in")
    func legacyIDsMigrate() {
        let shared = defaults()
        shared.set([8, 1899], forKey: "den.myServiceIDs")
        let prefs = UserPreferences(defaults: shared)
        #expect(prefs.myServicePicks == [pick(8, home), pick(1899, home)])
        #expect(prefs.myServiceIDs == [8, 1899])
        // Written through, so the next launch reads picks rather than migrating again.
        #expect(shared.stringArray(forKey: "den.myServicePicks")?.isEmpty == false)
    }

    // MARK: - The real backend must actually answer

    /// `Discovery` gives `watchProviderRegions()` and `watchServices(country:)` empty defaults so mocks need
    /// not restate them — which means a missing override on the REAL backend is invisible: no error, no
    /// warning, just a country list that says "Loading…" forever. That shipped once; this is the guard.
    @Test("TMDBDiscovery forwards the country calls instead of inheriting the empty defaults")
    func tmdbDiscoveryForwardsCountryCalls() async throws {
        let http = RecordingHTTP()
        let discovery = TMDBDiscovery(client: TMDBClient(httpClient: http, apiKey: "k", region: "FI"))

        let regions = try await discovery.watchProviderRegions()
        #expect(regions.map(\.code) == ["SE"], "must reach TMDB, not return the protocol's []")
        #expect(await http.paths.contains { $0.contains("/watch/providers/regions") })

        let swedish = try await discovery.watchServices(country: "se")
        #expect(swedish.region == "SE", "the catalog is labelled with the country asked about")
        #expect(swedish.services.map(\.id) == [76])
        #expect(await http.paths.contains { $0.contains("watch_region=SE") },
                "the requested country reaches TMDB, not the client's own region")
    }

    @Test("TMDBDiscovery returns the useful half of a country directory")
    func tmdbDiscoveryKeepsPartialCountryDirectory() async throws {
        let http = RecordingHTTP(failingKind: "tv")
        let discovery = TMDBDiscovery(client: TMDBClient(httpClient: http, apiKey: "k", region: "FI"))

        let result = try await discovery.watchServicesResult(country: "FI")
        #expect(!result.complete)
        #expect(result.catalog.services.map(\.id) == [76])
        #expect(result.catalog.services.first?.mediaTypes == [.movie])
    }

    /// Answers the two `/watch/providers` shapes and records what was asked for.
    private actor RecordingHTTP: HTTPClient {
        var paths: [String] = []
        let failingKind: String?

        init(failingKind: String? = nil) { self.failingKind = failingKind }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            paths.append(url.absoluteString)
            if failingKind.map(url.path.hasSuffix) == true { throw URLError(.timedOut) }
            let json: String
            if url.path.contains("/watch/providers/regions") {
                json = #"{"results":[{"iso_3166_1":"SE","english_name":"Sweden"}]}"#
            } else {
                json = #"{"results":[{"provider_id":76,"provider_name":"Viaplay","display_priority":1}]}"#
            }
            return (Data(json.utf8),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    @Test("Migration keeps picks for a viewer who never opened Settings › Region")
    func legacyMigrationWithoutAnExplicitRegion() {
        let shared = defaults()
        shared.set([8], forKey: "den.myServiceIDs")
        #expect(shared.string(forKey: "den.watchRegion") == nil)
        let prefs = UserPreferences(defaults: shared)
        // The device region is the effective one; reading the raw key would drop the pick entirely.
        #expect(prefs.myServicePicks.count == (home.isEmpty ? 0 : 1))
    }
}
