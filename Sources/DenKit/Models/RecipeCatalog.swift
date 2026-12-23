import Foundation

/// One discovery "recipe" (DT-A) — a named category backed by a deterministic TMDB `/discover` query.
/// The live/deterministic half of the taxonomy (the fuzzy half is the pre-computed index, DT-C…E).
public struct Recipe: Identifiable, Sendable, Equatable {
    public let id: String        // stable slug, e.g. "romantic-comedy"
    public let title: String     // display name, e.g. "Romantic Comedy"
    public let family: RecipeFamily
    public let query: DiscoverQuery
    public init(id: String, title: String, family: RecipeFamily, query: DiscoverQuery) {
        self.id = id; self.title = title; self.family = family; self.query = query
    }
}

public enum RecipeFamily: String, Sendable, CaseIterable {
    case blended, thematic, regional, disambiguation
}

/// Verified TMDB `/discover` recipes (DT-recipe-catalog.md). Sibling to `GenreCatalog`. The IDs below are
/// the doc's verified ones. `/config`-overridable via `resolved(overrides:)` so the catalog can be tuned
/// without an app release.
public enum RecipeCatalog {
    // Genre ids (movie unless noted). TV folds Action/SciFi/Fantasy → 10759/10765.
    private enum Gid {
        static let action = 28, adventure = 12, animation = 16, comedy = 35, crime = 80
        static let documentary = 99, drama = 18, family = 10751, fantasy = 14, history = 36
        static let horror = 27, music = 10402, mystery = 9648, romance = 10749, sciFi = 878
        static let thriller = 53, war = 10752, western = 37
    }
    // Verified keyword ids (DT-recipe-catalog.md).
    private enum Kid {
        static let heist = 10051, serialKiller = 10714, contractKiller = 177964, assassin = 782
        static let timeTravel = 4379, cyberpunk = 12190, zombie = 12377, zombieApocalypse = 186565
        static let slasher = 12339, superhero = 9715, dystopia = 4565, postApocalyptic = 4458
        static let comingOfAge = 10683, martialArts = 779, kungFu = 780, martialArtsAlt = 9917
        static let mockumentary = 11800, espionage = 5265, corporateEspionage = 236615
        static let basedOnTrueStory = 9672, courtroomDrama = 214780, legalDrama = 222517
        static let legalThriller = 254459, courtroom = 33519, policeProcedural = 268067
        static let policeDetective = 15167, police = 6149
    }

    /// Blended categories — clean genre **AND** (DT-recipe-catalog.md §Blended).
    public static let blended: [Recipe] = [
        Recipe(id: "romantic-comedy", title: "Romantic Comedy", family: .blended,
               query: DiscoverQuery(genres: [Gid.comedy, Gid.romance], voteCountGte: 100)),
        Recipe(id: "action-comedy", title: "Action Comedy", family: .blended,
               query: DiscoverQuery(genres: [Gid.action, Gid.comedy], voteCountGte: 100)),
        Recipe(id: "horror-comedy", title: "Horror Comedy", family: .blended,
               query: DiscoverQuery(genres: [Gid.horror, Gid.comedy], voteCountGte: 50)),
        Recipe(id: "sci-fi-horror", title: "Sci-Fi Horror", family: .blended,
               query: DiscoverQuery(genres: [Gid.sciFi, Gid.horror], voteCountGte: 50)),
        Recipe(id: "sci-fi-action", title: "Sci-Fi Action", family: .blended,
               query: DiscoverQuery(genres: [Gid.sciFi, Gid.action], voteCountGte: 100)),
        Recipe(id: "crime-thriller", title: "Crime Thriller", family: .blended,
               query: DiscoverQuery(genres: [Gid.crime, Gid.thriller], voteCountGte: 100)),
        Recipe(id: "action-thriller", title: "Action Thriller", family: .blended,
               query: DiscoverQuery(genres: [Gid.action, Gid.thriller], voteCountGte: 150)),
        Recipe(id: "romantic-drama", title: "Romantic Drama", family: .blended,
               query: DiscoverQuery(genres: [Gid.drama, Gid.romance], voteCountGte: 100)),
        Recipe(id: "war-drama", title: "War Drama", family: .blended,
               query: DiscoverQuery(genres: [Gid.war, Gid.drama], voteCountGte: 80)),
        Recipe(id: "historical-drama", title: "Historical Drama", family: .blended,
               query: DiscoverQuery(genres: [Gid.history, Gid.drama], voteCountGte: 80)),
        Recipe(id: "fantasy-adventure", title: "Fantasy Adventure", family: .blended,
               query: DiscoverQuery(genres: [Gid.fantasy, Gid.adventure], voteCountGte: 100)),
        Recipe(id: "crime-comedy", title: "Crime Comedy", family: .blended,
               query: DiscoverQuery(genres: [Gid.crime, Gid.comedy], voteCountGte: 80)),
    ]

