import DenKit
import Foundation

/// The I/O and cleanup used by one dataset-provider selection. Keeping this bundle explicit lets the production
/// membership observer be exercised with a deterministic transport without enabling any of the app's test-run
/// network work. Production still builds the cached/resilient clients below; tests opt into the same observer.
struct DatasetSelectionServices: Sendable {
    let descriptorHTTP: any HTTPClient
    let atlasHTTP: any HTTPClient
    let staleCaches: [URL]
    let trustedKey: @Sendable (URL) -> Data?
    let removesLegacyDescriptor: Bool
}

/// Background index loading: the feature/discovery dataset (FP-1/FP-3). It runs detached off the main actor and
/// publishes back when ready, independent of the rest of `AppModel`'s wiring — split out for file size.
extension AppModel {
    /// A dedicated client for the one-shot `/embed` POST, on the addon policy and the addons' shared breaker
    /// pool — so a slow dataset addon is bounded by its host's breaker, like every other addon fan-out.
    /// It also carries atlas's index queries.
    static let embedHTTP = ResilientHTTPClient(wrapping: transport, policy: .aggressive,
                                               breakers: AddonNetwork.breakers)
    /// The billboard's ranking (`FeaturedRanking`), configured like `embedHTTP` but its own client.
    static let rankingHTTP = ResilientHTTPClient(wrapping: transport, policy: .aggressive,
                                                 breakers: AddonNetwork.breakers)

    /// FP-3 `/embed` — embeds free text into the synced index's vector space through the active dataset addon
    /// (the alignment rule: the query embeds through the service that built the corpus). "More Like This" uses
    /// it to place a title too new to be in the index. [] until an addon declaring `embed` is active; a failure
    /// is logged rather than swallowed, since an empty vector is otherwise indistinguishable from "no addon".
    var embedText: @Sendable (String) async -> [Int8] {
        { [state = featureIndex, clients = addonClients] text in
            guard let base = state.embedBase() else { return [] }
            do {
                return try await clients.embed(base: base).queryEmbed(text)
            } catch {
                DenLog.shared.warning(.addon, "query embed failed: \(error)")
                return []
            }
        }
    }

    /// den-atlas's More Like This row for a title, best first (`/index/similar`), films and series together.
    ///
    /// Asked of the server rather than worked out here because the server has what the device does not: the
    /// Wikidata facts, and the per-title narrative facets, taxonomy nouls and critique axes the row is ranked
    /// on. The on-device ranker can only read the premise index's nearest neighbours, so a plot neighbour can
    /// never enter its row — on The Wire that discards Homicide: Life on the Street, which the plot index
    /// ranks tenth and the premise index 2,880th.
    ///
    /// [] when no addon answers index queries, or on any failure, which leaves the on-device ranker to
    /// answer exactly as it does today.
    var serverNeighbours: @Sendable (MediaIdentifier, Int) async -> [MediaIdentifier] {
        { [state = featureIndex, clients = addonClients] identifier, limit in
            guard let base = state.recommendBase() else { return [] }
            do {
                return try await clients.index(base: base).similar(identifier, limit: limit).ids
            } catch {
                DenLog.shared.warning(.addon, "similar failed: \(error)")
                return []
            }
        }
    }

    /// Per-URL TTL for the TMDB disk cache: a title's own detail/credits/etc. is immutable → keep it for
    /// weeks; catalogs / search / trending are volatile → hours (stale-while-revalidate still serves them
    /// instantly, this only sets how soon they refresh in the background).
    nonisolated static func tmdbCacheTTL(_ url: URL) -> TimeInterval {
        let path = url.path
        let stableSuffixes = ["/credits", "/external_ids", "/keywords", "/videos", "/combined_credits"]
        if stableSuffixes.contains(where: path.hasSuffix) || path.contains("/season/") { return .days(30) }
        // /3/{movie,tv,person}/{numeric id} — the detail endpoint — is also immutable.
        let segments = path.split(separator: "/")
        if segments.count == 3, segments[0] == "3",
           ["movie", "tv", "person"].contains(String(segments[1])), Int(segments[2]) != nil {
            return .days(30)
        }
        return .hours(6)
    }

