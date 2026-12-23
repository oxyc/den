import Foundation

/// One state of a search in progress: the results as far as they are known, and whether they are final.
///
/// An unsettled snapshot is complete in membership but not in detail: some cards carry only a title, because
/// the poster, localized title or collection it waits on is still being fetched. Every snapshot supersedes the
/// one before it. The settled one is the result the search would have returned had it waited for everything.
public struct SearchSnapshot: Sendable {
    public var items: [SearchItem]
    public var settled: Bool

    public init(items: [SearchItem], settled: Bool) {
        self.items = items
        self.settled = settled
    }
}

/// Title search as every Apple client runs it: atlas reads the words and routes them, and TMDB's multi-search,
/// addon catalogs and atlas's semantic hits answer them as lanes, streamed as each answers (`snapshots`). The TV
/// wires every lane; the phone wires TMDB and atlas. A lane left nil is skipped, so a client with none of the
/// extras searches TMDB alone, exactly as `TMDBTitleSearch` does.
///
/// Profile policy stays outside: `eligibleStream` is the restricted path, and the caller decides which one a
/// profile may run.
public struct TitleSearchEngine: Sendable {
    public let client: TMDBClient
    /// Per-session hydration cache (semantic/similar neighbours and the titles' details share it).
    public var hydrationCache: TitleHydrationCache
    /// Per-session cache of the fully-fused search result, keyed by query (PERF #4). A repeat/backspace query —
    /// the common "search → open a title → back" loop — paints instantly instead of re-running the fan-out.
    /// Stores the UNFILTERED fused list; the caller re-applies watched/hidden filtering on each paint.
    public var searchCache: SearchResultsCache
    /// How long details landing after the first paint are gathered before the results repaint once for all of
    /// them, so a burst of posters is one redraw rather than one per poster.
    public var landingCoalesce: Duration
    /// How long a search waits for atlas's reading of the words before the general lanes paint without it. atlas
    /// answers well inside it unless it is cold or far away, when the search would otherwise show nothing until
    /// that request timed out.
    public var atlasRoutingWait: Duration
    /// Semantic search source (FP-3): query text → tmdb ids. nil → no semantic lane beyond atlas's own answer.
    public var semanticSearch: (@Sendable (String) async -> [MediaIdentifier])?
    /// Content-ANN neighbors of a matched title (FP-3): a title typed by name expands to films like it,
    /// spliced right after the exact match. nil → search doesn't add the "similar" block.
    public var similarTitles: (@Sendable (MediaIdentifier) async -> [MediaIdentifier])?
    /// External search source (ADDON-03): fans a text query over installed addons that declared a searchable
    /// catalog, returning their ranked metas as MediaItems. nil → no addon search.
    public var addonSearch: (@Sendable (String) async -> [MediaItem])?
    /// DT-I facet filter: the RAW query → the matching tmdb ids in rank order, from atlas
    /// (`/index/facets`). nil, or empty → attribute queries fall through to the normal title + semantic path.
    public var facetFilter: (@Sendable (String) async throws -> [MediaIdentifier])?
    /// atlas's reading of the RAW query and its answer (`/index/query.json`): which lane the query takes
    /// (`SearchLane`), and the semantic lane's hits when that is general search over the same words. nil, or
    /// nil answers → every query takes the general lanes, and `semanticSearch` answers the semantic one.
    public var atlasQuery: (@Sendable (String) async throws -> AtlasQueryAnswer?)?
    /// atlas's own title-name search (`den-titles`), already filtered by the active profile's policy. The one
    /// title-name lane a restricted profile has: TMDB multi-search and other addons' catalogs carry no maturity
    /// evidence.
    public var atlasTitleSearch: (@Sendable (String) async throws -> [MediaIdentifier])?

    public init(client: TMDBClient,
                hydrationCache: TitleHydrationCache = TitleHydrationCache(),
                searchCache: SearchResultsCache = SearchResultsCache(),
                landingCoalesce: Duration = .milliseconds(120), atlasRoutingWait: Duration = .seconds(2),
                semanticSearch: (@Sendable (String) async -> [MediaIdentifier])? = nil,
                similarTitles: (@Sendable (MediaIdentifier) async -> [MediaIdentifier])? = nil,
                addonSearch: (@Sendable (String) async -> [MediaItem])? = nil,
                facetFilter: (@Sendable (String) async throws -> [MediaIdentifier])? = nil,
                atlasQuery: (@Sendable (String) async throws -> AtlasQueryAnswer?)? = nil,
                atlasTitleSearch: (@Sendable (String) async throws -> [MediaIdentifier])? = nil) {
        self.client = client
        self.hydrationCache = hydrationCache
        self.searchCache = searchCache
        self.landingCoalesce = landingCoalesce
        self.atlasRoutingWait = atlasRoutingWait
        self.semanticSearch = semanticSearch
        self.similarTitles = similarTitles
        self.addonSearch = addonSearch
        self.facetFilter = facetFilter
        self.atlasQuery = atlasQuery
        self.atlasTitleSearch = atlasTitleSearch
    }

