import Foundation

/// DT-I — attribute search: "spanish series", "80s korean horror".
///
/// Both the reading and the filtering are atlas's. `/index/query.json` says which country, decade or year the
/// words name, whether a title of that name contests the reading, and which of its hits contradict it;
/// `SearchLane` routes a query by that, and `/index/facets.json` supplies the lane's titles. The one reading
/// left on the device is `FacetQuery`, for the pure-facet browse ("spanish series"), which has to be decided
/// as the words are typed.

/// How atlas read a search query, and what it answered (`/index/query.json`).
public struct AtlasQueryAnswer: Sendable {
    /// The hits as drawable cards, best first — the semantic lane.
    public let cards: [MediaItem]
    /// People Atlas named in the query, with stable TMDB ids so every surface can open their page.
    public let people: [Person]
    /// What the words named. nil from an atlas that sends no `parse`, which routes every query to general search.
    public let reading: Reading?
    /// Hits atlas discounted for contradicting a country, decade or year it read from the words: near-misses
    /// ("80s korean horror" → The Shining), not answers.
    public let contradicted: Set<MediaIdentifier>

    public struct Reading: Sendable, Equatable {
        public var country: String?
        public var decade: Int?
        public var yearMin: Int?
        public var yearMax: Int?
        public var mediaType: MediaType?
        /// The words are also, whole, the name of a popular title (`the french connection`).
        public var contested: Bool
        /// The words no facet or person took.
        public var leftover: String
        /// The first person atlas found in the words.
        public var person: String?

        public init(country: String? = nil, decade: Int? = nil, yearMin: Int? = nil, yearMax: Int? = nil,
                    mediaType: MediaType? = nil, contested: Bool = false, leftover: String = "",
                    person: String? = nil) {
            self.country = country
            self.decade = decade
            self.yearMin = yearMin
            self.yearMax = yearMax
            self.mediaType = mediaType
            self.contested = contested
            self.leftover = leftover
            self.person = person
        }

        /// A country, decade or year: what title, TMDB and semantic search cannot filter on, and what the facet
        /// lane is for. A type alone ("batman movies") is not one.
        public var namesFacet: Bool { country != nil || decade != nil || yearMin != nil || yearMax != nil }
    }

    /// atlas's `WRONG_TEXT_FACET` (den-atlas `src/search.rs`): the factor a hit's `phi` takes for contradicting
    /// a facet read from the words. An unknown fact discounts less (0.6 each), so anything at or below this is a
    /// contradiction rather than a gap in the data.
    static let contradictedPhi = 0.15

    public init(cards: [MediaItem], reading: Reading?, contradicted: Set<MediaIdentifier> = [],
                people: [Person] = []) {
        self.cards = cards
        self.reading = reading
        self.contradicted = contradicted
        self.people = people
    }

    init(cards: [MediaItem], wire: AddonClient.Wire.QueryReading?) {
        let parse = wire?.parse
        let reading = parse.map { parse in
            Reading(country: parse.country, decade: parse.decade, yearMin: parse.yearMin, yearMax: parse.yearMax,
                    mediaType: parse.mediaType.flatMap { $0 == "series" || $0 == "tv" ? .tv : $0 == "movie" ? .movie : nil },
                    contested: parse.facetContested ?? false, leftover: parse.leftover ?? "",
                    person: wire?.people?.lazy.compactMap(\.name).first { !$0.isEmpty })
        }
        let contradicted = (wire?.hits ?? []).compactMap { hit -> MediaIdentifier? in
            guard let phi = hit.f?.phi, phi <= Self.contradictedPhi + 1e-9 else { return nil }
            return AddonClient.Wire.TitleRef(type: hit.type, id: hit.id).identifier
        }
        let people = (wire?.people ?? []).compactMap { person -> Person? in
            guard let id = person.id, let name = person.name, !name.isEmpty else { return nil }
            return Person(id: TMDBID(id), name: name, biography: "", profilePath: nil,
                          knownForDepartment: nil, birthday: nil, placeOfBirth: nil)
        }
        self.init(cards: cards, reading: reading, contradicted: Set(contradicted), people: people)
    }
}