    /// Resolve the dataset addon, and purge what this app used to sync.
    ///
    /// Nothing is downloaded any more. The corpus is asked over HTTP (`AtlasIndex`), so the 47.6 MB of labels
    /// and vectors this app once bundled AND synced has no reader left.
    ///
    /// What remains is one small conditional fetch — the descriptor, to learn which addon answers index
    /// queries and which can embed — and a sweep of the four cache directories a previous version filled.
    /// The sweep is unconditional and runs once per launch: those blobs include TMDb Content, and
    /// COMPLY-01 §1.D is delete-on-termination, which terminating our USE of them is.
    ///
    /// The pinned-key check (FP-3) travelled here with the descriptor, because the descriptor is now the only
    /// thing an addon hands us that we act on. A provider the user has pinned a key for must still sign what
    /// it serves, or Settings › Signing keys would promise a verification nobody performs.
    func startFeatureIndexLoad(addons: AddonStore, registry: AddonRegistry) {
        let datasetHTTP = ResilientHTTPClient(wrapping: Self.transport, policy: .default,
                                              breakers: AddonNetwork.breakers)
        // Asked on every launch, so it is kept on disk and asked for conditionally: an unchanged dataset
        // costs a 304, not the whole descriptor. Offline, the stored copy stands in.
        let descriptorHTTP = CachingHTTPClient(wrapping: datasetHTTP,
                                               store: .persistent(named: "den-dataset-descriptor"), ttl: 0)
        // Read per launch, not snapshotted per provider: pinning a key in Settings takes effect on the next
        // launch rather than needing the app reinstalled.
        startFeatureIndexLoad(
            addons: addons,
            registry: registry,
            services: DatasetSelectionServices(
                descriptorHTTP: descriptorHTTP,
                atlasHTTP: Self.embedHTTP,
                staleCaches: Self.staleDatasetCaches(),
                trustedKey: TrustedKeyStore(defaults: AppEnvironment.current.defaultsSuite).lookup(),
                removesLegacyDescriptor: true
            )
        )
    }

    /// The selection itself, shared by launch, the live membership callback and its real-path regression.
    /// `beginSelection` and the visible withdrawals happen before this returns; descriptor I/O then publishes only
    /// if that selection revision is still current.
    func startFeatureIndexLoad(addons: AddonStore, registry: AddonRegistry,
                               services: DatasetSelectionServices) {
        let selection = featureIndex.beginSelection()
        recommendBase = nil
        useAtlas(nil)
        var clients = addonClients
        clients.transports.descriptor = services.descriptorHTTP
        clients.transports.index = services.atlasHTTP
        datasetSelection = Task.detached(priority: .utility) { [weak self, state = featureIndex, clients] in
            for directory in services.staleCaches { try? FileManager.default.removeItem(at: directory) }
            // The descriptor an older build kept to rebuild the index from cached blobs on a cold start.
            // It is now fetched conditionally through the HTTP cache instead, so this is dead bytes.
            if services.removesLegacyDescriptor {
                UserDefaults.standard.removeObject(forKey: "den.datasetDescriptor")
            }
            for url in await addons.manifestURLs {
                guard let manifest = await registry.manifest(for: url), manifest.provides("dataset") else {
                    continue
                }
                let base = url.deletingLastPathComponent()
                guard let descriptor = try? await clients.descriptor(base: base).dataset() else { continue }
                // Unpinned providers pass untouched — a self-hosted addon you run yourself is the normal
                // case. A pinned one that cannot produce its signature is skipped entirely rather than
                // downgraded to unverified, which is the whole point of opting in.
                let verdict = DatasetSignature.verify(descriptor, publicKey: services.trustedKey(url))
                guard verdict.isAcceptable else {
                    DenLog.shared.error(.addon, "dataset addon at \(base.host ?? "?") is pinned but its "
                                        + "descriptor is \(verdict) — not using it")
                    continue
                }
                // One declaration gates every corpus question — `/index/row`, `/index/taxonomy`,
                // `/index/labels`, `/index/score` are all index queries, and an addon that does not
                // declare them 404s. `/embed` is declared separately, so search can have one without the
                // other.
                guard state.publish(
                    selection: selection,
                    embedBase: descriptor.providesEmbed ? base : nil,
                    recommendBase: descriptor.providesQueries ? base : nil,
                    indexBase: descriptor.providesQueries ? base : nil
                ) else { return }
                break
            }
            guard state.isCurrent(selection: selection) else { return }
            let indexBase = state.indexBase()
            await MainActor.run {
                guard let self, self.featureIndex.isCurrent(selection: selection) else { return }
                self.datasetSelection = nil
                self.recommendBase = state.recommendBase()
                self.useAtlas(indexBase.map {
                    AtlasIndex(client: clients.index(base: $0), artwork: self.artworkHydrator)
                })
            }
        }
    }

