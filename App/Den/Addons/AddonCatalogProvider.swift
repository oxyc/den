import DenKit
import Foundation

/// A browse row sourced from a `catalog` addon (ADDON-01) — e.g. "Netflix" from a streaming-catalog addon.
struct AddonCatalogRow: Identifiable, Sendable {
    let id: String        // "<addonID>:<type>:<catalogID>" — stable across refreshes
    let title: String
    var heading: ShelfHeading? = nil
    /// The TMDB watch-provider id(s) this row covers, when the addon declared them. Lets a service surface
    /// find the chart row for its own service without parsing "Popular on Netflix".
    let serviceIDs: Set<Int>
    let items: [MediaItem]
    /// Fetches page `n` (1-based; page 1 is already in `items`). Translates to Stremio's `skip` item OFFSET
    /// internally, using the raw size of page 1 — so callers pass a page number like every other paged row and
    /// the protocol detail stays in the addon layer. nil when the catalog declared no `skip` extra: the row is
    /// then a single fixed response, which is what every addon row used to be.
    let loadMore: (@Sendable (Int) async throws -> [MediaItem])?
    /// Position in the addons' manifest order (addon index × 100 + catalog index within the manifest). Rows
    /// resolve concurrently/out of order, so the view sorts by this to render them in the addon's declared
    /// order (e.g. "Trending Everywhere" before "Popular on Netflix") — not in network-completion order.
    let order: Int
}

/// Reads `catalog` rows from the user's installed addons for one media type. **Network-tolerant, lazy,
/// concurrent + streaming:** every catalog across every addon is fetched *at once* (a slow community host
/// with 7 catalogs was the "very slow" — they were fetched serially and awaited as a batch), and each row
/// is yielded the moment it resolves, so the first row shows immediately instead of after the slowest.
/// A slow/down addon simply contributes nothing (never throws).
struct AddonCatalogProvider {
    private struct RowOptions: Sendable {
        let manifest: AddonManifest
        let order: Int
        let country: String?
        let metadataCache: TitleMetadataCacheClient
    }

    let store: AddonStore
    /// Catalog clients carry the active profile's policy as `AddonClientFactory.catalog(_:at:)` decides: atlas's
    /// catalogs are asked with it, and under a restricted policy every other addon's catalog is left out.
    let clients: AddonClientFactory
    let registry: AddonRegistry
    let metadataCache: TitleMetadataCacheClient

    init(store: AddonStore, clients: AddonClientFactory, registry: AddonRegistry,
         metadataCache: TitleMetadataCacheClient? = nil) {
        self.store = store
        self.clients = clients
        self.registry = registry
        self.metadataCache = metadataCache ?? TitleMetadataCacheClient(
            httpClient: clients.transports.catalog, baseURL: DenEdge.baseURL(),
            member: { RouteResolver.libraryKeys() })
    }

