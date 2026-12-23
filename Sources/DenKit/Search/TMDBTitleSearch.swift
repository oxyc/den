import Foundation

/// The TMDB-backed part of title search shared by every Apple surface.
///
/// UI state, focus, browse filters, and profile policy deliberately stay outside this type. Callers must choose
/// whether remote search is allowed before entering it; `TitleSearchService` provides that fail-closed boundary.
public struct TMDBTitleSearch: Sendable {
    public struct NormalizedQuery: Equatable, Sendable {
        public let text: String
        public let year: Int?

        public init(text: String, year: Int?) {
            self.text = text
            self.year = year
        }
    }

    private let client: TMDBClient

    public init(client: TMDBClient) {
        self.client = client
    }

    public func hits(_ normalized: String, year: Int?) async throws -> [SearchItem] {
        async let yearItems = yearScopedHits(normalized, year: year)
        async let primaryItems = client.searchMulti(query: normalized).items
        let primary = try await primaryItems
        var seen = Set<String>()
        var output: [SearchItem] = []
        for item in await yearItems + primary where seen.insert(item.id).inserted { output.append(item) }
        try Task.checkCancellation()
        if let variant = Self.pluralVariant(of: normalized),
           let extra = try? await client.searchMulti(query: variant).items {
            for item in extra where seen.insert(item.id).inserted { output.append(item) }
        }
        return output
    }

    public func expandingTopPerson(_ items: [SearchItem]) async -> [SearchItem] {
        guard case .person(let person)? = items.first,
              let films = try? await client.notableFilms(person.id), !films.isEmpty else { return items }
        var seen = Set<String>()
        return ([items[0]] + films.map(SearchItem.media) + Array(items.dropFirst()))
            .filter { seen.insert($0.id).inserted }
    }

    public func search(_ query: String) async throws -> [SearchItem] {
        let normalized = Self.normalize(query)
        guard normalized.text.count >= 2 else { return [] }
        let expanded = await expandingTopPerson(try await hits(normalized.text, year: normalized.year))
        return Self.promotingExactTitleMatches(expanded, query: normalized.text)
    }

    public static func normalize(_ query: String) -> NormalizedQuery {
        let composed = query.precomposedStringWithCanonicalMapping
        var year: Int?
        if let match = composed.firstMatch(of: /\((\d{4})\)\s*$/), let value = Int(match.output.1),
           (1900...2099).contains(value) {
            year = value
        }
        let text = composed
            .replacingOccurrences(of: #"\s*\(\d{4}\)\s*$"#, with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return NormalizedQuery(text: text, year: year)
    }

    public static func foldedTitle(_ value: String) -> String {
        var folded = value.folding(options: .diacriticInsensitive, locale: nil).lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for article in ["the ", "an ", "a "] where folded.hasPrefix(article) {
            folded = String(folded.dropFirst(article.count))
            break
        }
        return folded
    }

    public static func isExactTitle(_ item: SearchItem, query: String) -> Bool {
        guard case .media(let media) = item else { return false }
        return foldedTitle(media.title) == foldedTitle(query)
    }

    public static func promotingExactTitleMatches(_ items: [SearchItem], query: String) -> [SearchItem] {
        guard !foldedTitle(query).isEmpty else { return items }
        let exact = items.filter { isExactTitle($0, query: query) }
        guard !exact.isEmpty else { return items }
        let exactIDs = Set(exact.map(\.id))
        return exact + items.filter { !exactIDs.contains($0.id) }
    }

    private func yearScopedHits(_ query: String, year: Int?) async -> [SearchItem] {
        guard let year else { return [] }
        async let movies = try? client.searchMovies(query: query, year: year).items
        async let series = try? client.searchSeries(query: query, year: year).items
        let hits = (await movies ?? []).map(SearchItem.media) + (await series ?? []).map(SearchItem.media)
        var seen = Set<String>()
        return hits.filter { seen.insert($0.id).inserted }
    }

    private static func pluralVariant(of query: String) -> String? {
        var words = query.split(separator: " ").map(String.init)
        guard let last = words.last, last.count >= 4 else { return nil }
        words[words.count - 1] = last.hasSuffix("s") ? String(last.dropLast()) : last + "s"
        return words.joined(separator: " ")
    }
}

public enum TitleSearchScope: String, CaseIterable, Sendable {
    case all, movies, series

