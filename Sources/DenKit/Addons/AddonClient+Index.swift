import Foundation

/// The corpus questions — everything den-atlas answers about the dataset it built, rather than about one
/// title's streams or metadata.
///
/// Split from `AddonClient` because these are a different conversation with a different kind of addon: a
/// stream addon answers none of them, and an addon that does not declare `queries` 404s every one. They share
/// the client's transport, its https/LAN guard and its byte caps, so they live in an extension rather than a
/// type of their own.
/// The label vocabularies a dataset addon serves, with the taxonomy version that produced them. Named
/// rather than a tuple because the version travels with the words — a row built from one taxonomy's
/// vocabulary cannot be filled by a service that has since published another.
public struct AddonTaxonomy: Sendable, Equatable {
    public let subgenres: [String]
    public let moods: [String]
    public let version: String?
    public init(subgenres: [String], moods: [String], version: String? = nil) {
        self.subgenres = subgenres
        self.moods = moods
        self.version = version
    }
}

/// One page of `/index/filter/{type}/titles.json`. `ignored` names the selected kinds atlas left out of the answer
/// (unknown to it); `kindsUnavailable` the ones it should answer and cannot right now. Either means the titles are
/// not the selection's. `order` fingerprints the ordering the page is a slice of.
public struct AtlasFilterPage: Sendable {
    public let titles: [MediaItem]
    public let total: Int
    public let order: String?
    public let ignored: [String]
    public let kindsUnavailable: [String]
}

/// One of den-atlas's hand-kept iconic studios (den-dataset `data/iconic-studios.json`), named as atlas names it.
/// `id` is the studio's own Wikidata id, the one `studio:<id>` selects on; it covers every Wikidata item the
/// studio is credited under (Toho Animation is Toho's), which is why it is not matched against TMDB's company names.
public struct AtlasStudio: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// Another version of a title's story from atlas (den-atlas#112): an adaptation of the same source work, or a
/// remake. Never a member of the title's curated franchise, which has a row of its own.
public struct AtlasVersion: Sendable, Equatable {
    public enum Kind: String, Sendable {
        /// Adapts the same book, play, … as the title.
        case source
        /// A remake, linked through a film or series.
        case remake
    }
    public let item: MediaItem
    public let kind: Kind
    /// Its curated franchise's row label from atlas ("Wallander (Sweden)"); `nil` for a version in none.
    public let label: String?
    public init(item: MediaItem, kind: Kind, label: String? = nil) {
        self.item = item
        self.kind = kind
        self.label = label
    }

    /// What its card says beside the year: the franchise's label, else "Remake" for a remake, else nothing.
    public var note: VersionNote? {
        label.map(VersionNote.franchise) ?? (kind == .remake ? .remake : nil)
    }
}

/// The note under an Other Versions card. A franchise label is addon copy and is shown verbatim; "Remake" is
/// authored copy each client localizes.
public enum VersionNote: Sendable, Hashable {
    case remake
    case franchise(String)
}

/// One curated primary-franchise row from atlas. Members are already ordered for this seed: its era first,
/// newest first within it, then the other eras. An optional umbrella is title metadata only and never
/// changes this row or More Like This admission.
public struct AtlasFranchise: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let members: [MediaItem]
    public init(id: String, name: String, members: [MediaItem]) {
        self.id = id
        self.name = name
        self.members = members
    }
}

/// One page of a title's atlas fan picks. `nextSkip` counts the server's typed ids, including any title for
/// which the published corpus has no drawable card, so paging never repeats or skips an answer.
public struct AtlasSuggestionPage: Sendable, Equatable {
    public let titles: [MediaItem]
    public let nextSkip: Int
    public let total: Int
    public init(titles: [MediaItem], nextSkip: Int, total: Int) {
        self.titles = titles
        self.nextSkip = nextSkip
        self.total = total
    }
}

extension AddonClient {
    /// den-atlas's POST contract (`MAX_SEEDS` / `MAX_TITLES`).
    public static let maxSuggestionSeeds = 8
    public static let maxSuggestionTitles = 500

    /// An atlas GET address with the active profile's policy on it.
    func policyURL(_ path: String, audience: Bool = true) throws -> URL {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        let items = withPolicy([], audience: audience)
        if !items.isEmpty { components?.queryItems = items }
        guard let url = components?.url else { throw AddonError.invalidManifest }
        return url
    }

