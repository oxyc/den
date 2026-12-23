import DenKit
import Foundation

/// Authoritative state for a remote directory answer. A populated cache changes `loading` to `refreshing`,
/// but it does not turn a failed refresh into either success or absence.
enum ServiceDirectoryLoadState: Equatable {
    case idle
    case loading
    case refreshing
    case failed
    case loaded
}

/// Loads and caches the region's streaming-service directory (SVC-1).
///
/// Unlike `GenreCatalog` (a bundled compile-time table) the service list is **per-region and licensing-driven**,
/// so it must be fetched. That makes "not loaded yet" a real state every consumer has to handle: the picker and
/// the service rows **hide** rather than render an empty shelf.
///
/// Cached in `UserDefaults` keyed by region so a relaunch (and, more importantly, the first frame of Settings)
/// paints from the last known directory instead of a spinner. The cache is a *convenience*, not a source of
/// truth — a refresh replaces it, and a region change looks up a different key rather than invalidating.
@MainActor
@Observable
final class ServiceCatalogStore {
    private(set) var catalog: ServiceCatalog = .empty
    /// Directories for every country the viewer has picked from (SVC-2), the current region included.
    /// `catalog` above stays the CURRENT region's, because most callers only want that one.
    private(set) var directory: ServiceDirectory = .empty
    private(set) var isLoading = false
    /// One explicit result per country, including the home directory. `loaded` is the only state in which an
    /// empty catalog proves genuine absence; `failed` remains retryable even when cached content is visible.
    private(set) var directoryStates: [String: ServiceDirectoryLoadState] = [:]
    /// Every country a directory can be fetched for (SVC-2), for the "add from another country" list.
    private(set) var regions: [WatchRegion] = []
    /// Countries whose directory is being fetched right now, so the per-country picker can show a spinner
    /// instead of an empty list that reads as "this country has nothing".
    private(set) var loadingCountries: Set<String> = []
    /// Countries whose last attempt failed or returned only one media-type half. Unlike a valid empty directory,
    /// these stay actionable: the picker offers a retry and a later complete success clears the state.
    private(set) var failedCountries: Set<String> = []
    /// True only while the country list is actually in flight. Without it an empty `regions` is ambiguous —
    /// still loading, or loaded and empty — and the screen said "Loading countries…" forever after a failure.
    private(set) var isLoadingRegions = false
    private(set) var regionListState: ServiceDirectoryLoadState = .idle

