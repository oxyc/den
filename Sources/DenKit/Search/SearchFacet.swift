import Foundation

/// A Search browse facet — the one catalog tvOS and iPhone both offer, and the one mapping from a selection to a
/// paged browse. Atlas answers a selection through its canonical filter (`filterItems`); where TMDB can express the
/// same selection (genre, language, country, decade) it pages behind Atlas as the fallback, as `AtlasFilterFeed`
/// describes.
public struct SearchFacet: Identifiable, Hashable, Sendable {
    public enum Group: String, CaseIterable, Identifiable, Sendable {
        case mood = "Moods"
        case recipe = "Recipes"
        case genre = "Genres"
        case language = "Languages"
        case country = "Countries"
        case region = "Regions"
        case decade = "Decades"
        case rating = "Rating"

        public var id: String { rawValue }

        /// Moods, recipes and genres narrow together; every other group is a single choice.
        public var stacks: Bool {
            switch self {
            case .mood, .recipe, .genre: true
            case .language, .country, .region, .decade, .rating: false
            }
        }

        /// Whether a TMDB `/discover` query can stand behind Atlas for this group.
        var expressibleInDiscover: Bool {
            switch self {
            case .genre, .language, .country, .decade: true
            case .mood, .recipe, .region, .rating: false
            }
        }
    }

    public let id: String
    public let label: String
    public let group: Group
    public let searchTerm: String
    public let filterItems: [AtlasFilterItem]

    public init(id: String, label: String, group: Group, searchTerm: String,
                filterItems: [AtlasFilterItem] = []) {
        self.id = id
        self.label = label
        self.group = group
        self.searchTerm = searchTerm
        self.filterItems = filterItems
    }

    /// The label to show: languages and countries come from the locale, everything else is the English label run
    /// through the app's own string table (`translate`).
    public func displayLabel(locale: Locale, translate: (String) -> String) -> String {
        let code = filterItems.first?.id ?? ""
        switch group {
        case .language: return locale.localizedString(forLanguageCode: code) ?? translate(label)
        case .country: return locale.localizedString(forRegionCode: code) ?? translate(label)
        case .mood, .recipe, .genre, .region, .decade, .rating: return translate(label)
        }
    }

    /// `selected` after `facet` is toggled: a selected facet is removed; a new one replaces any other of its group
    /// unless the group stacks.
    public static func toggled(_ facet: SearchFacet, in selected: [SearchFacet]) -> [SearchFacet] {
        if let index = selected.firstIndex(of: facet) {
            var next = selected
            next.remove(at: index)
            return next
        }
        var next = selected
        if !facet.group.stacks { next.removeAll { $0.group == facet.group } }
        next.append(facet)
        return next
    }
}

extension SearchFacet {
    /// One row of a fixed list: the id suffix, the English label, the words a text search would use and the value
    /// Atlas's filter knows it by (the suffix unless it spells it differently).
    private struct Entry {
        let key: String
        let label: String
        let term: String
        let value: String
        init(_ key: String, _ label: String, term: String? = nil, value: String? = nil) {
            self.key = key
            self.label = label
            self.term = term ?? label
            self.value = value ?? key
        }
    }

    private static func fixed(_ group: Group, prefix: String, kind: String, _ entries: [Entry]) -> [SearchFacet] {
        entries.map {
            SearchFacet(id: "\(prefix)-\($0.key)", label: $0.label, group: group, searchTerm: $0.term,
                        filterItems: [AtlasFilterItem(kind, $0.value)])
        }
    }

    /// Every facet for a scope (`mediaType` nil = films and series together). Genres a profile hides are left out.
    public static func catalog(mediaType: MediaType?, hiddenGenres: Set<Int> = [],
                               now: Date = Date()) -> [SearchFacet] {
        moods + recipes(mediaType) + genres(mediaType, hiddenGenres: hiddenGenres) + languages + countries
            + regions + decades(now: now) + ratings
    }