    /// den-atlas `GET /index/franchise/{movie|series}/{id}.json` — the curated primary franchise, if any,
    /// with mixed film/TV members in the order this seed's row should display.
    public func franchise(_ identifier: MediaIdentifier) async throws -> AtlasFranchise? {
        let segment = identifier.mediaType == .tv ? "series" : "movie"
        let url = try policyURL("index/franchise/\(segment)/\(identifier.id.rawValue).json")
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await send(request, maxBytes: 1024 * 1024)
        let answer = try decode(Wire.FranchiseResponse.self, data)
        guard let franchise = answer.franchise else { return nil }
        return AtlasFranchise(id: franchise.id, name: franchise.name,
                              members: answer.members.compactMap(Self.item(from:)))
    }

    /// den-atlas `GET /index/studios/{movie|series}/{id}.json` — the title's iconic studios, in credit order.
    public func titleStudios(_ identifier: MediaIdentifier) async throws -> [AtlasStudio] {
        let segment = identifier.mediaType == .tv ? "series" : "movie"
        let url = baseURL.appendingPathComponent("index/studios/\(segment)/\(identifier.id.rawValue).json")
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await send(request, maxBytes: 64 * 1024)
        return try decode(Wire.StudiosResponse.self, data).studios.compactMap { studio in
            AtlasFilter.qid(studio.id).map { AtlasStudio(id: $0, name: studio.name) }
        }
    }

    /// den-atlas `GET /index/versions/{movie|series}/{id}.json` (0.76.0+) — the title's other versions as cards, in
    /// release order then most popular, films and series together; a version in a franchise comes with the rest of
    /// it, each labelled. A card without a title is left out, as in a row; a kind this app does not know reads as
    /// `source`, the quieter of the two.
    public func titleVersions(_ identifier: MediaIdentifier) async throws -> [AtlasVersion] {
        let segment = identifier.mediaType == .tv ? "series" : "movie"
        let url = try policyURL("index/versions/\(segment)/\(identifier.id.rawValue).json")
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await send(request, maxBytes: 1024 * 1024)
        return try decode(Wire.VersionsResponse.self, data).versions.compactMap { version in
            Self.item(from: version.card).map {
                AtlasVersion(item: $0, kind: version.kind.flatMap(AtlasVersion.Kind.init(rawValue:)) ?? .source,
                             label: version.label)
            }
        }
    }

