import Foundation

/// One reviewed row of a Kid profile's Home, as den-atlas keeps it (`GET /index/kids-home.json`). atlas names the row
/// and where its titles come from; the titles are then asked over atlas's ordinary routes, which apply the active
/// profile's policy before they page. Den Web draws the same rows by the same rules (den-edge `web/src/lib/kidsHome.ts`).
public struct KidsHomeRow: Sendable, Equatable, Identifiable {
    public enum Source: Sendable, Equatable {
        /// A semantic query, of which only the hits scoring at least `minimumScore` belong to the row.
        case query(String, minimumScore: Double)
        case franchise(MediaIdentifier)
        /// A filter selection over one type, or over films and series together (nil).
        case filter(MediaType?, [AtlasFilterItem])
    }

    public let id: String
    public let title: String
    public let heading: ShelfHeading?
    /// Rows of one group are spread a little when a library's taste orders the page.
    public let group: String
    public let source: Source
    /// The titles whose viewers this row is for: a franchise's own seed, else the ones atlas names.
    let affinity: Set<MediaIdentifier>
}

extension KidsHomeRow: Decodable {
    private enum Keys: String, CodingKey { case id, title, heading, group, source }
    private enum SourceKeys: String, CodingKey {
        case kind, query, minimumScore = "minimum_score", type, id, selection, affinity
    }

    public init(from decoder: any Decoder) throws {
        let row = try decoder.container(keyedBy: Keys.self)
        id = try row.decode(String.self, forKey: .id)
        title = try row.decode(String.self, forKey: .title)
        group = try row.decode(String.self, forKey: .group)
        heading = try? row.decode(ShelfHeading.self, forKey: .heading)
        let origin = try row.nestedContainer(keyedBy: SourceKeys.self, forKey: .source)
        source = try Self.source(origin)
        let named = try origin.decodeIfPresent([AddonClient.Wire.TitleRef].self, forKey: .affinity)
        if case .franchise(let seed) = source { affinity = [seed] } else {
            affinity = Set((named ?? []).compactMap(\.identifier))
        }
        let blank = id.isEmpty || group.isEmpty || title.allSatisfy(\.isWhitespace)
        // A named list that is empty, too long or holds a title this app can't read says the row is not understood.
        let unread = named.map { refs in
            refs.isEmpty || refs.count > 32 || refs.contains { $0.id <= 0 || $0.identifier == nil }
        } ?? false
        if blank || unread { throw Self.unreadable(row.codingPath) }
    }

    private static func source(_ origin: KeyedDecodingContainer<SourceKeys>) throws -> Source {
        let type = try origin.decodeIfPresent(String.self, forKey: .type)
        switch try origin.decode(String.self, forKey: .kind) {
        case "query":
            let text = try origin.decode(String.self, forKey: .query)
            let floor = try origin.decode(Double.self, forKey: .minimumScore)
            guard !text.allSatisfy(\.isWhitespace), floor >= 0 else { break }
            return .query(text, minimumScore: floor)
        case "franchise":
            let id = try origin.decode(Int.self, forKey: .id)
            guard id > 0, let type = mediaType(type) else { break }
            return .franchise(MediaIdentifier(id, type))
        case "filter":
            let items = try origin.decode([String].self, forKey: .selection).map(item)
            guard !items.isEmpty, !items.contains(nil), type == "all" || mediaType(type) != nil else { break }
            return .filter(mediaType(type), items.compactMap(\.self))
        default: break
        }
        throw unreadable(origin.codingPath)
    }

    private static func mediaType(_ type: String?) -> MediaType? {
        switch type {
        case "movie": .movie
        case "series": .tv
        default: nil
        }
    }

    private static func item(_ selection: String) -> AtlasFilterItem? {
        guard let colon = selection.firstIndex(of: ":") else { return nil }
        return AtlasFilterItem(String(selection[..<colon]), String(selection[selection.index(after: colon)...]))
    }

    private static func unreadable(_ path: [any CodingKey]) -> DecodingError {
        .dataCorrupted(.init(codingPath: path, debugDescription: "not a Kid Home row this app can read"))
    }
}

// MARK: Order