    /// Rows for `type`, streamed as each resolves (concurrently). Each row carries its manifest-order index
    /// so the view can render them in the addon's declared order regardless of completion order. The manifest
    /// comes from the shared registry (cached, resolved once across providers).
    ///
    /// **Service-scoped catalogs are excluded by default.** A catalog declaring a provider id belongs to one
    /// service, and those rows live on that service's own screen (reached from the Home shelf) — rendering them
    /// here too gave two answers to "what's popular on Netflix" on one tab, and cost a request per service per
    /// sort on every visit. With den-atlas that is 13 concurrent JustWatch-backed fetches instead of 1, which is
    /// felt on entering Movies/Series. Generic catalogs ("Trending Everywhere") still render here.
    func rowStream(type: MediaType, includingServiceRows: Bool = false) -> AsyncStream<AddonCatalogRow> {
        let store = self.store, clients = self.clients, registry = self.registry, metadataCache = self.metadataCache
        return AsyncStream { continuation in
            let task = Task {
                let urls = await store.manifestURLs
                // Every addon, and every catalog within it, fetched concurrently — wall-clock is the single
                // slowest catalog, not the sum.
                await withTaskGroup(of: Void.self) { addons in
                    for (addonIndex, url) in urls.enumerated() {
                        addons.addTask {
                            guard let manifest = await registry.manifest(for: url),
                                  manifest.provides("catalog"),
                                  let client = clients.catalog(manifest, at: url)
                            else { return }
                            let catalogsForType = manifest.catalogs.filter {
                                $0.type == type && (includingServiceRows || $0.serviceIDs.isEmpty)
                            }
                            await withTaskGroup(of: AddonCatalogRow?.self) { catalogs in
                                for (catalogIndex, catalog) in catalogsForType.enumerated() {
                                    catalogs.addTask {
                                        await Self.row(catalog: catalog, type: type, client: client,
                                                       options: RowOptions(manifest: manifest,
                                                                           order: addonIndex * 100 + catalogIndex,
                                                                           country: nil,
                                                                           metadataCache: metadataCache))
                                    }
                                }
                                for await row in catalogs {
                                    if let row { continuation.yield(row) }
                                }
                            }
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The client for one addon's catalogs over `http`, as `AddonClientFactory.catalog(_:at:)` builds it. Kept for the
    /// Kid-policy tests, which pin the rule through this entry point.
    static func client(for manifest: AddonManifest, at url: URL, http: any HTTPClient,
                       policy: AtlasPolicyScope?) -> AddonClient? {
        AddonClientFactory(http: http, policy: policy).catalog(manifest, at: url)
    }

    /// One catalog → one row (or nil: not browsable, failed, or nothing mappable). Extracted from the nested
    /// task groups both for readability and because the inline version defeated the type checker.
    private static func row(catalog: AddonCatalog, type: MediaType, client: AddonClient,
                            options: RowOptions) async -> AddonCatalogRow? {
        // Forward the user's availability region for region-aware catalogs (den-atlas's "Popular on…" rows when
        // configured `auto`) — the same region the TMDB service rows use, so Settings and the addon rows can't
        // disagree. Falls back to the device Region setting (no location prompt). Addons that don't declare the
        // extra get no country and use their own default.
        //
        // `requested` overrides that for a service picked in another country (SVC-2): atlas returns genuinely
        // different catalogs per market, which is the whole reason Netflix FI and Netflix US are two shelves.
        let country = catalog.supportsCountry ? (options.country ?? UserPreferences.effectiveWatchRegion()) : nil
        // A catalog that REQUIRES an extra we can't supply isn't a browse row.
        guard catalog.isBrowsable else { return nil }

        let items: [AddonCatalogItem]
        do {
            items = try await client.catalog(type: type, id: catalog.catalogID, country: country)
        } catch {
            // A down addon contributes nothing (by design) but must not do so silently — this is the only
            // place the failure is observable.
            DenLog.shared.error(.addon, "catalog \(catalog.id) from \(options.manifest.id) failed: \(error)")
            return nil
        }
        let media = await AddonCatalogItem.mediaItems(items, from: options.manifest,
                                                      metadataCache: options.metadataCache)
        guard !media.isEmpty else { return nil }

        // The addon's page size is whatever page 1 returned — the protocol has no total and no declared size.
        // Count the RAW metas, not the mapped MediaItems: the offset addresses the addon's own list, so items
        // we drop (no `moviedb_id`) still occupy a slot in it.
        let rawPageSize = items.count
        var pager: (@Sendable (Int) async throws -> [MediaItem])?
        if catalog.supportsSkip {
            let catalogID = catalog.catalogID
            pager = { page in
                // `page` is 1-based and page 1 is already held.
                let offset = rawPageSize * max(0, page - 1)
                let next = try await client.catalog(type: type, id: catalogID, country: country, skip: offset)
                return await AddonCatalogItem.mediaItems(next, from: options.manifest,
                                                         metadataCache: options.metadataCache)
            }
        }
        return AddonCatalogRow(id: "\(options.manifest.id):\(catalog.id)", title: catalog.name,
                               heading: catalog.heading,
                               serviceIDs: catalog.serviceIDs, items: media, loadMore: pager,
                               order: options.order)
    }

    /// The catalogs an installed addon declares **for one specific service** — matched on the addon's declared
    /// provider id, never on its display name. Used by the service channel screen to borrow the addon's real
    /// chart ordering (JustWatch) in place of TMDB popularity, and to get a true "recently added" row that TMDB
    /// has no data for at all. Returns [] when no installed addon covers the service.
    func rows(forService serviceID: Int, type: MediaType,
              country: String? = nil) async -> [AddonCatalogRow] {
        let store = self.store, clients = self.clients, registry = self.registry, metadataCache = self.metadataCache
        // Concurrent, like `rowStream` — an earlier serial loop made wall-clock the SUM of every round-trip
        // (4+ JustWatch-backed fetches for one service, after a manifest resolution each), which is worse than
        // the tab behaviour it replaced.
        return await withTaskGroup(of: [AddonCatalogRow].self) { addons in
            for (addonIndex, url) in await store.manifestURLs.enumerated() {
                addons.addTask {
                    guard let manifest = await registry.manifest(for: url),
                          manifest.provides("catalog"),
                          let client = clients.catalog(manifest, at: url)
                    else { return [] }
                    let matching = manifest.catalogs.enumerated().filter {
                        $0.element.type == type && $0.element.covers(serviceID)
                    }
                    return await withTaskGroup(of: AddonCatalogRow?.self) { catalogs in
                        for (catalogIndex, catalog) in matching {
                            catalogs.addTask {
                                await Self.row(catalog: catalog, type: type, client: client,
                                               options: RowOptions(manifest: manifest,
                                                                   order: addonIndex * 100 + catalogIndex,
                                                                   country: country,
                                                                   metadataCache: metadataCache))
                            }
                        }
                        var out: [AddonCatalogRow] = []
                        for await row in catalogs { if let row { out.append(row) } }
                        return out
                    }
                }
            }
            var all: [AddonCatalogRow] = []
            for await rows in addons { all.append(contentsOf: rows) }
            return all.sorted { $0.order < $1.order }
        }
    }
}
