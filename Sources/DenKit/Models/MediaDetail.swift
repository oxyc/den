import Foundation

public struct Genre: Identifiable, Hashable, Sendable {
    public let id: Int
    public let name: String
    public init(id: Int, name: String) { self.id = id; self.name = name }
}

/// A TMDB keyword (DT-A) — the title's free-tag vocabulary (`heist`, `serial killer`, …). Drives the
/// thematic recipes (by id) and grounds the classification pipeline (DT-C).
public struct Keyword: Identifiable, Hashable, Sendable {
    public let id: Int
    public let name: String
    public init(id: Int, name: String) { self.id = id; self.name = name }
}

public extension MediaDetail {
    /// Project to a `MediaItem` (poster-row shape) — used to render index-ANN "more like this" neighbors
    /// (DT-E), which arrive as ids and are resolved via detail.
    var asMediaItem: MediaItem {
        MediaItem(identifier: identifier, title: title, overview: overview, posterPath: posterPath,
                  backdropPath: backdropPath, voteAverage: voteAverage, releaseDate: releaseDate,
                  genreIDs: genres.map(\.id), adult: adult, voteCount: voteCount)
    }
}

/// One episode (series). Stills + synopses are always shown — no spoiler hiding
/// for future episodes either.
public struct Episode: Identifiable, Hashable, Sendable {
    public let id: TMDBID
    public let episodeNumber: Int
    public let seasonNumber: Int
    public let name: String
    public let overview: String
    public let stillPath: String?
    public let airDate: Date?
    public let runtime: Int?
    public let voteAverage: Double
    /// Whether `airDate` is den-atlas's release date (`SeriesAiring.applied`) rather than TMDB's, and the service
    /// it comes out on when atlas named one.
    public let release: Release?

    public struct Release: Hashable, Sendable {
        public let service: String?
    }

    public init(id: TMDBID, episodeNumber: Int, seasonNumber: Int, name: String,
                overview: String, stillPath: String?, airDate: Date?, runtime: Int?, voteAverage: Double,
                release: Release? = nil) {
        self.id = id
        self.episodeNumber = episodeNumber
        self.seasonNumber = seasonNumber
        self.name = name
        self.overview = overview
        self.stillPath = stillPath
        self.airDate = airDate
        self.runtime = runtime
        self.voteAverage = voteAverage
        self.release = release
    }

    /// This episode dated by den-atlas: out on `date`, on `service`.
    func releasing(on date: Date, service: String?) -> Episode {
        Episode(id: id, episodeNumber: episodeNumber, seasonNumber: seasonNumber, name: name, overview: overview,
                stillPath: stillPath, airDate: date, runtime: runtime, voteAverage: voteAverage,
                release: Release(service: service))
    }
}

/// A season summary (episodes filled in lazily when the season is opened).
public struct Season: Identifiable, Hashable, Sendable {
    public let id: TMDBID
    public let seasonNumber: Int
    public let name: String
    public let overview: String
    public let posterPath: String?
    public let episodeCount: Int
    public let airDate: Date?

    public init(id: TMDBID, seasonNumber: Int, name: String, overview: String,
                posterPath: String?, episodeCount: Int, airDate: Date?) {
        self.id = id
        self.seasonNumber = seasonNumber
        self.name = name
        self.overview = overview
        self.posterPath = posterPath
        self.episodeCount = episodeCount
        self.airDate = airDate
    }
}

/// Full detail for a movie or series (the rich detail page).
/// A streaming service a title is available on in the user's region (TMDB's `watch/providers`, powered by
/// JustWatch). We surface `flatrate` — watch-with-a-subscription (Netflix, Max, …) — not rent/buy.
public struct WatchProvider: Identifiable, Hashable, Sendable {
    public let id: Int            // TMDB provider id
    public let name: String       // "Netflix"
    public let logoPath: String?  // TMDB logo path, e.g. "/9A1JSVmSxsyaBK4SUFsYVqbAYfW.jpg"
    /// Other TMDB ids collapsed into this canonical service. Discovery must include these ids or a title
    /// available only through a regional/tier variant can disappear after following the provider handoff.
    public let variantIDs: Set<Int>
    public init(id: Int, name: String, logoPath: String?, variantIDs: Set<Int> = []) {
        self.id = id
        self.name = name
        self.logoPath = logoPath
        self.variantIDs = variantIDs
    }
}

