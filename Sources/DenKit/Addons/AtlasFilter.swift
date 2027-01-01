import Foundation

/// One `[-]<kind>:<id>` of a den-atlas filter selection (`/index/filter/<movie|series>/…?sel=`).
public struct AtlasFilterItem: Sendable, Hashable {
    public var kind: String
    public var id: String
    /// The titles known for the kind that do NOT carry the value.
    public var exclude: Bool
    public init(_ kind: String, _ id: String, exclude: Bool = false) {
        self.kind = kind
        self.id = id
        self.exclude = exclude
    }
}

/// den-atlas's stackable filters, as the TV asks them: the selection a TMDB `/discover` browse query is in atlas's
/// terms, and the canonical address of one page of its titles.
///
/// The address is atlas's cache key, so it is always built in atlas's one canonical spelling — the same rules Den
/// Web's `filterRoutes.ts` follows, held to atlas's own fixture (`facets-canonical.json`) by the tests. Any other
/// spelling is still answered, but privately and for a minute rather than shared for an hour.
public enum AtlasFilter {
    /// atlas's default page; a page of this size leaves `limit` out of the address.
    public static let pageSize = 24
    static let maxPageSize = 100
    static let maxSelection = 16

    /// How each kind's ids are written (atlas's `/index/schema.json` → `filter`).
    enum IDFormat { case integer, decade, lower, upper, label, qid, character }

    static let plotAxes = ["archetype", "chronology", "conflict", "continuity", "ending", "ensemble", "era",
                           "pacing", "scope", "setting", "timespan", "tone"]

    static let kinds: [String: IDFormat] = {
        var kinds: [String: IDFormat] = [
            "genre": .integer, "language": .lower, "country": .upper, "region": .lower, "decade": .decade,
            "mood": .label, "subgenre": .label, "primary": .label, "animated": .lower, "runtime": .lower,
            "source": .lower, "rating": .integer, "technique": .lower, "audience": .lower, "critique": .lower,
            "warning": .lower, "person": .qid, "made": .qid, "cast": .qid, "company": .qid, "network": .qid,
            "subject": .qid, "place": .qid, "format": .qid, "studio": .qid, "character": .character,
            "like": .integer,
        ]
        for axis in plotAxes { kinds[axis] = .lower }
        return kinds
    }()

    /// The retired `structure` axis, as the axes atlas now answers it with; any other value is `chronology`.
    static let structureAlias = ["single-day": "timespan", "anthology": "continuity"]

    /// `encodeURIComponent`'s unreserved set: everything else in an id is percent-encoded, `:` `,` `-` of the
    /// selection itself stay literal.
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")

    /// The `titles.json` query in canonical form, without its `?` ("" for none); nil for a question atlas refuses
    /// with a 400. `sel`: each item normalised, sorted by kind, then positive before excluded, then id, once each;
    /// then `skip` and `limit`, each only when not its default.
    public static func titlesQuery(items: [AtlasFilterItem], skip: Int = 0, limit: Int? = nil) -> String? {
        guard let sel = selection(items) else { return nil }
        let size = min(max(limit ?? pageSize, 1), maxPageSize)
        guard skip >= 0, skip % size == 0 else { return nil }
        var parts: [String] = []
        if !sel.isEmpty { parts.append("sel=" + sel.joined(separator: ",")) }
        if skip > 0 { parts.append("skip=\(skip)") }
        if size != pageSize { parts.append("limit=\(size)") }
        return parts.joined(separator: "&")
    }

    /// The `sel` items, normalised, sorted, spelled and deduplicated; nil for one atlas cannot read, or too many.
    /// Every value of an OR group counts toward the cap.
    static func selection(_ items: [AtlasFilterItem]) -> [String]? {
        var normal: [AtlasFilterItem] = []
        for item in items {
            guard let pair = normaliseGroup(item.kind, item.id) else { return nil }
            normal.append(AtlasFilterItem(pair.0, pair.1, exclude: item.exclude))
        }
        normal.sort { a, b in
            if a.kind != b.kind { return precedes(a.kind, b.kind) }
            if a.exclude != b.exclude { return !a.exclude }
            return precedes(a.id, b.id)
        }
        var sel: [String] = []
        for item in normal {
            let id = item.id.addingPercentEncoding(withAllowedCharacters: unreserved) ?? item.id
            let spelled = "\(item.exclude ? "-" : "")\(item.kind):\(id)"
            if !sel.contains(spelled) { sel.append(spelled) }
        }
        let values = sel.reduce(0) { $0 + $1.components(separatedBy: "%7C").count }
        return values <= maxSelection ? sel : nil
    }