extension KidsHomeRow {
    /// `rows` with the ones this library's recent titles speak for first, and atlas's own order where it says nothing.
    /// Every row stays on the page. The weights, the half-life and the spread between rows of one group are Den Web's
    /// (`rankHomeRows` in den-edge `web/src/lib/homeRowRanking.ts`), so both clients draw one page.
    public static func ranked(_ rows: [KidsHomeRow], for records: [LibraryRecord], now: Date = Date()) -> [KidsHomeRow] {
        let taste = taste(records)
        let scores = rows.map { row in
            taste.reduce(0.0) { total, entry in
                let age = max(0, now.timeIntervalSince(entry.at)) / 86_400
                return total + row.match(entry.record) * entry.weight * pow(2, -age / 120)
            }
        }
        guard scores.contains(where: { $0 != 0 }) else { return rows }
        let spread = max(1, scores.map(abs).max() ?? 1) * 0.08
        var left = Array(zip(rows, scores))
        var ranked: [KidsHomeRow] = []
        var drawn: [String: Int] = [:]
        while !left.isEmpty {
            let utility = left.map { $0.1 - Double(drawn[$0.0.group, default: 0]) * spread }
            // `left` keeps atlas's order, so the first of equals is the one atlas put first.
            let best = utility.indices.dropFirst().reduce(0) { utility[$1] > utility[$0] ? $1 : $0 }
            let row = left.remove(at: best).0
            ranked.append(row)
            drawn[row.group, default: 0] += 1
        }
        return ranked
    }

    private struct Taste {
        let record: LibraryRecord
        let weight: Double
        let at: Date
    }

    /// The library's 64 most recently touched titles that say anything about taste, of which the first 24 named ones
    /// order the page.
    private static func taste(_ records: [LibraryRecord]) -> [Taste] {
        var taste: [Taste] = records.compactMap { record in
            let weight = BillboardTaste.weight(status: record.status.value, reaction: record.reaction.value)
            guard weight != 0 else { return nil }
            return Taste(record: record, weight: weight, at: max(record.progress.at, record.addedAt))
        }
        taste.sort { a, b in
            a.at == b.at ? key(a.record) < key(b.record) : a.at > b.at
        }
        let recent = taste.prefix(64).filter { !$0.record.title.isEmpty }
        return Array(recent.prefix(24))
    }

    private static func key(_ record: LibraryRecord) -> String {
        "\(record.id.mediaType.rawValue):\(record.id.id.rawValue)"
    }

    /// How much a title is this row's kind: one it names, then one of its genres, then one of its decades.
    private func match(_ record: LibraryRecord) -> Double {
        var match = affinity.contains(record.id) ? 12.0 : 0
        if !selected("genre").isDisjoint(with: record.genreIDs) { match += 2.5 }
        if let year = record.year, selected("decade").contains(year / 10 * 10) { match += 1.75 }
        return match
    }

    private func selected(_ kind: String) -> Set<Int> {
        guard case .filter(_, let items) = source else { return [] }
        return Set(items.filter { $0.kind == kind }.flatMap { $0.id.split(separator: "|") }.compactMap { Int($0) })
    }
}

// MARK: Titles

extension KidsHomeRow {
    /// This row's titles a page at a time, from atlas and nothing else. A row this atlas cannot answer as asked (no
    /// such route, or a filter kind it does not know) is empty, so it is not drawn; any other failure throws.
    public func pages(from atlas: AtlasIndex) -> @Sendable (Int) async throws -> [MediaItem] {
        let read: @Sendable (Int) async throws -> [MediaItem]
        switch source {
        case .query(let text, let floor):
            read = { try await atlas.scoredQuery(text, minimumScore: floor, page: $0) }
        case .franchise(let seed):
            read = { page in
                let members = try await atlas.franchiseThrowing(for: seed)?.members ?? []
                return Array(members.dropFirst((page - 1) * AtlasFilter.pageSize).prefix(AtlasFilter.pageSize))
            }
        case .filter(let type, let items):
            let feed = AtlasFilterFeed(mediaType: type, items: items, atlas: atlas)
            read = { try await feed.page($0) }
        }
        return { [id] page in
            do {
                return try await read(page)
            } catch is CancellationError {
                throw CancellationError()
            } catch AddonError.http(404), AtlasFilterFeedError.atlas(.http(404)),
                    AtlasFilterFeedError.selectionUnsupported {
                DenLog.shared.notice(.addon, "atlas can't answer the kids row \(id); it is left out")
                return []
            } catch {
                DenLog.shared.warning(.addon, "kids row \(id) failed: \(DenLog.errorClass(error))")
                throw AtlasPresentationError.unavailable
            }
        }
    }