    private let defaults: UserDefaults
    private var loadedRegion: String?
    private var inFlight: Task<Void, Never>?
    /// One in-flight fetch per country, so re-entering a country screen doesn't refetch.
    private var countryTasks: [String: Task<Void, Never>] = [:]
    /// Countries already attempted this launch — an empty market must not refetch on every appearance.
    private var attemptedCountries: Set<String> = []
    private var regionsTask: Task<Void, Never>?
    /// One country-list attempt per launch, cache hit or not.
    private var attemptedRegionList = false
    /// Bumped per load so a superseded one can tell it's been replaced (see `finish`).
    private var generation = 0
    /// Regions already attempted this launch — so an empty or failing region isn't refetched per appearance.
    private var attemptedRegions: Set<String> = []
    private static let cachePrefix = "den.serviceCatalog."
    private static let regionsCacheKey = "den.watchRegions"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Serves the cached directory for the current region immediately, then refreshes from the network.
    /// Idempotent per region: re-entry while a load is in flight, or after one succeeded, is a no-op — so a
    /// view's `.task` can call this on every appearance.
    func load(using discovery: any Discovery) { // swiftlint:disable:this cyclomatic_complexity function_body_length
        let region = (UserPreferences.effectiveWatchRegion() ?? "").uppercased()
        if loadedRegion == region, !catalog.isEmpty, directoryState(for: region) != .failed { return }
        if inFlight != nil, loadedRegion == region { return }

        // Region switched (or first load): drop a stale other-region directory before showing anything, so a
        // picker can never offer a service that doesn't exist here. This MUST happen before the
        // already-attempted check below — otherwise switching region A → B → A returned early with B's
        // directory still live for the rest of the launch, which is a perf guard producing wrong data.
        if loadedRegion != region {
            if let previous = loadedRegion, inFlight != nil {
                directoryStates[previous] = directory.catalog(for: previous) == nil ? .idle : .loaded
                attemptedRegions.remove(previous)
            }
            catalog = .empty
            loadedRegion = region
        }

        // A region TMDB lists no providers for (or that failed) would otherwise re-issue two requests on every
        // appearance of the picker or a channel screen, since the catalog stays empty. One network attempt per
        // region per launch is enough — the directory changes on the order of months.
        if attemptedRegions.contains(region) { return }

        // Each load carries a generation token. A superseded load must not clear `inFlight`/`isLoading` on its
        // way out — that would nil the NEWER task's handle and report "done" while it was still running,
        // which in turn let a third call start a duplicate concurrent load.
        generation += 1
        let token = generation
        attemptedRegions.insert(region)
        inFlight?.cancel()
        isLoading = true
        directoryStates[region] = .loading
        // Copying one Data value out of defaults is cheap. JSON decoding is not, and used to run inline with
        // AppModel's first-frame work. Decode on a worker, publish the cache, then refresh it from the network.
        let cachedData = defaults.data(forKey: key(region))
        inFlight = Task { [weak self] in
            defer { self?.finish(token) }
            let cached = await Task.detached(priority: .userInitiated) {
                Self.decodeCatalog(cachedData, region: region)
            }.value
            guard !Task.isCancelled, self?.generation == token,
                  self?.loadedRegion == region else { return }
            if let cached, self?.catalog.isEmpty == true {
                self?.catalog = cached
                self?.directory.store(cached)
                self?.directoryStates[region] = .refreshing
            }
            do {
                let fetched = try await discovery.watchServices()
                guard !Task.isCancelled, self?.generation == token else { return }
                // A region change mid-flight: the answer is for the wrong region, so drop it.
                guard (UserPreferences.effectiveWatchRegion() ?? "").uppercased() == region else { return }
                guard !fetched.isEmpty else {
                    self?.directoryStates[region] = .loaded
                    DenLog.shared.notice(.services, "service directory empty for region \(region)")
                    return
                }
                self?.directoryStates[region] = .loaded
                // An unchanged directory must not republish (@Observable has no equality check) nor re-encode
                // and rewrite ~30 KB to UserDefaults on every launch.
                guard self?.catalog != fetched else { return }
                self?.catalog = fetched
                self?.directory.store(fetched)
                // Keyed on the catalog's OWN region label, which is what `cached(region:)` validates against —
                // storing under a separately-computed region could write an entry its own read would reject.
                self?.store(fetched, region: fetched.region)
            } catch {
                guard !Task.isCancelled, self?.generation == token else { return }
                self?.attemptedRegions.remove(region)
                self?.directoryStates[region] = .failed
                // Keep serving the cache; the failed authoritative refresh remains visible and retryable.
                DenLog.shared.error(.services, "service directory load failed (\(region)): \(error)")
            }
        }
    }

    func directoryState(for country: String) -> ServiceDirectoryLoadState {
        directoryStates[country.uppercased()] ?? .idle
    }

    /// Returns once the load `load(using:)` started has finished; at once when none is running.
    func loaded() async {
        await inFlight?.value
    }

    /// Clears the in-flight bookkeeping only if this load is still the current one.
    private func finish(_ token: Int) {
        guard token == generation else { return }
        inFlight = nil
        isLoading = false
    }

    /// The viewer's picks resolved against the country each was made in, home region first (SVC-2).
    ///
    /// Was `catalog.resolve(ids)` against the CURRENT region only, which silently dropped every pick made
    /// elsewhere — the id survived in preferences but nothing could turn it into a name or a logo.
    func myServices(_ preferences: UserPreferences) -> [ServiceDirectory.Resolved] {
        directory.resolve(preferences.myServicePicks, home: UserPreferences.effectiveWatchRegion() ?? "")
    }