    /// UTF-16 order, as the web client's and atlas's own sort compare.
    private static func precedes(_ a: String, _ b: String) -> Bool { a.utf16.lexicographicallyPrecedes(b.utf16) }

    /// `normalise` for an id that may be an OR group of its kind's values (`decade:1930|1940`, either of them): each
    /// value normalised alone, sorted and kept once. nil where one cannot be read, where they fall in two kinds (the
    /// retired `structure`), and for a "Like", which atlas never groups.
    ///
    /// atlas's canonical group has a literal `|`, which a `URL` cannot carry. It goes out as `%7C`, the spelling atlas
    /// answers as the same question but keeps for a minute instead of an hour.
    static func normaliseGroup(_ rawKind: String, _ rawID: String) -> (String, String)? {
        var kind: String?
        var ids: Set<String> = []
        for raw in rawID.split(separator: "|", omittingEmptySubsequences: false) {
            guard let pair = normalise(rawKind, String(raw)), kind == nil || kind == pair.0 else { return nil }
            kind = pair.0
            ids.insert(pair.1)
        }
        guard let kind, ids.count == 1 || kind != "like" else { return nil }
        return (kind, ids.sorted(by: precedes).joined(separator: "|"))
    }

    /// A kind and an id as atlas spells them, or nil for an id the kind cannot read. An unknown kind is kept,
    /// lowercased, with its id as sent: atlas answers it by naming it in `ignored`.
    static func normalise(_ rawKind: String, _ rawID: String) -> (String, String)? {
        var kind = rawKind.trimmingCharacters(in: .whitespaces).lowercased()
        let id = rawID.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty else { return nil }
        if kind == "structure" { kind = structureAlias[id.lowercased()] ?? "chronology" }
        guard let format = kinds[kind] else { return (kind, id) }
        let number = id.allSatisfy { $0.isASCII && $0.isNumber } ? Int(id) : nil
        switch format {
        case .integer: return number.map { (kind, String($0)) }
        case .decade: return number.map { (kind, String($0 / 10 * 10)) }
        case .lower: return (kind, id.lowercased())
        case .upper: return (kind, id.uppercased())
        case .label: return (kind, id)
        case .qid: return qid(id).map { (kind, $0) }
        case .character:
            let name = fold(id)
            return name.isEmpty ? nil : (kind, name.replacingOccurrences(of: " ", with: "-"))
        }
    }

    /// A Wikidata id as `Q<n>`, from `Q`/`q` and digits or the digits alone; nil for anything else.
    static func qid(_ id: String) -> String? {
        let digits = id.first == "Q" || id.first == "q" ? String(id.dropFirst()) : id
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(digits) else {
            return nil
        }
        return "Q\(n)"
    }