    /// The dataset service, once the choice of one has been made; nil when none answered. Asked again after such a
    /// choice (a Retry), it chooses anew.
    func settledAtlas() async -> AtlasIndex? {
        if atlas == nil, datasetSelection == nil, !AppEnvironment.current.isTestRun {
            startFeatureIndexLoad(addons: addonStore, registry: addonRegistry)
        }
        while let selection = datasetSelection, !Task.isCancelled { await selection.value }
        return atlas
    }

    /// Install the production AddonStore → dataset selection → Airing authority bridge. The callback is installed
    /// only by the non-test app initialiser; explicit services keep that exact callback testable without relaxing
    /// the process-wide no-network rule for hosted/UI tests.
    func observeDatasetMembershipChanges(addons: AddonStore, registry: AddonRegistry,
                                         services: DatasetSelectionServices? = nil) {
        let resolved: DatasetSelectionServices
        if let services {
            resolved = services
        } else {
            let datasetHTTP = ResilientHTTPClient(wrapping: Self.transport, policy: .default,
                                                  breakers: AddonNetwork.breakers)
            resolved = DatasetSelectionServices(
                descriptorHTTP: CachingHTTPClient(
                    wrapping: datasetHTTP,
                    store: .persistent(named: "den-dataset-descriptor"),
                    ttl: 0
                ),
                atlasHTTP: Self.embedHTTP,
                staleCaches: Self.staleDatasetCaches(),
                trustedKey: TrustedKeyStore(defaults: AppEnvironment.current.defaultsSuite).lookup(),
                removesLegacyDescriptor: true
            )
        }
        addons.onDatasetMembershipChange = { [weak self] in
            guard let self else { return }
            self.startFeatureIndexLoad(addons: addons, registry: registry, services: resolved)
            Task { await self.airing.providerDidChange() }
        }
    }