    /// Picks no loaded directory can account for. The caller decides how to say so.
    func unresolvedPicks(_ preferences: UserPreferences) -> Set<ServicePick> {
        directory.unresolved(preferences.myServicePicks)
    }

    /// Store a country's directory (the current region's, or one visited through "Add from another
    /// country"). Keyed on the catalog's own region so an entry can't be filed under the wrong country.
    func remember(_ catalog: ServiceCatalog) {
        directory.store(catalog)
    }

    // MARK: - Other countries (SVC-2)

    /// One country's directory, if it has been loaded or was cached from a previous launch.
    func catalog(forCountry country: String) -> ServiceCatalog? {
        directory.catalog(for: country.uppercased())
    }

    /// Bring back the directories for every country the viewer has picked from, straight out of the
    /// per-country cache.
    ///
    /// Without this a cross-country pick resolves to nothing on a cold launch — the id is in preferences but
    /// no directory is loaded to turn it into a name and logo, which is precisely the silent-disappearance
    /// this feature exists to prevent. Free: the cache is already keyed per country.
    func hydrate(_ preferences: UserPreferences) {
        for country in Set(preferences.myServicePicks.map(\.country)) where directory.catalog(for: country) == nil {
            if let cached = cached(region: country) { directory.store(cached) }
        }
    }

    /// Make every pick resolvable: from the per-country cache at once, and by fetching the directory of any
    /// other country that has no cache. Home's shelf resolves picks through the directories, so a pick from a
    /// country nothing had loaded — a cold cache, or one only the My Services screen ever fetched — was left
    /// off the shelf until the viewer happened to open that screen.
    func loadPickedCountries(_ preferences: UserPreferences, using discovery: any Discovery) {
        let home = UserPreferences.effectiveWatchRegion()?.uppercased()
        for country in Set(preferences.myServicePicks.map(\.country))
            where country != home && directory.catalog(for: country) == nil {
            loadCountry(country, using: discovery)
        }
    }

    /// Fetch one country's directory. Idempotent per country per launch — a picker's `.task` may call it on
    /// every appearance.
    func loadCountry(_ country: String, using discovery: any Discovery) { // swiftlint:disable:this cyclomatic_complexity function_body_length
        let code = country.uppercased()
        guard !code.isEmpty else { return }
        guard !attemptedCountries.contains(code), countryTasks[code] == nil else { return }
        attemptedCountries.insert(code)
        failedCountries.remove(code)
        loadingCountries.insert(code)
        directoryStates[code] = directory.catalog(for: code) == nil ? .loading : .refreshing
        let cachedData = defaults.data(forKey: key(code))
        countryTasks[code] = Task { [weak self] in
            defer {
                self?.countryTasks[code] = nil
                self?.loadingCountries.remove(code)
            }
            let cached = await Task.detached(priority: .userInitiated) {
                Self.decodeCatalog(cachedData, region: code)
            }.value
            guard !Task.isCancelled else { return }
            if let cached, self?.directory.catalog(for: code) == nil {
                self?.directory.store(cached)
                self?.directoryStates[code] = .refreshing
            }
            do {
                let result = try await discovery.watchServicesResult(country: code)
                guard !Task.isCancelled else { return }
                let fetched = result.complete
                    ? result.catalog
                    : (self?.directory.catalog(for: code)?.merging(result.catalog) ?? result.catalog)
                guard !fetched.isEmpty else {
                    if result.complete {
                        self?.directoryStates[code] = .loaded
                        DenLog.shared.notice(.services, "no services listed for \(code)")
                    } else {
                        self?.attemptedCountries.remove(code)
                        self?.failedCountries.insert(code)
                        self?.directoryStates[code] = .failed
                        DenLog.shared.warning(.services, "service directory incomplete for \(code)")
                    }
                    return
                }
                if result.complete {
                    self?.failedCountries.remove(code)
                    self?.directoryStates[code] = .loaded
                } else {
                    self?.attemptedCountries.remove(code)
                    self?.failedCountries.insert(code)
                    self?.directoryStates[code] = .failed
                }
                if self?.directory.catalog(for: code) != fetched {
                    self?.directory.store(fetched)
                    self?.store(fetched, region: fetched.region)
                }
                // The viewer's own region is also served from `catalog`; keep the two in step so browsing
                // home-country services through the country list doesn't leave a stale `catalog` behind.
                if code == UserPreferences.effectiveWatchRegion()?.uppercased() { self?.catalog = fetched }
            } catch {
                // A network failure says nothing about the directory. Let the retry row (or reopening the
                // screen) ask again instead of treating one bad request as final for the whole launch.
                self?.attemptedCountries.remove(code)
                self?.failedCountries.insert(code)
                self?.directoryStates[code] = .failed
                DenLog.shared.error(.services, "service directory load failed (\(code)): \(error)")
            }
        }
    }