    /// Text folded as atlas folds a name: accents off, lowercase, runs of anything but letters and digits one space.
    static func fold(_ text: String) -> String {
        let marks: Set<Unicode.GeneralCategory> = [.nonspacingMark, .spacingMark, .enclosingMark]
        let bare = String(String.UnicodeScalarView(text.decomposedStringWithCompatibilityMapping.unicodeScalars
            .filter { !marks.contains($0.properties.generalCategory) })).lowercased()
        return bare.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    /// A `/discover` browse query as atlas's filter, or nil where atlas cannot express it and TMDB stays the source.
    ///
    /// What maps: AND-ed genres (or a single one), excluded genres, one original language, one origin country, and
    /// a release window that is exactly one decade. What does not: keywords (atlas has no keyword vocabulary),
    /// OR-ed genres, several languages or countries, a streaming service or monetization (atlas knows nothing of
    /// availability), a date window that is not a whole decade (new releases, upcoming, a recency floor), and any
    /// sort but popularity — atlas orders by votes, the nearest thing it has to TMDB's popularity, and nothing
    /// like `vote_average.desc`.
    ///
    /// Not carried over, on purpose: `voteCountGte` (atlas's corpus is built behind its own vote floor) and
    /// `primaryGenre` (a client-side shelf check the caller still applies to atlas's cards, which carry it).
    public static func items(for query: DiscoverQuery) -> [AtlasFilterItem]? {
        guard query.mediaType != .person, query.keywords.isEmpty, query.watchProviders.isEmpty,
              query.watchRegion == nil, query.monetization.isEmpty, query.sortBy == "popularity.desc",
              query.genres.count <= 1 || query.genreJoin == .and, query.originCountry.count <= 1
        else { return nil }
        var items = query.genres.map { AtlasFilterItem("genre", String($0)) }
            + query.withoutGenres.map { AtlasFilterItem("genre", String($0), exclude: true) }
        if let language = query.originalLanguage, !language.isEmpty {
            guard !language.contains("|"), !language.contains(",") else { return nil }
            items.append(AtlasFilterItem("language", language))
        }
        if let country = query.originCountry.first { items.append(AtlasFilterItem("country", country)) }
        switch (query.releaseDateGte, query.releaseDateLte) {
        case (nil, nil): break
        case let (gte?, lte?):
            guard let decade = decade(from: gte, to: lte) else { return nil }
            items.append(AtlasFilterItem("decade", String(decade)))
        default: return nil
        }
        // A query with nothing to select on is a whole-catalogue feed, not a facet.
        return items.contains { !$0.exclude } ? items : nil
    }

    /// The recipes that are one of atlas's subgenres — atlas's own judgement of what a title is, where the recipe's
    /// TMDB form is a keyword or a pair of genres standing in for it. The same table as Den Web's `RECIPE_SUBGENRES`
    /// (den-edge `web/src/lib/facetCounts.ts`), so both clients send one `sel` — one atlas cache entry — per recipe.
    static let recipeSubgenres: [String: String] = [
        "romantic-comedy": "Romantic Comedy", "action-comedy": "Action Comedy", "horror-comedy": "Horror Comedy",
        "sci-fi-horror": "Sci-Fi Horror", "sci-fi-action": "Sci-Fi Action", "crime-thriller": "Crime Thriller",
        "action-thriller": "Action Thriller", "romantic-drama": "Romantic Drama", "war-drama": "War Drama",
        "historical-drama": "Historical/Period Drama", "fantasy-adventure": "Fantasy Adventure",
        "crime-comedy": "Crime Comedy", "police-procedural": "Police Procedural", "heist": "Heist",
        "serial-killer": "Serial Killer", "spy-espionage": "Spy/Espionage", "assassin-hitman": "Assassin/Hitman",
        "time-travel": "Time Travel", "cyberpunk": "Cyberpunk", "zombie": "Zombie", "slasher": "Slasher",
        "superhero": "Superhero", "post-apocalyptic": "Dystopian/Post-Apocalyptic", "coming-of-age": "Coming-of-Age",
        "courtroom-legal": "Legal/Courtroom Drama", "martial-arts": "Martial Arts", "biopic": "Biopic",
        "mockumentary": "Mockumentary",
    ]

    /// A recipe as atlas's filter for `mediaType`, or nil where atlas has no form of it — Den Web's `recipeParts`.
    /// One of atlas's subgenres where there is one; otherwise its TMDB query retargeted to the type, where that is
    /// all AND-ed genres, one language and one country (K-Drama is `country:KR,genre:18,language:ko`). Keywords,
    /// OR-ed genres, several languages or countries, or genres left out have no form there: Nordic Noir, Korean
    /// Thriller, Latin American and Pure Drama stay TMDB's.
    public static func items(forRecipe recipe: Recipe, mediaType: MediaType) -> [AtlasFilterItem]? {
        if let label = recipeSubgenres[recipe.id] { return [AtlasFilterItem("subgenre", label)] }
        guard let query = recipe.query.retargeted(to: mediaType), query.keywords.isEmpty,
              query.withoutGenres.isEmpty, query.genres.count <= 1 || query.genreJoin == .and,
              query.originCountry.count <= 1, !(query.originalLanguage ?? "").contains("|") else { return nil }
        var items = query.genres.map { AtlasFilterItem("genre", String($0)) }
        if let language = query.originalLanguage, !language.isEmpty {
            items.append(AtlasFilterItem("language", language))
        }
        if let country = query.originCountry.first { items.append(AtlasFilterItem("country", country)) }
        return items.isEmpty ? nil : items
    }

    /// The decade a `YYYY-01-01`…`YYYY+9-12-31` window covers exactly, or nil for any other window.
    static func decade(from gte: String, to lte: String) -> Int? {
        guard gte.hasSuffix("-01-01"), lte.hasSuffix("-12-31"),
              let start = Int(gte.dropLast(6)), let end = Int(lte.dropLast(6)),
              start % 10 == 0, end == start + 9 else { return nil }
        return start
    }
}