    private static var moods: [SearchFacet] {
        fixed(.mood, prefix: "mood", kind: "mood", [
            Entry("mind-bending", "Mind-Bending", term: "mind bending", value: "Mind-bending"),
            Entry("feel-good", "Feel-Good", term: "feel good", value: "Feel-good"),
            Entry("dark-gritty", "Dark & Gritty", term: "dark gritty", value: "Dark & Gritty"),
            Entry("twist-ending", "Twist Endings", term: "twist ending", value: "Twist-ending"),
            Entry("tearjerker", "Tearjerkers", term: "tearjerker", value: "Tearjerker"),
            Entry("quirky-offbeat", "Quirky", term: "quirky offbeat", value: "Quirky/Offbeat"),
            Entry("visually-stunning", "Visually Stunning", term: "visually stunning", value: "Visually-stunning"),
            Entry("thought-provoking", "Thought-Provoking", term: "thought provoking",
                  value: "Thought-provoking"),
            Entry("cozy", "Cozy", term: "cozy", value: "Cozy"),
            Entry("slow-burn", "Slow-Burn", term: "slow burn", value: "Slow-burn")
        ])
    }

    private static func recipes(_ mediaType: MediaType?) -> [SearchFacet] {
        let type = mediaType ?? .movie
        return RecipeCatalog.exploreChips().compactMap { recipe -> SearchFacet? in
            guard mediaType == nil || recipe.query.retargeted(to: type) != nil else { return nil }
            return SearchFacet(id: "recipe-\(recipe.id)", label: recipe.title, group: .recipe,
                               searchTerm: recipe.title,
                               filterItems: AtlasFilter.items(forRecipe: recipe, mediaType: type) ?? [])
        }
    }

    private static func genres(_ mediaType: MediaType?, hiddenGenres: Set<Int>) -> [SearchFacet] {
        GenreCatalog.exploreChips(mediaType ?? .movie).filter { !hiddenGenres.contains($0.id) }.map {
            var items = [AtlasFilterItem("genre", String($0.id))]
            if mediaType == nil,
               let series = GenreCatalog.equivalent($0.id, from: .movie, to: .tv), series != $0.id {
                items.append(AtlasFilterItem("genre", String(series)))
            }
            return SearchFacet(id: "genre-\($0.id)", label: $0.name, group: .genre,
                               searchTerm: $0.name, filterItems: items)
        }
    }

    private static var languages: [SearchFacet] {
        fixed(.language, prefix: "language", kind: "language", [
            Entry("en", "English"), Entry("es", "Spanish"), Entry("fr", "French"), Entry("de", "German"),
            Entry("it", "Italian"), Entry("pt", "Portuguese"), Entry("ko", "Korean"), Entry("ja", "Japanese"),
            Entry("hi", "Hindi"), Entry("sv", "Swedish"), Entry("da", "Danish"), Entry("no", "Norwegian"),
            Entry("fi", "Finnish"), Entry("nl", "Dutch"), Entry("pl", "Polish"), Entry("tr", "Turkish")
        ])
    }

    private static var countries: [SearchFacet] {
        fixed(.country, prefix: "country", kind: "country", [
            Entry("US", "United States", term: "American"), Entry("GB", "United Kingdom", term: "British"),
            Entry("KR", "South Korea", term: "Korean"), Entry("JP", "Japan", term: "Japanese"),
            Entry("FR", "France", term: "French"), Entry("ES", "Spain", term: "Spanish"),
            Entry("IT", "Italy", term: "Italian"), Entry("DE", "Germany", term: "German"),
            Entry("SE", "Sweden", term: "Swedish"), Entry("DK", "Denmark", term: "Danish"),
            Entry("NO", "Norway", term: "Norwegian"), Entry("FI", "Finland", term: "Finnish"),
            Entry("IN", "India", term: "Indian"), Entry("TR", "Türkiye", term: "Turkish"),
            Entry("MX", "Mexico", term: "Mexican"), Entry("AR", "Argentina", term: "Argentinian"),
            Entry("BR", "Brazil", term: "Brazilian"), Entry("AU", "Australia", term: "Australian")
        ])
    }