/// Which lane a search query takes, decided by atlas's reading of it rather than a word list on the device.
public enum SearchLane: Equatable, Sendable {
    /// The words name a country, decade or year: `/index/facets.json` answers, unless `facetTitles` is empty.
    case facet(AtlasQueryAnswer.Reading)
    /// Title, TMDB and semantic search over this text.
    case general(String)

    /// The lane for `query`. A facet reading a title of the same name contests (`the french connection`) goes to
    /// general search, where the title leads; so does every query when atlas sent no reading or none at all.
    public static func route(_ query: String, answer: AtlasQueryAnswer?) -> SearchLane {
        guard let reading = answer?.reading, reading.namesFacet, !reading.contested else { return .general(query) }
        return .facet(reading)
    }

    /// The facet lane's titles: atlas's, less the hits it said contradict what the words named. An atlas whose
    /// facet lane is its query answer (den-atlas#76) fills the lane's tail with such near-misses; atlas's own
    /// facet filter holds none. Empty means the facet matched nothing whole.
    public static func facetTitles(_ lane: [MediaIdentifier], answer: AtlasQueryAnswer?) -> [MediaIdentifier] {
        guard let contradicted = answer?.contradicted, !contradicted.isEmpty else { return lane }
        return lane.filter { !contradicted.contains($0) }
    }

    /// Where a facet query goes when its lane is empty: the words the facet did not take, or the whole query
    /// when it took them all. "80s tilda swinton" is a person once "80s" is set aside, and TMDB finds no one
    /// under the whole string.
    public static func fallThrough(_ query: String, reading: AtlasQueryAnswer.Reading) -> SearchLane {
        let rest = reading.leftover.trimmingCharacters(in: .whitespaces)
        return .general(rest.isEmpty ? query : rest)
    }
}

/// DT-I — a search query parsed into hard facets + leftover free text, for the pure-facet browse the Search
/// screen decides on as the words are typed ("spanish series" → an endless country browse). Which lane a
/// typed search takes is atlas's call (`SearchLane`), not this table's. Demonyms map to COUNTRY (so
/// "spanish" ≠ Mexican Spanish).
public struct FacetQuery: Sendable, Equatable {
    public var mediaType: MediaType?
    public var country: String?      // ISO 3166-1 alpha-2
    public var decade: Int?          // 1980
    public var leftover: String      // words not consumed by a facet
    public var hasFacet: Bool { mediaType != nil || country != nil || decade != nil }
    /// A facet the normal (title + TMDB + semantic) flow CAN'T express — a country or decade filter. Only these
    /// browse; a bare `mediaType` ("batman movies", "movies about grief") stays a search.
    public var hasStrongFacet: Bool { country != nil || decade != nil }

    /// TMDB TV genre ids that are non-fiction "noise" in a scripted-series browse (excluded via without_genres).
    public enum TVGenre { public static let news = 10763, talk = 10767, reality = 10764 }
    /// Default vote-count floor for a facet browse — drops the obscure long tail without hiding known titles.
    public static let defaultMinVotes = 40

    /// A TMDB `discover` query for a PURE strong facet (no leftover theme) — the paginated browse "spanish series"
    /// scrolls through. `AtlasFilterFeed` asks atlas's filter for it first (`country:ES`), TMDB behind it. Cleans
    /// the raw catalog with a vote-count floor and (for TV) dropping the non-fiction `TVGenre`s. `defaultMediaType`
    /// supplies the type when the query didn't name one (e.g. the current scope). nil when there's no strong
    /// facet or a leftover theme (that stays on the on-device semantic path).
    public func discoverQuery(defaultMediaType: MediaType? = nil, minVotes: Int = FacetQuery.defaultMinVotes) -> DiscoverQuery? {
        guard hasStrongFacet, leftover.isEmpty else { return nil }
        let mediaType = self.mediaType ?? defaultMediaType ?? .movie
        let (gte, lte) = decade.map { ("\($0)-01-01", "\($0 + 9)-12-31") } ?? (nil, nil)
        let noise = mediaType == .tv ? [TVGenre.news, TVGenre.talk, TVGenre.reality] : []
        return DiscoverQuery(mediaType: mediaType, withoutGenres: noise,
                             originCountry: country.map { [$0] } ?? [],
                             voteCountGte: minVotes,
                             releaseDateGte: gte, releaseDateLte: lte)
    }