    /// Thematic — genre anchor (OR'd) + OR'd synonym keywords + vote floor (never keyword-only).
    public static let thematic: [Recipe] = [
        Recipe(id: "police-procedural", title: "Police Procedural", family: .thematic,
               query: DiscoverQuery(genres: [Gid.crime],
                                    keywords: [Kid.policeProcedural, Kid.policeDetective, Kid.police], voteCountGte: 80)),
        Recipe(id: "heist", title: "Heist", family: .thematic,
               query: DiscoverQuery(genres: [Gid.crime, Gid.thriller], genreJoin: .or,
                                    keywords: [Kid.heist], voteCountGte: 100)),
        Recipe(id: "serial-killer", title: "Serial Killer", family: .thematic,
               query: DiscoverQuery(genres: [Gid.crime, Gid.thriller, Gid.horror], genreJoin: .or,
                                    keywords: [Kid.serialKiller], voteCountGte: 80)),
        Recipe(id: "spy-espionage", title: "Spy & Espionage", family: .thematic,
               query: DiscoverQuery(genres: [Gid.thriller, Gid.action], genreJoin: .or,
                                    keywords: [Kid.espionage, Kid.corporateEspionage], voteCountGte: 80)),
        Recipe(id: "assassin-hitman", title: "Assassin & Hitman", family: .thematic,
               query: DiscoverQuery(genres: [Gid.action, Gid.thriller], genreJoin: .or,
                                    keywords: [Kid.assassin, Kid.contractKiller], voteCountGte: 80)),
        Recipe(id: "time-travel", title: "Time Travel", family: .thematic,
               query: DiscoverQuery(genres: [Gid.sciFi], keywords: [Kid.timeTravel], voteCountGte: 80)),
        Recipe(id: "cyberpunk", title: "Cyberpunk", family: .thematic,
               query: DiscoverQuery(genres: [Gid.sciFi], keywords: [Kid.cyberpunk], voteCountGte: 40)),
        Recipe(id: "zombie", title: "Zombie", family: .thematic,
               query: DiscoverQuery(genres: [Gid.horror],
                                    keywords: [Kid.zombie, Kid.zombieApocalypse], voteCountGte: 60)),
        Recipe(id: "slasher", title: "Slasher", family: .thematic,
               query: DiscoverQuery(genres: [Gid.horror], keywords: [Kid.slasher], voteCountGte: 40)),
        Recipe(id: "superhero", title: "Superhero", family: .thematic,
               query: DiscoverQuery(genres: [Gid.action, Gid.adventure, Gid.sciFi], genreJoin: .or,
                                    keywords: [Kid.superhero], voteCountGte: 100)),
        Recipe(id: "post-apocalyptic", title: "Post-Apocalyptic", family: .thematic,
               query: DiscoverQuery(genres: [Gid.sciFi, Gid.action], genreJoin: .or,
                                    keywords: [Kid.postApocalyptic, Kid.dystopia], voteCountGte: 80)),
        Recipe(id: "coming-of-age", title: "Coming-of-Age", family: .thematic,
               query: DiscoverQuery(genres: [Gid.drama], keywords: [Kid.comingOfAge], voteCountGte: 80)),
        Recipe(id: "courtroom-legal", title: "Courtroom & Legal", family: .thematic,
               query: DiscoverQuery(genres: [Gid.drama, Gid.thriller], genreJoin: .or,
                                    keywords: [Kid.courtroomDrama, Kid.legalDrama, Kid.legalThriller, Kid.courtroom],
                                    voteCountGte: 50)),
        Recipe(id: "martial-arts", title: "Martial Arts", family: .thematic,
               query: DiscoverQuery(genres: [Gid.action],
                                    keywords: [Kid.martialArts, Kid.kungFu, Kid.martialArtsAlt], voteCountGte: 50)),
        Recipe(id: "biopic", title: "Biopic", family: .thematic,
               query: DiscoverQuery(genres: [Gid.drama, Gid.history], genreJoin: .or,
                                    keywords: [Kid.basedOnTrueStory], voteCountGte: 80)),
        Recipe(id: "mockumentary", title: "Mockumentary", family: .thematic,
               query: DiscoverQuery(genres: [Gid.comedy], keywords: [Kid.mockumentary], voteCountGte: 40)),
    ]