    /// The four directories earlier versions synced the corpus into — the plot index, the poster sidecar, the
    /// premise index and the facet blob. Each was a sibling of the others so that one store's prune could
    /// never reach another's blobs; they are listed here only to be deleted.
    ///
    /// Application Support is tried first because that is where they were written, with Caches and temp as the
    /// same fallbacks the stores used — a device that refuses Application Support (the Apple TV does) put them
    /// in Caches, and the sweep has to look where they actually landed.
    static func staleDatasetCaches() -> [URL] {
        let fm = FileManager.default
        let base = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? (try? fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        return ["den-dataset-index", "den-dataset-metadata", "den-dataset-premise", "den-dataset-facets"]
            .map { base.appendingPathComponent($0, isDirectory: true) }
    }

    /// Delete the on-device title index database (and its journal files) that earlier versions kept in Application
    /// Support, or in Caches on a device that refuses Application Support. Nothing reads it any more. A file that
    /// is absent is not an error; one that cannot be removed is logged.
    nonisolated static func removeLegacyTitleIndex() {
        let fm = FileManager.default
        for directory in [FileManager.SearchPathDirectory.applicationSupportDirectory, .cachesDirectory] {
            guard let base = try? fm.url(for: directory, in: .userDomainMask, appropriateFor: nil, create: false)
            else { continue }
            for suffix in ["", "-wal", "-shm"] {
                let url = base.appendingPathComponent("den-title-index.sqlite" + suffix)
                guard fm.fileExists(atPath: url.path) else { continue }
                do {
                    try fm.removeItem(at: url)
                } catch {
                    DenLog.shared.warning(.tmdb, "could not remove the old title index \(url.lastPathComponent): \(error)")
                }
            }
        }
    }

    /// tvOS hands an app very little durable local storage, and a device that refuses Application Support
    /// used to drop straight to an in-memory store — which is exactly how a watchlist looks "emptied" after
    /// every relaunch. Caches is tried first instead of giving up: the system may purge it under storage
    /// pressure, but it survives a relaunch, and losing the list occasionally beats losing it always.
    /// Whichever location fails, it fails *with its reason* — a swallowed error here is unfixable in the field. A
    /// refused location is a notice, since the device refuses Application Support on every launch; only no store
    /// on disk at all is an error.
    nonisolated static func makeLibraryStore() -> any LibraryStore {
        let candidates: [(name: String, directory: FileManager.SearchPathDirectory)] =
            [("Application Support", .applicationSupportDirectory), ("Caches", .cachesDirectory)]
        for candidate in candidates {
            let dir: URL
            do {
                dir = try FileManager.default.url(for: candidate.directory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
            } catch {
                DenLog.shared.notice(.library, "no \(candidate.name) directory for the library: \(error)")
                continue
            }
            let path = dir.appendingPathComponent("den-library.sqlite").path
            do {
                let store = try SQLiteLibraryStore(path: path)
                // Says WHICH location won. "No error" is not the same evidence as "opened on disk", and
                // telling them apart is the difference between a persisting library and a silent amnesiac.
                DenLog.shared.info(.library, "library store open on disk in \(candidate.name)")
                return store
            } catch {
                DenLog.shared.error(.library, "SQLite library open FAILED at \(path): \(error)")
            }
        }
        DenLog.shared.error(.library, "library falling back to IN-MEMORY — watchlist/progress will NOT survive relaunch")
        return InMemoryLibraryStore()
    }

    /// The episode store's database, beside the library database: in Application Support, else in Caches, as the
    /// library store does — the Apple TV refuses Application Support. The same file the episode store has always
    /// used, so the one-time import (`EpisodeLegacyStore`) finds the earlier table beside the shared store's. nil
    /// when neither directory opens — the store then lives in memory, said so in the log. Called on its worker.
    nonisolated static func episodeStorePath() -> String? {
        let candidates: [(name: String, directory: FileManager.SearchPathDirectory)] =
            [("Application Support", .applicationSupportDirectory), ("Caches", .cachesDirectory)]
        for candidate in candidates {
            do {
                let dir = try FileManager.default.url(for: candidate.directory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
                return dir.appendingPathComponent("den-episode-progress.sqlite").path
            } catch {
                DenLog.shared.notice(.library, "episode store directory unavailable in \(candidate.name): \(error)")
            }
        }
        return nil
    }

    /// The running app version for the min-version gate (CC-09).
    static var appVersion: SemanticVersion {
        SemanticVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
            ?? SemanticVersion(1, 0, 0)
    }

    /// Deterministic seed for `--uitesting` (a watchlist movie + an in-progress show).
    static var uiTestingLibrarySeed: [LibraryRecord] {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        // `LibraryModel.watchlist` requires `posterPath != nil` (a record with no artwork can't render a
        // card), so a seed without one produced an empty Watchlist section — the seed has to be a title the
        // UI can actually draw, not just a status row.
        var watchlistItem = LibraryRecord(id: MediaIdentifier(1, .movie), status: .watchlist, addedAt: t,
                                          title: "Mock Heat", posterPath: "/mock1.jpg", at: t)
        var inProgress = LibraryRecord(id: MediaIdentifier(101, .tv), status: .inProgress, progress: 0.45,
                                       addedAt: t, title: "Mock Severance", posterPath: "/mock101.jpg", at: t)
        watchlistItem.reaction = Stamped(.like, at: t)
        inProgress.reaction = Stamped(.love, at: t)
        // A THIRD, older seed. "Because you watched" uses only the 2 most recent seeds while "You Might
        // Also Like" aggregates all of them, and every reco row dedupes against the rows above it — so with
        // exactly two records YML is always a subset of what BYW already showed and can never render. The
        // older timestamp keeps it out of BYW's `prefix(2)` so it is YML's alone.
        let older = t.addingTimeInterval(-86_400)
        var watched = LibraryRecord(id: MediaIdentifier(2, .movie), status: .watched, addedAt: older,
                                    title: "Mock Drive", posterPath: "/mock2.jpg", at: older)
        watched.watchedAt = older
        let layout = ProcessInfo.processInfo.arguments.contains("--watchlist-layout")
            ? uiTestingWatchlistLayoutSeed : []
        let large = ProcessInfo.processInfo.arguments.contains("--large-library") ? uiTestingLargeLibrarySeed : []
        return [watchlistItem, inProgress, watched] + layout + large
    }

    /// A library the size of the owner's TV, for the rendering benchmarks: 500 series and 500 films watched over two
    /// years, and 40 titles saved. Ids start past every fixture title's.
    static var uiTestingLargeLibrarySeed: [LibraryRecord] {
        let t = Date(timeIntervalSince1970: 1_699_000_000)
        return (0..<1040).map { n in
            let type: MediaType = n.isMultiple(of: 2) ? .tv : .movie
            let at = t.addingTimeInterval(-Double(n) * 60_000)
            var record = LibraryRecord(id: MediaIdentifier(10_000 + n, type), status: n < 1000 ? .watched : .watchlist,
                                       addedAt: at, title: "Mock Title \(n)", posterPath: "/mock\(n % 40 + 1).jpg",
                                       at: at)
            if n < 1000 { record.watchedAt = at }
            return record
        }
    }

    /// Adds the missing media type to both library collections for the Watchlist tabs/filter UI tests.
    /// Opt-in keeps the broad UI suite's long-standing recommendation seed unchanged.
    static var uiTestingWatchlistLayoutSeed: [LibraryRecord] {
        let t = Date(timeIntervalSince1970: 1_699_900_000)
        let savedMovie = LibraryRecord(id: MediaIdentifier(3, .movie), status: .watchlist,
                                       addedAt: t.addingTimeInterval(-60), title: "Mock Arrival",
                                       posterPath: "/mock3.jpg", at: t)
        let savedSeries = LibraryRecord(id: MediaIdentifier(102, .tv), status: .watchlist, addedAt: t,
                                        title: "Mock Silo", posterPath: "/mock102.jpg", at: t)
        let secondSavedSeries = LibraryRecord(id: MediaIdentifier(103, .tv), status: .watchlist,
                                              addedAt: t.addingTimeInterval(-60), title: "Mock Dark",
                                              posterPath: "/mock103.jpg", at: t)
        var watchedSeries = LibraryRecord(id: MediaIdentifier(202, .tv), status: .watched,
                                          addedAt: t.addingTimeInterval(-86_400), title: "Mock Slow Horses",
                                          posterPath: "/mock202.jpg", at: t)
        watchedSeries.watchedAt = t
        // The only title watched in its month, a month before the others, so a test can empty a month.
        let earlier = t.addingTimeInterval(-40 * 86_400)
        var loneMonth = LibraryRecord(id: MediaIdentifier(203, .movie), status: .watched, addedAt: earlier,
                                      title: "Mock Oldboy", posterPath: "/mock203.jpg", at: earlier)
        loneMonth.watchedAt = earlier
        return [savedMovie, savedSeries, secondSavedSeries, watchedSeries, loneMonth]
    }

    /// A title's own language, for sinking dubs in the pick order. Injected into the sources provider
    /// rather than reached for: only TMDB knows it — the addon reports what a file contains and nothing
    /// about what the title IS.
    static func originalLanguageLookup(_ discovery: TMDBDiscovery)
        -> @Sendable (MediaIdentifier) async -> String? {
        { try? await discovery.detail($0).detail.originalLanguage }
    }
}