    /// Fetch the country list once per launch, painting from cache first. 139 entries that change on the
    /// order of years, so a stale cache is a better first frame than a spinner.
    func loadRegions(using discovery: any Discovery) {
        guard regionsTask == nil, !attemptedRegionList else { return }
        attemptedRegionList = true
        isLoadingRegions = true
        regionListState = regions.isEmpty ? .loading : .refreshing
        let cachedData = defaults.data(forKey: Self.regionsCacheKey)
        regionsTask = Task { [weak self] in
            defer {
                self?.regionsTask = nil
                self?.isLoadingRegions = false
            }
            let cached = await Task.detached(priority: .userInitiated) {
                Self.decodeRegions(cachedData)
            }.value
            guard !Task.isCancelled else { return }
            if self?.regions.isEmpty == true, let cached {
                self?.regions = cached
                self?.regionListState = .refreshing
            }
            do {
                let fetched = try await discovery.watchProviderRegions()
                guard !Task.isCancelled else { return }
                self?.regionListState = .loaded
                if !fetched.isEmpty, self?.regions != fetched {
                    self?.regions = fetched
                    self?.storeRegions(fetched)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.attemptedRegionList = false
                self?.regionListState = .failed
                DenLog.shared.error(.services, "watch region list failed: \(error)")
            }
        }
    }

    // MARK: - Per-region cache

    private func key(_ region: String) -> String { Self.cachePrefix + region }

    private func cached(region: String) -> ServiceCatalog? {
        Self.decodeCatalog(defaults.data(forKey: key(region)), region: region)
    }

    private func cachedRegions() -> [WatchRegion]? {
        Self.decodeRegions(defaults.data(forKey: Self.regionsCacheKey))
    }

    nonisolated private static func decodeCatalog(_ data: Data?, region: String) -> ServiceCatalog? {
        guard let data, let decoded = try? JSONDecoder().decode(ServiceCatalog.self, from: data),
              decoded.region == region else { return nil }
        return decoded
    }

    nonisolated private static func decodeRegions(_ data: Data?) -> [WatchRegion]? {
        guard let data, let decoded = try? JSONDecoder().decode([WatchRegion].self, from: data),
              !decoded.isEmpty else { return nil }
        return decoded
    }

    private func storeRegions(_ regions: [WatchRegion]) {
        do {
            defaults.set(try JSONEncoder().encode(regions), forKey: Self.regionsCacheKey)
        } catch {
            DenLog.shared.error(.services, "watch region cache write failed: \(error)")
        }
    }

    private func store(_ catalog: ServiceCatalog, region: String) {
        do {
            defaults.set(try JSONEncoder().encode(catalog), forKey: key(region))
        } catch {
            // Was a silent `try?` — a cache that never writes looks exactly like one that never loads.
            DenLog.shared.error(.services, "service directory cache write failed for \(region): \(error)")
        }
    }
}