    public var mediaType: MediaType? {
        switch self {
        case .all: nil
        case .movies: .movie
        case .series: .tv
        }
    }
}

/// A fail-closed selector between raw TMDB and display metadata already present in one active library.
public struct TitleSearchService: Sendable {
    public enum Access: Sendable {
        case remote
        case syncedLibraryOnly([MediaItem])
    }

    private let remote: TMDBTitleSearch
    private let client: TMDBClient
    private let engine: TitleSearchEngine

    public init(client: TMDBClient) {
        self.client = client
        remote = TMDBTitleSearch(client: client)
        engine = TitleSearchEngine(client: client)
    }

    public init(engine: TitleSearchEngine) {
        self.engine = engine
        client = engine.client
        remote = TMDBTitleSearch(client: engine.client)
    }

    /// Results as the shared Apple search engine learns them. The final element is the settled result.
    public func results(_ query: String, scope: TitleSearchScope,
                        access: Access) -> AsyncThrowingStream<[MediaItem], any Error> {
        let normalized = TMDBTitleSearch.normalize(query).text
        guard normalized.count >= 2 else { return AsyncThrowingStream { $0.finish() } }
        switch access {
        case .syncedLibraryOnly(let synced):
            let items = scopedLibraryItems(synced, query: normalized, scope: scope)
            return AsyncThrowingStream { $0.yield(items); $0.finish() }
        case .remote:
            let snapshots = engine.snapshots(query)
            return AsyncThrowingStream { continuation in
                let relay = Task {
                    do {
                        for try await snapshot in snapshots {
                            continuation.yield(scoped(snapshot.items.compactMap { item in
                                guard case .media(let media) = item else { return nil }
                                return media
                            }, to: scope))
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in relay.cancel() }
            }
        }
    }

    public func search(_ query: String, scope: TitleSearchScope, access: Access) async throws -> [MediaItem] {
        let normalized = TMDBTitleSearch.normalize(query).text
        guard normalized.count >= 2 else { return [] }
        var items: [MediaItem] = []
        for try await snapshot in results(query, scope: scope, access: access) { items = snapshot }
        return items
    }

    private func scopedLibraryItems(_ synced: [MediaItem], query: String,
                                    scope: TitleSearchScope) -> [MediaItem] {
        let needle = TMDBTitleSearch.foldedTitle(query)
        let items = synced
            .filter { TMDBTitleSearch.foldedTitle($0.title).contains(needle) }
            .sorted { lhs, rhs in
                let left = TMDBTitleSearch.foldedTitle(lhs.title)
                let right = TMDBTitleSearch.foldedTitle(rhs.title)
                let leftRank = left == needle ? 0 : (left.hasPrefix(needle) ? 1 : 2)
                let rightRank = right == needle ? 0 : (right.hasPrefix(needle) ? 1 : 2)
                if leftRank != rightRank { return leftRank < rightRank }
                let titleOrder = lhs.title.localizedStandardCompare(rhs.title)
                if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
                if lhs.mediaType != rhs.mediaType { return lhs.mediaType.rawValue < rhs.mediaType.rawValue }
                return lhs.tmdbID.rawValue < rhs.tmdbID.rawValue
            }
        return scoped(items, to: scope)
    }

    private func scoped(_ items: [MediaItem], to scope: TitleSearchScope) -> [MediaItem] {
        var seen = Set<MediaIdentifier>()
        return items.filter { item in
            (scope.mediaType == nil || item.mediaType == scope.mediaType) && seen.insert(item.identifier).inserted
        }
    }

    /// Full multi-search used by the native discovery surfaces. When Atlas is available this mirrors the web
    /// contract: Atlas supplies fuzzy title, semantic and facet answers; TMDB supplies people, year-qualified
    /// matches, plural variants and drawable metadata. Callers that cannot expose people can keep using
    /// `search(_:scope:access:)` above.
    public func searchItems(_ query: String, scope: TitleSearchScope, access: Access,
                            atlas: AtlasIndex?) async throws -> [SearchItem] {
        switch access {
        case .syncedLibraryOnly:
            return try await search(query, scope: scope, access: access).map(SearchItem.media)
        case .remote:
            break
        }

        let normalized = TMDBTitleSearch.normalize(query)
        guard normalized.text.count >= 2 else { return [] }
        guard let atlas else {
            return scoped(try await remote.search(query), to: scope)
        }

        let answer = await atlas.queryAnswer(normalized.text)
        let atlasNamed = !(answer?.people.isEmpty ?? true)
            || (answer?.cards.contains {
                TMDBTitleSearch.foldedTitle($0.title) == TMDBTitleSearch.foldedTitle(normalized.text)
            } ?? false)
        // Web asks TMDB to identify an otherwise-semantic answer by name, but skips that request when Atlas
        // already named a title or person. This is both the ranking contract and Search's fast path.
        let tmdbItems = atlasNamed ? [] : ((try? await remote.search(query)) ?? [])

        if case .facet(let reading) = SearchLane.route(query, answer: answer) {
            let facetIDs = SearchLane.facetTitles(await atlas.facets(query), answer: answer)
            if !facetIDs.isEmpty {
                let facetItems = await hydrate(facetIDs, limit: AtlasIndex.facetLaneDepth).map(SearchItem.media)
                let personItems = matchingPersonItems(tmdbItems, words: reading.person ?? reading.leftover,
                                                      mediaType: reading.mediaType)
                return scoped(deduplicating(personItems.isEmpty ? facetItems : personItems), to: scope)
            }
        }

        // `/index/query` is the web's ranked answer. Keep an exact title or named person from TMDB in front,
        // because TMDB is also how a result gets a navigable person id and complete filmography.
        let atlasItems = (answer?.cards ?? []).map(SearchItem.media)
        let atlasPeople = await drawablePeople(answer?.people ?? [])
        let namedPerson = matchingPersonItems(tmdbItems, words: normalized.text, mediaType: nil)
        let exactTMDB = tmdbItems.filter { TMDBTitleSearch.isExactTitle($0, query: normalized.text) }
        let primary: [SearchItem]
        if !atlasPeople.isEmpty {
            primary = atlasPeople + atlasItems
        } else if !namedPerson.isEmpty {
            primary = namedPerson + atlasItems
        } else if !exactTMDB.isEmpty {
            primary = exactTMDB + atlasItems + tmdbItems
        } else if !atlasItems.isEmpty {
            primary = atlasItems + tmdbItems
        } else {
            let titleItems = await hydrate(await atlas.titleSearch(normalized.text), limit: 16)
                .map(SearchItem.media)
            primary = titleItems + tmdbItems
        }

        var fused = deduplicating(primary)
        if let anchor = fused.compactMap({ item -> MediaItem? in
            guard TMDBTitleSearch.isExactTitle(item, query: normalized.text), case .media(let media) = item
            else { return nil }
            return media
        }).first,
           let neighbours = try? await atlas.similar(to: anchor.identifier, limit: 12).titles {
            fused = deduplicating([.media(anchor)] + neighbours.map(SearchItem.media) + fused)
        }
        return scoped(fused, to: scope)
    }

    private func hydrate(_ identifiers: [MediaIdentifier], limit: Int) async -> [MediaItem] {
        await withTaskGroup(of: (Int, MediaItem?).self) { group in
            for (offset, identifier) in identifiers.prefix(limit).enumerated() {
                group.addTask { (offset, try? await self.remoteItem(identifier)) }
            }
            var items: [(Int, MediaItem)] = []
            for await (offset, item) in group { if let item { items.append((offset, item)) } }
            return items.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func remoteItem(_ identifier: MediaIdentifier) async throws -> MediaItem {
        try await client.item(identifier)
    }

    private func drawablePeople(_ people: [Person]) async -> [SearchItem] {
        await withTaskGroup(of: (Int, Person).self) { group in
            for (offset, person) in people.enumerated() {
                group.addTask {
                    let detailed = (try? await self.client.person(person.id)) ?? person
                    return (offset, detailed)
                }
            }
            var found: [(Int, Person)] = []
            for await person in group { found.append(person) }
            return found.sorted { $0.0 < $1.0 }.map { .person($0.1) }
        }
    }

    private func matchingPersonItems(_ items: [SearchItem], words: String?, mediaType: MediaType?) -> [SearchItem] {
        guard let words, !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              case .person(let person)? = items.first else { return [] }
        let needle = TMDBTitleSearch.foldedTitle(words)
        let name = TMDBTitleSearch.foldedTitle(person.name)
        guard name.contains(needle) || needle.contains(name) else { return [] }
        return items.filter {
            if case .media(let item) = $0 { return mediaType == nil || item.mediaType == mediaType }
            return true
        }
    }

    private func scoped(_ items: [SearchItem], to scope: TitleSearchScope) -> [SearchItem] {
        deduplicating(items.filter { item in
            switch item {
            case .person: return scope == .all
            case .media(let media): return scope.mediaType == nil || media.mediaType == scope.mediaType
            }
        })
    }

    private func deduplicating(_ items: [SearchItem]) -> [SearchItem] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }
}