    /// The billboard over these rows: the first page of the four leading ones, each title once, without what the
    /// library already holds. Throws only when none of the four could be read.
    public static func billboard(_ rows: [KidsHomeRow], atlas: AtlasIndex,
                                 owned: Set<MediaIdentifier>) async throws -> [MediaItem] {
        let loads = rows.prefix(4).map { row in Task { try await row.pages(from: atlas)(1) } }
        var pages: [[MediaItem]] = []
        for load in loads { if let page = try? await load.value { pages.append(page) } }
        if pages.isEmpty, !loads.isEmpty { throw AtlasPresentationError.unavailable }
        var seen = owned
        return pages.joined().filter { seen.insert($0.identifier).inserted }
    }
}

extension AtlasIndex {
    /// The reviewed rows of a Kid profile's Home, in atlas's order; none where atlas has no such list (404). Every
    /// other failure throws, so the page can say so.
    public func kidsHome() async throws -> [KidsHomeRow] {
        do {
            return try await client.kidsHome()
        } catch AddonError.http(404) {
            DenLog.shared.notice(.addon, "atlas has no kids home")
            return []
        }
    }

    /// One page of a semantic query, without the hits scoring under `minimumScore`.
    func scoredQuery(_ text: String, minimumScore: Double, page: Int) async throws -> [MediaItem] {
        let hits = try await client.scoredQuery(text, skip: (page - 1) * Self.scoredPageSize, limit: Self.scoredPageSize)
        return await drawable(hits.filter { $0.score >= minimumScore }.map(\.item))
    }

    private static let scoredPageSize = 40
}

extension AddonClient {
    /// den-atlas `GET /index/kids-home.json` — the reviewed rows, each once, without the ones this app cannot read.
    func kidsHome() async throws -> [KidsHomeRow] {
        let answer = try decode(Wire.KidsHomeResponse.self, try await indexAnswer("index/kids-home.json", []))
        var seen: Set<String> = []
        return answer.rows.compactMap(\.value).filter { seen.insert($0.id).inserted }
    }

    /// den-atlas `GET /index/query.json?q=…` with each hit's score, for a caller that keeps only the good ones.
    func scoredQuery(_ text: String, skip: Int, limit: Int) async throws -> [(item: MediaItem, score: Double)] {
        let data = try await indexAnswer("index/query.json", [
            URLQueryItem(name: "q", value: text), URLQueryItem(name: "skip", value: String(skip)),
            URLQueryItem(name: "limit", value: String(limit)),
        ])
        return try decode(Wire.ScoredQueryResponse.self, data).hits.compactMap { hit in
            guard let score = hit.score, let item = Self.item(from: hit.card) else { return nil }
            return (item, score)
        }
    }

    private func indexAnswer(_ path: String, _ query: [URLQueryItem]) async throws -> Data {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        let items = withPolicy(query)
        if !items.isEmpty { components?.queryItems = items }
        guard let url = components?.url else { throw AddonError.invalidManifest }
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await send(request, maxBytes: 1024 * 1024).0
    }
}

extension AddonClient.Wire {
    struct KidsHomeResponse: Decodable {
        let rows: [TMDBWire.Lossy<KidsHomeRow>]
    }
    struct ScoredQueryResponse: Decodable {
        let hits: [ScoredCard]
    }
    /// A `query.json` hit with atlas's score for it.
    struct ScoredCard: Decodable {
        let card: RowCard
        let score: Double?
        private enum Keys: String, CodingKey { case score }
        init(from decoder: any Decoder) throws {
            card = try RowCard(from: decoder)
            score = try decoder.container(keyedBy: Keys.self).decodeIfPresent(Double.self, forKey: .score)
        }
    }
}