    /// Parse free text into facets + leftover. Single-token matching against static tables; unmatched tokens
    /// (incl. themes like "heist", genres, stopwords) become `leftover` for the semantic lane.
    public static func parse(_ text: String) -> FacetQuery {
        var q = FacetQuery(mediaType: nil, country: nil, decade: nil, leftover: "")
        var leftover: [String] = []
        for raw in text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            let tok = String(raw)
            if q.country == nil, let c = Self.countries[tok] { q.country = c; continue }
            if q.mediaType == nil, let m = Self.mediaTypes[tok] { q.mediaType = m; continue }
            if q.decade == nil, let d = Self.decades[tok] { q.decade = d; continue }
            leftover.append(tok)
        }
        q.leftover = leftover.joined(separator: " ")
        return q
    }

    static let mediaTypes: [String: MediaType] = [
        "series": .tv, "show": .tv, "shows": .tv, "tv": .tv, "miniseries": .tv,
        "movie": .movie, "movies": .movie, "film": .movie, "films": .movie,
    ]
    static let decades: [String: Int] = [
        "50s": 1950, "1950s": 1950, "60s": 1960, "1960s": 1960, "70s": 1970, "1970s": 1970,
        "80s": 1980, "1980s": 1980, "eighties": 1980, "90s": 1990, "1990s": 1990, "nineties": 1990,
        "2000s": 2000, "2010s": 2010, "2020s": 2020,
    ]
    // Demonym / place → ISO 3166-1 alpha-2 (a curated set of common film/TV origins).
    static let countries: [String: String] = [
        "spanish": "ES", "spain": "ES", "mexican": "MX", "mexico": "MX", "argentine": "AR",
        "argentinian": "AR", "argentina": "AR", "korean": "KR", "korea": "KR", "japanese": "JP",
        "japan": "JP", "french": "FR", "france": "FR", "german": "DE", "germany": "DE",
        "italian": "IT", "italy": "IT", "british": "GB", "uk": "GB",
        "usa": "US", "indian": "IN", "india": "IN", "bollywood": "IN",
        "chinese": "CN", "china": "CN", "brazilian": "BR", "brazil": "BR", "swedish": "SE",
        "sweden": "SE", "norwegian": "NO", "norway": "NO", "danish": "DK", "denmark": "DK",
        "dutch": "NL", "netherlands": "NL", "russian": "RU", "russia": "RU", "turkish": "TR",
        "turkey": "TR", "thai": "TH", "thailand": "TH", "filipino": "PH", "philippines": "PH",
        "canadian": "CA", "canada": "CA", "australian": "AU", "australia": "AU", "irish": "IE",
        "ireland": "IE", "polish": "PL", "poland": "PL",
    ]
}

/// DT-I — merge the three search lanes into one ordered, deduped list: exact/strong TITLE matches first (a
/// film literally named "Spain" is never hidden by a facet reading), then facet-filtered results, then
/// whole-query semantic. The caller decides what qualifies for each lane; this only orders + dedups.
public enum SearchMerge {
    public static func merge(titles: [MediaIdentifier], facet: [MediaIdentifier],
                             semantic: [MediaIdentifier], limit: Int = 60) -> [MediaIdentifier] {
        var seen = Set<MediaIdentifier>(); var out: [MediaIdentifier] = []
        for id in titles + facet + semantic where seen.insert(id).inserted {
            out.append(id)
            if out.count >= limit { break }
        }
        return out
    }
}