    /// Hydrate a list of ids into drawable cards, in order, through the per-session hydration cache.
    public func items(for ids: [MediaIdentifier], limit: Int = 8) async -> [MediaItem] {
        let limited = Array(ids.prefix(limit))
        return await orderedConcurrentMap(limited) { id in await self.mediaItem(for: id) }
    }

    public func mediaItem(for id: MediaIdentifier) async -> MediaItem? {
        await hydrationEntry(id)?.item
    }

    /// The DT-I strong-attribute search path — "spanish series", "80s korean horror".
    ///
    /// atlas filters the whole corpus on what the query named and ranks the leftover theme semantically;
    /// this leads with a person's filmography when the words name one. Returns an empty array when this
    /// query has no usable facet result — nothing, or only titles atlas says contradict the facet — in which
    /// case the caller runs the normal title + TMDB + semantic lanes.
    func facetSearchResults(query: String, reading: AtlasQueryAnswer.Reading,
                            answer: AtlasQueryAnswer?) async -> [SearchItem] {
        guard let facetFilter else { return [] }
        // "<person> in <facet>" — e.g. "spanish series jose coronado". If the words name a person, their
        // filmography (filtered to the facet's media type) is what the user wants: atlas's person where it found
        // one, else whatever the facet left over. Kicked off CONCURRENTLY so a themed leftover ("about a heist")
        // that isn't a person adds no serial cost.
        let person = reading.person ?? (reading.leftover.isEmpty ? nil : reading.leftover)
        async let personTask = facetPersonHits(name: person, mediaType: reading.mediaType)
        let candidates = SearchLane.facetTitles((try? await facetFilter(query)) ?? [], answer: answer)

        guard !candidates.isEmpty else {
            // No facet candidates, but the leftover may still name a person → their filmography.
            guard let personHits = await personTask, !personHits.isEmpty else { return [] }
            var seen = Set<String>()
            return personHits.filter { seen.insert($0.id).inserted }
        }

        let ordered = candidates
        let facetItems = await items(for: Array(ordered.prefix(50)), limit: 50).map(SearchItem.media)
        // The person lane leads when the leftover named a person; else the facet-filtered results.
        // (The person lookup already overlapped the semantic + item fetches above.)
        let lead = (await personTask).flatMap { $0.isEmpty ? nil : $0 } ?? facetItems
        var seen = Set<String>()
        return lead.filter { seen.insert($0.id).inserted }
    }

    /// Lead with the exact title, then films like it (franchise clusters via ANN neighbours).
    ///
    /// Pulls the exact match up from wherever the fused lanes ranked it, so searching a title returns that
    /// title first and its siblings next rather than whatever TMDB ranked highest.
    func anchoringExactTitle(in fused: [SearchItem], query: String) async -> [SearchItem] {
        let anchorIdx = fused.firstIndex { Self.isExactTitle($0, query: query) }
        guard let anchorIdx else { return fused }
        let anchorItem = fused[anchorIdx]
        guard case .media(let anchor) = anchorItem, let similarTitles else {
            var rest = fused
            rest.remove(at: anchorIdx)
            return [anchorItem] + rest
        }
        let neighborIDs = await similarTitles(anchor.identifier)
        let similar = await items(for: neighborIDs, limit: neighborIDs.count).map(SearchItem.media)
        let promoted = Set(similar.map(\.id)).union([anchorItem.id])
        return [anchorItem] + similar + fused.filter { !promoted.contains($0.id) }
    }

    /// External addon search (ADDON-03): the injected `addonSearch` closure fans a query over installed
    /// searchable-catalog addons and returns MediaItems, wrapped as `.media` SearchItems. Empty when no
    /// addon declares `search` → search behaves exactly as before.
    func addonHits(_ query: String) async -> [SearchItem] {
        guard let addonSearch else { return [] }
        return await addonSearch(query).map(SearchItem.media)
    }

    static func isExactTitle(_ item: SearchItem, query: String) -> Bool {
        TMDBTitleSearch.isExactTitle(item, query: query)
    }

    /// Stable-promote any exact title match to the front. No-op when nothing matches exactly.
    static func promotingExactTitleMatches(_ items: [SearchItem], query: String) -> [SearchItem] {
        TMDBTitleSearch.promotingExactTitleMatches(items, query: query)
    }

