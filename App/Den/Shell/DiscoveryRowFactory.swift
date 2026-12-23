import DenKit
import Foundation

/// DT-K — the shared builder for discovery/catalog rows, used by BOTH Home and Movies/Series so the
/// category→loader mapping and the off-actor index scan live in ONE place (they were
/// byte-for-byte duplicated per screen, which had already drifted).
enum DiscoveryRowFactory {
    /// Current calendar year for decade rows. Computed once per launch.
    static let currentYear = Calendar.current.component(.year, from: Date())

    /// How many titles an index row asks for per page. atlas orders a row by confidence then votes, so
    /// paging is stable: the same label always yields the same order, and the row ends where the corpus
    /// does rather than at a cap this file chose.
    private static let indexPageSize = 24

    /// The client-side primary-genre constraint attached to a plain genre category, if any.
    static func primaryGenre(for cat: DiscoveryCategory) -> Int? {
        guard case .discover(let query) = cat.source else { return nil }
        return query.primaryGenre
    }

    /// A self-loading poster loader for one discovery category. A `/discover` category pages
    /// atlas's filter where atlas can express it (genre, decade, country, a recipe's subgenre) and TMDb otherwise
    /// or when atlas does not answer (`AtlasFilterFeed`); a label category pages atlas's row for that label.
    static func loader(for cat: DiscoveryCategory, discovery: any Discovery,
                       atlas: AtlasIndex?) -> (Int) async throws -> [MediaItem] {
        switch cat.source {
        case .discover(let query):
            let feed = discoverFeed(query, recipe: cat.recipe, discovery: discovery, atlas: atlas)
            guard atlas?.failsClosed == true else { return { try await feed.page($0) } }
            return { page in
                do {
                    return try await feed.page(page)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    DenLog.shared.warning(.addon, "restricted atlas category \(cat.id) failed: \(error)")
                    throw AtlasPresentationError.unavailable
                }
            }
        case .subgenre(let label):
            return { page in
                try await indexItems(atlas: atlas, axis: "subgenre", label: label,
                                     type: cat.mediaType, page: page)
            }
        case .mood(let label):
            return { page in
                try await indexItems(atlas: atlas, axis: "mood", label: label,
                                     type: cat.mediaType, page: page)
            }
        case .plotFacet(let axis, let value):
            return { page in
                try await indexItems(atlas: atlas, axis: axis, label: value,
                                     type: cat.mediaType, page: page)
            }
        }
    }

    /// A `/discover` browse, from atlas's filter first and TMDb discover behind it. A recipe reaches atlas in its
    /// own terms (its subgenre, as Den Web sends it), or not at all where it has none.
    static func discoverFeed(_ query: DiscoverQuery, recipe: Recipe? = nil, discovery: any Discovery,
                             atlas: AtlasIndex?) -> AtlasFilterFeed {
        let fetch: AtlasFilterFeed.Fallback = { try await discovery.discover($0, page: $1) }
        // A restricted profile cannot fall through to TMDB, whose pages carry no eligibility evidence. Use the
        // exact Atlas-only feed so transport/server/malformed failures throw while a valid empty page stays empty.
        if let atlas, atlas.failsClosed {
            let selection = recipe.flatMap { AtlasFilter.items(forRecipe: $0, mediaType: query.mediaType) }
                ?? AtlasFilter.items(for: query)
            return AtlasFilterFeed(mediaType: query.mediaType, items: selection, atlas: atlas)
        }
        guard let recipe else { return AtlasFilterFeed(query: query, atlas: atlas, fallback: fetch) }
        return AtlasFilterFeed(query: query, items: AtlasFilter.items(forRecipe: recipe, mediaType: query.mediaType),
                               atlas: atlas, fallback: fetch)
    }

    /// One page of a label row, drawable.
    ///
    /// atlas's row response carries the card; only its artwork is filled in, by the `AtlasIndex` itself (the
    /// published store has no posters since #118), for the whole page at once. The page is never cut to
    /// `items(for:)`'s default limit of 8, which once rendered every subgenre and mood row eight posters deep
    /// against buckets holding hundreds. The row ends where the corpus does.
    static func indexItems(atlas: AtlasIndex?, axis: String, label: String, type: MediaType,
                           page: Int = 1) async throws -> [MediaItem] {
        guard let atlas, page > 0 else { return [] }
        do {
            return try await atlas.rowThrowing(type, constraints: [(axis, label)],
                                               skip: (page - 1) * indexPageSize, limit: indexPageSize).titles
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            DenLog.shared.warning(.addon, "atlas row \(axis)=\(label) failed: \(error)")
            throw AtlasPresentationError.unavailable
        }
    }
}