    /// den-atlas `GET /index/similar/{movie|series}/{id}.json` — the More Like This row, best first.
    ///
    /// Asked of the server rather than worked out on device because the server has what the device does
    /// not: the facts file, and the per-title narrative facets, taxonomy nouls and critique axes the row is
    /// ranked on. The on-device version can only read the premise index's nearest forty, so a plot
    /// neighbour can never enter its row — on The Wire that discards Homicide: Life on the Street, the show
    /// it was adapted from, which the plot index ranks tenth.
    ///
    /// `skip`/`limit` because the row is scrolled: it runs to 200 and `total` says whether to keep asking.
    ///
    /// The row is films and series together (`mixed`), as Den Web shows it. An atlas from before 0.60.0 sends
    /// only `ids`, the seed's own type, and that is read instead.
    public func similar(
        _ identifier: MediaIdentifier, skip: Int = 0, limit: Int = 20
    ) async throws -> (ids: [MediaIdentifier], total: Int) {
        let segment = identifier.mediaType == .tv ? "series" : "movie"
        var components = URLComponents(
            url: baseURL.appendingPathComponent("index/similar/\(segment)/\(identifier.id.rawValue).json"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = withPolicy([
            URLQueryItem(name: "skip", value: String(skip)),
            URLQueryItem(name: "limit", value: String(limit)),
        ])
        guard let url = components?.url else { throw AddonError.invalidManifest }
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await send(request, maxBytes: 256 * 1024)
        let answer = try decode(Wire.SimilarResponse.self, data)
        if let mixed = answer.mixed {
            let ids = mixed.compactMap(\.identifier)
            return (ids, answer.mixedTotal ?? ids.count)
        }
        let ids = answer.ids.map { MediaIdentifier($0, identifier.mediaType) }
        return (ids, answer.total ?? ids.count)
    }

    /// den-atlas `GET /index/suggest/{movie|series}/{id}.json` — one title's paged fan picks as cards.
    public func suggestions(
        for identifier: MediaIdentifier, skip: Int = 0, limit: Int = 20
    ) async throws -> AtlasSuggestionPage {
        guard skip >= 0, limit > 0, limit <= Self.maxSuggestionTitles else { throw AddonError.http(400) }
        let segment = identifier.mediaType == .tv ? "series" : "movie"
        var components = URLComponents(
            url: baseURL.appendingPathComponent("index/suggest/\(segment)/\(identifier.id.rawValue).json"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = withPolicy([
            URLQueryItem(name: "skip", value: String(skip)),
            URLQueryItem(name: "limit", value: String(limit)),
        ])
        guard let url = components?.url else { throw AddonError.invalidManifest }
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await send(request, maxBytes: 1024 * 1024)
        let answer = try decode(Wire.SuggestResponse.self, data)
        return AtlasSuggestionPage(titles: answer.titles.compactMap(Self.item(from:)),
                                   nextSkip: skip + answer.mixed.count, total: answer.total)
    }

    /// den-atlas `POST /index/suggest.json` — fan picks pooled over several library seeds.
    public func pooledSuggestions(
        seeds: [MediaIdentifier], excluding: Set<MediaIdentifier> = [], limit: Int = 20
    ) async throws -> [MediaIdentifier] {
        guard !seeds.isEmpty else { return [] }
        guard seeds.count <= Self.maxSuggestionSeeds, excluding.count <= Self.maxSuggestionTitles,
              limit > 0, limit <= Self.maxSuggestionTitles else { throw AddonError.http(400) }
        // `POST /index/suggest.json` takes no policy: atlas would answer ids nobody has checked. A restricted
        // profile is answered by the per-title `GET /index/suggest/{type}/{id}`, which filters before it pages.
        if policy.isRestricted { return try await policyPooledSuggestions(seeds, excluding: excluding, limit: limit) }
        let url = baseURL.appendingPathComponent("index/suggest.json")
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "seeds": seeds.map(Self.titleRef),
            "exclude": excluding.map(Self.titleRef),
            "limit": limit,
        ])
        let (data, _) = try await send(request, maxBytes: 1024 * 1024)
        return try decode(Wire.PooledSuggestResponse.self, data).pooledMixed.compactMap(\.identifier)
    }

    /// Fan picks for several seeds under the active policy: each seed's policy-filtered row, pooled in seed order one
    /// layer at a time (every seed's best, then every seed's next), without the seeds, the excluded or repeats.
    private func policyPooledSuggestions(_ seeds: [MediaIdentifier], excluding: Set<MediaIdentifier>,
                                         limit: Int) async throws -> [MediaIdentifier] {
        let rows = try await withThrowingTaskGroup(of: (Int, [MediaIdentifier]).self) { group in
            for (index, seed) in seeds.enumerated() {
                group.addTask {
                    let page = try await self.suggestions(for: seed, skip: 0, limit: limit)
                    return (index, page.titles.map(\.identifier))
                }
            }
            var rows = Array(repeating: [MediaIdentifier](), count: seeds.count)
            for try await (index, ids) in group { rows[index] = ids }
            return rows
        }
        var seen = excluding.union(seeds)
        var pooled: [MediaIdentifier] = []
        for depth in 0..<(rows.map(\.count).max() ?? 0) {
            for row in rows where depth < row.count && seen.insert(row[depth]).inserted {
                pooled.append(row[depth])
                if pooled.count == limit { return pooled }
            }
        }
        return pooled
    }

    /// den-atlas `GET /index/taxonomy.json` — the subgenre and mood vocabularies the browse rows are built
    /// from, in the service's own order.
    ///
    /// Asked of the server rather than read off a synced index for the reason every other index call is: the
    /// vocabulary belongs to the corpus that assigned it, and a device holding last month's copy offers rows
    /// the server cannot fill.
    public func taxonomy() async throws -> AddonTaxonomy {
        let url = baseURL.appendingPathComponent("index/taxonomy.json")
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await send(request, maxBytes: 256 * 1024)
        let answer = try decode(Wire.TaxonomyResponse.self, data)
        return AddonTaxonomy(subgenres: answer.subgenres, moods: answer.moods,
                             version: answer.taxonomyVersion)
    }

    /// den-atlas `GET /index/row/{movie|series}.json?<axis>=<value>…` — a browse row as drawable cards.
    ///
    /// One endpoint for every row the corpus can answer: `subgenre=` and `mood=` from the labels, and the
    /// plot facets (`ending=`, `tone=`, `chronology=`, …), combining. It returns the card itself — title,
    /// poster, year, genre ids, primary genre, IMDb id — so a row draws with no second fetch, which is what
    /// the on-device poster sidecar existed to avoid.
    ///
    /// `skip`/`limit` because a row is scrolled; `total` says whether to keep asking.
    public func indexRow(
        _ mediaType: MediaType, constraints: [(String, String)], skip: Int = 0, limit: Int = 24
    ) async throws -> (titles: [MediaItem], total: Int) {
        let segment = mediaType == .tv ? "series" : "movie"
        var components = URLComponents(
            url: baseURL.appendingPathComponent("index/row/\(segment).json"), resolvingAgainstBaseURL: false)
        components?.queryItems = withPolicy(constraints.map { URLQueryItem(name: $0.0, value: $0.1) }
            + [URLQueryItem(name: "skip", value: String(skip)),
               URLQueryItem(name: "limit", value: String(limit))])
        guard let url = components?.url else { throw AddonError.invalidManifest }
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await send(request, maxBytes: 1024 * 1024)
        let answer = try decode(Wire.RowResponse.self, data)
        let titles = answer.titles.compactMap(Self.item(from:))
        return (titles, answer.total ?? titles.count)
    }

    /// den-atlas `GET /index/filter/{movie|series}/titles.json?sel=…` — the titles carrying a selection, most
    /// voted first, as the same cards `/index/row` returns.
    ///
    /// The address is built canonically (`AtlasFilter.titlesQuery`), since it is atlas's cache key. A selection
    /// atlas would refuse is refused here as the 400 it would be, without the round trip. A nil `mediaType` asks
    /// for films and series together (`/index/filter/all/…`).
    public func filterTitles(
        _ mediaType: MediaType?, items: [AtlasFilterItem], skip: Int = 0, limit: Int = AtlasFilter.pageSize
    ) async throws -> AtlasFilterPage {
        let segment = mediaType.map { $0 == .tv ? "series" : "movie" } ?? "all"
        guard let query = AtlasFilter.titlesQuery(items: items, skip: skip, limit: limit) else {
            throw AddonError.http(400)
        }
        var components = URLComponents(
            url: baseURL.appendingPathComponent("index/filter/\(segment)/titles.json"), resolvingAgainstBaseURL: false)
        // The selection is atlas's canonical cache key; the policy rides after it, as its own parameters.
        let policyQuery = policy.queryItems.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        let full = [query, policyQuery].filter { !$0.isEmpty }.joined(separator: "&")
        components?.percentEncodedQuery = full.isEmpty ? nil : full
        guard let url = components?.url else { throw AddonError.invalidManifest }
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await send(request, maxBytes: 1024 * 1024)
        let answer = try decode(Wire.FilterTitlesResponse.self, data)
        let titles = answer.titles.compactMap(Self.item(from:))
        return AtlasFilterPage(titles: titles, total: answer.total ?? titles.count, order: answer.order,
                               ignored: answer.ignored ?? [], kindsUnavailable: answer.kindsUnavailable ?? [])
    }

    /// A row card as the item every poster view already draws. `nil` for a type this app has no media type
    /// for, rather than guessing one — a row of the wrong type navigates to a detail screen that 404s.
    ///
    /// The year arrives as a year, not a date, so it becomes `Date.gregorianYearStart`: `MediaItem.year`
    /// reads the gregorian year back out, which is all a poster badge shows. `voteAverage` and `popularity`
    /// are 0 because the row carries neither — the rating badge is drawn from the TMDB hydration a detail
    /// screen does anyway, and the row's own order already encodes "most voted".
    static func item(from card: Wire.RowCard) -> MediaItem? {
        guard let title = card.title else { return nil }
        let mediaType: MediaType
        switch card.type {
        case "movie": mediaType = .movie
        case "series", "tv": mediaType = .tv
        default: return nil
        }
        let released = card.year.flatMap(Date.gregorianYearStart)
        return MediaItem(
            identifier: MediaIdentifier(id: TMDBID(card.id), mediaType: mediaType),
            title: title,
            overview: "",
            posterPath: card.posterPath,
            backdropPath: nil,
            voteAverage: 0,
            releaseDate: released,
            genreIDs: card.genreIds ?? [],
            originalLanguage: card.originalLanguage,
            primaryGenre: card.primaryGenre
        )
    }

    /// den-atlas `GET /index/query.json?q=…` — semantic search, as drawable cards.
    ///
    /// One request where the device took two: it used to POST `/embed` for a vector and then scan the synced
    /// index with it. atlas embeds through the same model, searches the plot AND premise spaces and the
    /// facets together, and returns the cards — so a result renders with no TMDB hydration and the ranking
    /// is the one the web gets.
    public func indexQuery(_ text: String) async throws -> [MediaItem] {
        try await indexQueryAnswer(text).cards
    }

    /// The same request, with how atlas read the words (`AtlasQueryAnswer`) — what search routes a query by.
    /// `limit` nil leaves atlas's own page size.
    public func indexQueryAnswer(_ text: String, limit: Int? = nil) async throws -> AtlasQueryAnswer {
        var components = URLComponents(
            url: baseURL.appendingPathComponent("index/query.json"), resolvingAgainstBaseURL: false)
        components?.queryItems = withPolicy([URLQueryItem(name: "q", value: text)]
            + (limit.map { [URLQueryItem(name: "limit", value: String($0))] } ?? []))
        guard let url = components?.url else { throw AddonError.invalidManifest }
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await send(request, maxBytes: 1024 * 1024)
        let cards = try decode(Wire.QueryResponse.self, data).hits.compactMap(Self.item(from:))
        // The reading is extra: an answer whose parse will not decode still searches, it only cannot route.
        var reading: Wire.QueryReading?
        do { reading = try JSONDecoder().decode(Wire.QueryReading.self, from: data) } catch {
            DenLog.shared.warning(.addon, "atlas query: reading unreadable, search goes unrouted: \(DenLog.errorClass(error))")
        }
        return AtlasQueryAnswer(cards: cards, wire: reading)
    }

    /// den-atlas `GET /index/facets.json?q=…` — the attribute-search lane, as ids in rank order.
    ///
    /// Asked only once `/index/query.json` has said the words name a country, decade or year (`SearchLane`):
    /// atlas's reading decides the lane, not a word list on the device.
    public func indexFacets(_ text: String) async throws -> [MediaIdentifier] {
        var components = URLComponents(
            url: baseURL.appendingPathComponent("index/facets.json"), resolvingAgainstBaseURL: false)
        components?.queryItems = withPolicy([URLQueryItem(name: "q", value: text)])
        guard let url = components?.url else { throw AddonError.invalidManifest }
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await send(request, maxBytes: 512 * 1024)
        return try decode(Wire.FacetsResponse.self, data).titles.compactMap(\.identifier)
    }

    /// A title as den-atlas's POST bodies name it: `{"type":"movie"|"series","id":<number>}`. Atlas reads the id
    /// as an integer and refuses the whole body (400) if it arrives as a string.
    static func titleRef(_ id: MediaIdentifier) -> [String: Any] {
        ["type": id.mediaType == .tv ? "series" : "movie", "id": Int(id.id.rawValue)]
    }

    /// den-atlas `POST /index/labels.json` — the taxonomy labels for up to 500 titles in one request.
    ///
    /// The answer is positional: one entry per asked title, `null` where the corpus has nothing, so the ids
    /// are paired back here. A title the corpus does not describe is simply absent from the result — it is
    /// unknown, not a negative.
    public func indexLabels(for identifiers: [MediaIdentifier]) async throws -> [MediaIdentifier: IndexRecord] {
        guard !identifiers.isEmpty else { return [:] }
        let url = baseURL.appendingPathComponent("index/labels.json")
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let asked = identifiers.map(Self.titleRef)
        request.httpBody = try JSONSerialization.data(withJSONObject: ["titles": asked])
        let (data, _) = try await send(request, maxBytes: 2 * 1024 * 1024)
        let answer = try decode(Wire.LabelsResponse.self, data)
        // The pairing is POSITIONAL — the request carries the ids and the answer does not repeat them —
        // so a response one entry short assigns every label after the gap to the wrong title: wrong
        // primary genre on a poster, wrong genre-shelf membership, and no error anywhere. `zip` would
        // truncate silently, so the lengths are checked instead.
        guard answer.labels.count == identifiers.count else {
            throw AddonError.decoding(
                "index/labels answered \(answer.labels.count) entries for \(identifiers.count) titles")
        }
        var out: [MediaIdentifier: IndexRecord] = [:]
        for (identifier, labels) in zip(identifiers, answer.labels) {
            guard let labels else { continue }
            out[identifier] = IndexRecord(
                tmdbId: identifier.id.rawValue,
                mediaType: identifier.mediaType == .tv ? "tv" : "movie",
                primaryGenre: labels.primaryGenre,
                subgenres: labels.subgenres.map { LabelConfidence(label: $0.label, confidence: $0.confidence) },
                moods: labels.moods.map { LabelConfidence(label: $0.label, confidence: $0.confidence) },
                // The store does not say which pass produced a label, and no caller reads it back — every
                // label the service serves came from the classifier.
                source: .llm,
                animated: labels.animated ?? false)
        }
        return out
    }
}