    /// Semantic hits (FP-3), hydrated to displayable items. Empty when no semantic source is wired or the query
    /// embeds to nothing — search then behaves exactly as before.
    func semanticHits(_ query: String) async -> [SearchItem] {
        guard let semanticSearch else { return [] }
        let ids = await semanticSearch(query)
        guard !ids.isEmpty else { return [] }
        return (await items(for: ids, limit: ids.count)).map(SearchItem.media)
    }

    /// When the top TMDB result is a person, lead their section with the actor's notable films (SEARCH-01).
    func expandingTopPerson(_ items: [SearchItem]) async -> [SearchItem] {
        await TMDBTitleSearch(client: client).expandingTopPerson(items)
    }

    /// A facet query that names a person — "spanish series jose coronado" → José Coronado's series. `name` is
    /// the person atlas found in the words, or the words the facet left over.
    /// Resolves the person (only when they're the TOP multi-search hit, so a theme leftover like "about a heist"
    /// falls through), then returns their COMPLETE filmography filtered to the facet's media type and
    /// popularity-ranked. nil when the words aren't a person → the caller keeps the semantic-theme path.
    private func facetPersonHits(name words: String?, mediaType: MediaType?) async -> [SearchItem]? {
        guard let words, !words.isEmpty,
              case .person(let person)? = (try? await client.searchMulti(query: words))?.items.first
        else { return nil }
        // Guard against a THEME leftover whose top multi-hit merely happens to be a person: require the name to
        // actually match the leftover, so "spanish series about a heist" isn't hijacked into an actor's films.
        let leftover = words.lowercased(), name = person.name.lowercased()
        guard name.contains(leftover) || leftover.contains(name) else { return nil }
        // notableFilms (not raw combined_credits): drops "Self"/guest cameos + producer credits — only titles
        // the person is actually in — popularity-ranked, and uncapped so it's their whole relevant body of work.
        guard let films = try? await client.notableFilms(person.id) else { return nil }
        let hits = films
            .filter { mediaType == nil || $0.mediaType == mediaType }
            .map(SearchItem.media)
        return hits.isEmpty ? nil : hits
    }

    /// TMDB /search/multi with the singular↔plural last-word expansion.
    func tmdbHits(_ normalized: String, year: Int?) async throws -> [SearchItem] {
        try await TMDBTitleSearch(client: client).hits(normalized, year: year)
    }

    /// One title's card fields (localized title, poster, year) and collection id: the session cache's, or one
    /// plain detail request (no certifications or watch providers appended) whose answer is then cached. nil when
    /// the request failed.
    func hydrationEntry(_ id: MediaIdentifier) async -> TitleHydrationCache.Entry? {
        if let cached = await hydrationCache.cached(id) { return cached }
        guard let card = try? await client.card(id) else { return nil }
        await hydrationCache.store(card.item, collectionID: card.collectionID, for: id)
        return TitleHydrationCache.Entry(item: card.item, collectionID: card.collectionID)
    }
}

/// In-session cache of hydrated hits (`MediaIdentifier` → `MediaItem` with poster/title/year). A hit that names
/// only a title (atlas's cards, addon catalogs) is hydrated once via a per-id detail fetch; that response is
/// itself disk-cached, so this actor just avoids re-decoding within a session.
public actor TitleHydrationCache {
    /// A hydrated hit plus its TMDB collection id (movies only).
    public struct Entry: Sendable { public let item: MediaItem; public let collectionID: Int? }
    private var items: [MediaIdentifier: Entry] = [:]

    public init() {}

    func cached(_ id: MediaIdentifier) -> Entry? { items[id] }
    func store(_ item: MediaItem, collectionID: Int?, for id: MediaIdentifier) {
        items[id] = Entry(item: item, collectionID: collectionID)
    }
}

/// A small bounded LRU of fused search results, keyed by the raw query (PERF #4). Session-scoped and
/// intentionally tiny — it just short-circuits the common repeat/backspace query, not a correctness cache.
/// Entries are the UNFILTERED fused list; callers re-apply watched/hidden filtering on each paint.
public actor SearchResultsCache {
    private var store: [String: [SearchItem]] = [:]
    private var order: [String] = []       // LRU, most-recently-used last
    private let capacity: Int
    public init(capacity: Int = 40) { self.capacity = capacity }

    func get(_ query: String) -> [SearchItem]? {
        guard let hit = store[query] else { return nil }
        touch(query)
        return hit
    }

    func set(_ query: String, _ items: [SearchItem]) {
        if store[query] == nil, order.count >= capacity, let evict = order.first {
            order.removeFirst(); store[evict] = nil
        }
        store[query] = items
        touch(query)
    }

    private func touch(_ query: String) {
        if let i = order.firstIndex(of: query) { order.remove(at: i) }
        order.append(query)
    }
}
