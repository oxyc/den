import Foundation

extension TitleSearchEngine {
    /// How many "films like it" follow a title typed by name, ahead of the rest of the results: Den Web's tail
    /// (`TAIL_LIMIT` in its search), so a query lists the same neighbours on every client.
    public static let similarTitlesDepth = 12

    /// Search as both Apple apps run it: atlas's lanes (semantic, similar titles, facets, its reading of the query,
    /// its own title search) from `atlas`, and catalog add-ons' own search from `catalogSearch`.
    ///
    /// `atlas` is asked per query and nil while no dataset add-on is known; the semantic and similar lanes then
    /// answer empty and the throwing lanes throw `AtlasPresentationError.unavailable`, so search runs on its
    /// title and TMDB lanes.
    public static func lanes(
        client: TMDBClient,
        atlas: @escaping @Sendable () -> AtlasIndex?,
        catalogSearch: (@Sendable (String) async -> [MediaItem])?,
        hydrationCache: TitleHydrationCache = TitleHydrationCache(),
        searchCache: SearchResultsCache = SearchResultsCache()
    ) -> TitleSearchEngine {
        @Sendable func throwing<T: Sendable>(_ ask: @Sendable (AtlasIndex) async throws -> T) async throws -> T {
            guard let index = atlas() else { throw AtlasPresentationError.unavailable }
            do {
                return try await ask(index)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw AtlasPresentationError.unavailable
            }
        }
        return TitleSearchEngine(
            client: client, hydrationCache: hydrationCache, searchCache: searchCache,
            semanticSearch: { text in await atlas()?.query(text).map(\.identifier) ?? [] },
            similarTitles: { id in
                guard let index = atlas() else { return [] }
                return (try? await index.similar(to: id, limit: similarTitlesDepth).titles.map(\.identifier)) ?? []
            },
            addonSearch: catalogSearch,
            facetFilter: { text in try await throwing { try await $0.facetsThrowing(text) } },
            atlasQuery: { text in try await throwing { try await $0.queryAnswerThrowing(text) } },
            atlasTitleSearch: { text in try await throwing { try await $0.titleSearchThrowing(text) } }
        )
    }
}

/// Catalog add-ons' own search (ADDON-03): a text query fanned over every installed add-on that declared a
/// searchable catalog, its metas returned as cards, duplicates dropped in add-on order.
public enum CatalogAddonSearch {
    public static func search(
        _ query: String, manifests: [URL], registry: AddonRegistry, clients: AddonClientFactory,
        metadataCache: TitleMetadataCacheClient?
    ) async -> [MediaItem] {
        let perAddon = await withTaskGroup(of: (Int, [MediaItem]).self) { addons -> [[MediaItem]] in
            for (position, url) in manifests.enumerated() {
                addons.addTask {
                    guard let manifest = await registry.manifest(for: url), manifest.provides("catalog")
                    else { return (position, []) }
                    let searchable = manifest.catalogs.filter(\.supportsSearch)
                    guard !searchable.isEmpty else { return (position, []) }
                    let client = clients.catalogSearch(url)
                    let found = await withTaskGroup(of: [MediaItem].self) { cats -> [MediaItem] in
                        for cat in searchable {
                            cats.addTask {
                                guard let items = try? await client.searchCatalog(
                                    type: cat.type, id: cat.catalogID, query: query)
                                else { return [] }
                                return await AddonCatalogItem.mediaItems(
                                    items, from: manifest, metadataCache: metadataCache)
                            }
                        }
                        var out: [MediaItem] = []
                        for await m in cats { out += m }
                        return out
                    }
                    return (position, found)
                }
            }
            var ordered = [[MediaItem]](repeating: [], count: manifests.count)
            for await (position, items) in addons { ordered[position] = items }
            return ordered
        }
        var seen = Set<MediaIdentifier>()
        return perAddon.joined().filter { seen.insert($0.identifier).inserted }
    }
}

extension AddonCatalogItem {
    /// An add-on's catalog metas as cards, for its rows and its search alike.
    ///
    /// A dataset add-on's (atlas) JustWatch-sourced IMDb score remains on the card and is published with explicit
    /// provenance. Shared metadata fills only fields the row did not carry itself. Without a metadata cache the cards
    /// are the add-on's own.
    public static func mediaItems(_ items: [AddonCatalogItem], from manifest: AddonManifest,
                                  metadataCache: TitleMetadataCacheClient?) async -> [MediaItem] {
        let mapped = items.compactMap { $0.toMediaItem() }
        guard manifest.supports(.dataset), let metadataCache else { return mapped }
        async let publication: Void = metadataCache.observeAtlas(items)
        async let lookup = metadataCache.metadata(for: mapped.map(\.identifier))
        let (_, metadata) = await (publication, lookup)
        return mapped.map { item in
            guard let shared = metadata[item.identifier] else { return item }
            let source: RatingSource? = shared.ratingSource.map { $0 == .tmdb ? .tmdb : .imdb }
            return item.withPosterMetadata(rating: shared.rating, votes: shared.voteCount,
                                           source: source, poster: shared.posterPath)
        }
    }
}