public struct MediaDetail: Identifiable, Hashable, Sendable {
    public let identifier: MediaIdentifier
    public let title: String
    public let overview: String
    public let tagline: String?
    public let posterPath: String?
    public let backdropPath: String?
    public let voteAverage: Double
    public let voteCount: Int              // TMDB vote count — shown next to the rating so a score has weight
    public let releaseDate: Date?
    public let lastAirDate: Date?          // TV `last_air_date` — the end of the year range; nil for movies
    public let genres: [Genre]
    public let productionCountries: [String]   // display names, e.g. ["United States", "Sweden"]
    public let productionCountryCodes: [String] // ISO 3166-1, aligned with `productionCountries`
    public let runtime: Int?            // minutes (movie, or representative tv episode runtime)
    public let status: String?
    public let homepage: String?
    public let seasons: [Season]        // empty for movies
    /// TV `last_episode_to_air` — the newest episode that has actually aired. Episodes after it are TMDB's
    /// announced-but-unaired listings, which must not count towards "finished the series". nil for movies,
    /// shows with nothing aired yet, and details built without it.
    public let lastEpisodeToAir: EpisodeCoord?
    /// TMDB `next_episode_to_air`'s date: when the next announced episode is due. nil when nothing further is
    /// announced, which is the ordinary state of a finished series.
    public let nextEpisodeAirDate: Date?
    public let collectionID: Int?      // TMDB `belongs_to_collection` id (movies only) — drives franchise grouping
    public let originalLanguage: String?   // ISO 639-1 — drives the player's original-audio auto-pick (#4)
    public let adult: Bool                 // TMDB `adult` — pornographic; always filtered out of discovery
    public let spokenLanguages: [String]   // display names spoken in the title (vs the single original language)
    public let spokenLanguageCodes: [String] // ISO 639-1, aligned with `spokenLanguages`
    public let productionCompanies: [String]  // studios, e.g. ["A24", "Warner Bros."]
    public let networks: [String]          // TV networks, e.g. ["Netflix", "HBO"] — empty for movies
    /// TV `created_by`: the series' creators, one per person, none unnamed. Empty for movies. Series-level
    /// crew rarely names a director, so this is usually the only auteur credit a series has.
    public let creators: [CrewMember]
    public let budget: Int?                // movie budget in USD (0/nil = unknown)
    public let revenue: Int?               // movie box-office revenue in USD
    public let certification: String?      // age rating for the user's region, e.g. "PG-13" / "TV-MA"
    /// Every country's age rating TMDB has, by ISO 3166-1 code ("US": "R", "FI": "K-16"), for the parental limit.
    public let certifications: [String: String]
    public let watchProviders: [WatchProvider]   // where it streams in the user's region (TMDB/JustWatch flatrate)

    public var id: MediaIdentifier { identifier }
    public var mediaType: MediaType { identifier.mediaType }

    public var year: Int? { releaseDate.gregorianYear }
    /// The final air year of a series (nil for movies / still-airing shows without one).
    public var endYear: Int? { lastAirDate.gregorianYear }

    /// A lightweight summary (e.g. to seed a related-row or watchlist item).
    public var asItem: MediaItem {
        MediaItem(
            identifier: identifier, title: title, overview: overview,
            posterPath: posterPath, backdropPath: backdropPath,
            voteAverage: voteAverage, releaseDate: releaseDate,
            genreIDs: genres.map(\.id), originalLanguage: originalLanguage, adult: adult, voteCount: voteCount
        )
    }

    public init(identifier: MediaIdentifier, title: String, overview: String, tagline: String?,
                posterPath: String?, backdropPath: String?, voteAverage: Double, releaseDate: Date?,
                genres: [Genre], runtime: Int?, status: String?, homepage: String?, seasons: [Season],
                collectionID: Int? = nil, originalLanguage: String? = nil, adult: Bool = false,
                voteCount: Int = 0, productionCountries: [String] = [],
                productionCountryCodes: [String] = [], spokenLanguages: [String] = [],
                spokenLanguageCodes: [String] = [], productionCompanies: [String] = [], networks: [String] = [],
                budget: Int? = nil, revenue: Int? = nil, certification: String? = nil,
                lastAirDate: Date? = nil, watchProviders: [WatchProvider] = [],
                lastEpisodeToAir: EpisodeCoord? = nil, certifications: [String: String] = [:],
                nextEpisodeAirDate: Date? = nil, creators: [CrewMember] = []) {
        self.nextEpisodeAirDate = nextEpisodeAirDate
        self.creators = creators
        self.lastEpisodeToAir = lastEpisodeToAir
        self.certifications = certifications
        self.watchProviders = watchProviders
        self.lastAirDate = lastAirDate
        self.collectionID = collectionID
        self.originalLanguage = originalLanguage
        self.adult = adult
        self.voteCount = voteCount
        self.productionCountries = productionCountries
        self.productionCountryCodes = productionCountryCodes
        self.spokenLanguages = spokenLanguages
        self.spokenLanguageCodes = spokenLanguageCodes
        self.productionCompanies = productionCompanies
        self.networks = networks
        self.budget = budget
        self.revenue = revenue
        self.certification = certification
        self.identifier = identifier
        self.title = title
        self.overview = overview
        self.tagline = tagline
        self.posterPath = posterPath
        self.backdropPath = backdropPath
        self.voteAverage = voteAverage
        self.releaseDate = releaseDate
        self.genres = genres
        self.runtime = runtime
        self.status = status
        self.homepage = homepage
        self.seasons = seasons
    }

    /// Copy this immutable detail while replacing its region-scoped provider projection.
    public func replacingWatchProviders(_ providers: [WatchProvider]) -> MediaDetail {
        MediaDetail(
            identifier: identifier, title: title, overview: overview, tagline: tagline,
            posterPath: posterPath, backdropPath: backdropPath, voteAverage: voteAverage,
            releaseDate: releaseDate, genres: genres, runtime: runtime, status: status,
            homepage: homepage, seasons: seasons, collectionID: collectionID,
            originalLanguage: originalLanguage, adult: adult, voteCount: voteCount,
            productionCountries: productionCountries, productionCountryCodes: productionCountryCodes,
            spokenLanguages: spokenLanguages, spokenLanguageCodes: spokenLanguageCodes,
            productionCompanies: productionCompanies, networks: networks, budget: budget,
            revenue: revenue, certification: certification, lastAirDate: lastAirDate,
            watchProviders: providers, lastEpisodeToAir: lastEpisodeToAir,
            certifications: certifications, nextEpisodeAirDate: nextEpisodeAirDate, creators: creators
        )
    }
}

/// TMDB↔IMDb bridge result. `imdb` is legitimately absent for many titles → nil,
/// never an error.
public struct ExternalIDs: Hashable, Sendable {
    public let imdb: IMDbID?
    public init(imdb: IMDbID?) { self.imdb = imdb }
}