    private static var regions: [SearchFacet] {
        fixed(.region, prefix: "region", kind: "region", [
            Entry("nordic", "Nordic"), Entry("scandinavian", "Scandinavian"),
            Entry("british-irish", "British & Irish"), Entry("latin-american", "Latin American"),
            Entry("east-asian", "East Asian"), Entry("south-asian", "South Asian"),
            Entry("middle-eastern", "Middle Eastern"), Entry("african", "African"), Entry("oceanian", "Oceanian")
        ])
    }

    private static func decades(now: Date) -> [SearchFacet] {
        let current = Calendar.current.component(.year, from: now) / 10 * 10
        return stride(from: current, through: 1950, by: -10).map {
            SearchFacet(id: "decade-\($0)", label: "\($0)s", group: .decade, searchTerm: "\($0)s",
                        filterItems: [AtlasFilterItem("decade", String($0))])
        }
    }

    private static var ratings: [SearchFacet] {
        [6, 7, 8].map {
            SearchFacet(id: "rating-\($0)", label: "★ \($0)+", group: .rating, searchTerm: "rated \($0)+",
                        filterItems: [AtlasFilterItem("rating", String($0))])
        }
    }

    /// The TMDB `/discover` form of a selection: the genre, language, country and decade picks. A selection with
    /// another group in it is not fully expressed by this query (`isExpressibleInDiscover`).
    public static func discoverQuery(_ selected: [SearchFacet], mediaType: MediaType) -> DiscoverQuery {
        let genres = selected.filter { $0.group == .genre }.compactMap { $0.filterItems.first.flatMap { Int($0.id) } }
        let language = selected.first { $0.group == .language }?.filterItems.first?.id
        let country = selected.first { $0.group == .country }?.filterItems.first?.id
        let decade = selected.first { $0.group == .decade }?.filterItems.first.flatMap { Int($0.id) }
        return DiscoverQuery(
            mediaType: mediaType, genres: genres, genreJoin: .and,
            withoutGenres: mediaType == .tv ? [FacetQuery.TVGenre.news, FacetQuery.TVGenre.talk,
                                               FacetQuery.TVGenre.reality] : [],
            originalLanguage: language, originCountry: country.map { [$0] } ?? [],
            voteCountGte: FacetQuery.defaultMinVotes,
            releaseDateGte: decade.map { "\($0)-01-01" },
            releaseDateLte: decade.map { "\($0 + 9)-12-31" }
        )
    }

    public static func logPageFailure(_ error: any Error, page: Int, log: DenLog = .shared) {
        log.warning(.addon, "search facet page \(page) failed: \(DenLog.errorClass(error))")
    }

    public static func isExpressibleInDiscover(_ selected: [SearchFacet]) -> Bool {
        selected.allSatisfy { $0.group.expressibleInDiscover }
    }

    /// The paged browse for a non-empty selection, for either app. Atlas leads, a page (24) at a time with no
    /// ceiling. TMDB backs it only for a single-type scope whose selection `/discover` can express, and not for a
    /// profile that restricts to eligible titles; every other selection is Atlas's alone and reports it when
    /// Atlas cannot answer.
    public static func feed(
        _ selected: [SearchFacet], mediaType: MediaType?, atlas: AtlasIndex?, restrictsToEligible: Bool,
        fallback: @escaping AtlasFilterFeed.Fallback
    ) -> AtlasFilterFeed {
        let complete = selected.allSatisfy { !$0.filterItems.isEmpty }
        let items = complete ? selected.flatMap(\.filterItems) : nil
        if let mediaType, !restrictsToEligible, isExpressibleInDiscover(selected) {
            return AtlasFilterFeed(query: discoverQuery(selected, mediaType: mediaType),
                                   items: .some(items), atlas: atlas, fallback: fallback)
        }
        return AtlasFilterFeed(mediaType: mediaType, items: items, atlas: atlas)
    }
}