    /// Regional — gate **non-English** regions on `original_language`. `origin_country` is the *production*
    /// country, so it leaks English-language co-pros (a bare `crime + origin SE|NO|DK|FI|IS` pulls in von
    /// Trier/Refn dramas — Dogville, Dancer in the Dark, Only God Forgives — which are NOT Nordic noir).
    /// English-origin regions (British, Aussie) keep `origin_country` since language can't disambiguate them.
    public static let regional: [Recipe] = [
        Recipe(id: "nordic-noir", title: "Nordic Noir", family: .regional,
               query: DiscoverQuery(genres: [Gid.crime],
                                    originalLanguage: "sv|no|da|fi|is", voteCountGte: 30)),
        Recipe(id: "k-drama", title: "K-Drama", family: .regional,
               query: DiscoverQuery(mediaType: .tv, genres: [Gid.drama],
                                    originalLanguage: "ko", originCountry: ["KR"], voteCountGte: 50)),
        Recipe(id: "korean-thriller", title: "Korean Thriller", family: .regional,
               query: DiscoverQuery(genres: [Gid.thriller, Gid.crime], genreJoin: .or,
                                    originalLanguage: "ko", originCountry: ["KR"])),
        Recipe(id: "british-crime", title: "British Crime", family: .regional,
               query: DiscoverQuery(genres: [Gid.crime], originCountry: ["GB"], voteCountGte: 40)),
        Recipe(id: "spanish-thriller", title: "Spanish-language Thriller", family: .regional,
               query: DiscoverQuery(genres: [Gid.thriller], originalLanguage: "es", voteCountGte: 40)),
        Recipe(id: "french-cinema", title: "French Cinema", family: .regional,
               query: DiscoverQuery(originalLanguage: "fr", originCountry: ["FR"], voteCountGte: 60)),
        Recipe(id: "italian-cinema", title: "Italian Cinema", family: .regional,
               query: DiscoverQuery(originalLanguage: "it", originCountry: ["IT"], voteCountGte: 60)),
        Recipe(id: "latin-american", title: "Latin American", family: .regional,
               // language gates out US/Spain co-pros that share these origin countries.
               query: DiscoverQuery(originalLanguage: "es|pt",
                                    originCountry: ["MX", "AR", "BR", "CL", "CO"], voteCountGte: 30)),
        Recipe(id: "turkish-drama", title: "Turkish Drama", family: .regional,
               query: DiscoverQuery(mediaType: .tv, genres: [Gid.drama], originCountry: ["TR"])),
        Recipe(id: "j-horror", title: "J-Horror", family: .regional,
               query: DiscoverQuery(genres: [Gid.horror], originalLanguage: "ja", originCountry: ["JP"])),
    ]

    /// Primary-genre disambiguation (the Drama fix, Phase A) — Drama with the specific genres excluded.
    public static let disambiguation: [Recipe] = [
        Recipe(id: "pure-drama", title: "Pure Drama", family: .disambiguation,
               query: DiscoverQuery(genres: [Gid.drama],
                                    withoutGenres: [Gid.crime, Gid.mystery, Gid.thriller, Gid.horror],
                                    sortBy: "popularity.desc")),
    ]

    public static let all: [Recipe] = blended + thematic + regional + disambiguation

    public static func recipe(id: String) -> Recipe? { all.first { $0.id == id } }

    /// Curated recipe chips for the Explore rail (a readable subset of `all`, in browse order). Each
    /// recipe carries its own `query.mediaType`, so the list isn't scope-filtered.
    public static func exploreChips() -> [Recipe] {
        let curated = [
            "romantic-comedy", "crime-thriller", "action-thriller", "sci-fi-horror", "horror-comedy",
            "heist", "serial-killer", "spy-espionage", "superhero", "time-travel", "zombie",
            "nordic-noir", "k-drama", "british-crime", "korean-thriller", "pure-drama",
        ]
        return curated.compactMap { recipe(id: $0) }
    }

    /// `/config` override hook: overrides replace a built-in by id; unknown ids are appended. Used by the
    /// app to tune the catalog from RemoteConfig without an app release.
    public static func resolved(overrides: [Recipe] = []) -> [Recipe] {
        guard !overrides.isEmpty else { return all }
        var byID = [String: Recipe]()
        var order: [String] = []
        for recipe in all + overrides {
            if byID[recipe.id] == nil { order.append(recipe.id) }
            byID[recipe.id] = recipe   // override wins
        }
        return order.compactMap { byID[$0] }
    }
}
