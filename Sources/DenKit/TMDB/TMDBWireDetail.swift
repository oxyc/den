import Foundation

/// TMDB detail, credits and watch-provider wire types. Split from `TMDBWire.swift`, which keeps
/// paging, list items and multi-search — the file and the enum had both outgrown their limits.
extension TMDBWire {
    // MARK: Detail

    struct GenreDTO: Decodable { let id: Int; let name: String }
    /// TMDB `networks`/`production_companies` — display names without a portable locale code.
    struct NamedDTO: Decodable { let name: String }
    struct CountryDTO: Decodable { let iso31661: String; let name: String }
    /// TMDB `spoken_languages[]`; preserve the ISO code so presentation can localize the display name.
    struct SpokenLanguageDTO: Decodable { let englishName: String?; let iso6391: String? }
    /// Movie `release_dates` append: per-country certifications.
    struct ReleaseDatesAppend: Decodable {
        let results: [CountryReleases]
        struct CountryReleases: Decodable {
            let iso31661: String
            let releaseDates: [ReleaseDate]
            struct ReleaseDate: Decodable { let certification: String }
        }
    }
    /// TV `content_ratings` append: per-country ratings.
    struct ContentRatingsAppend: Decodable {
        let results: [Rating]
        struct Rating: Decodable { let iso31661: String; let rating: String }
    }

    /// `watch/providers` append: per-country streaming availability (JustWatch data, surfaced by TMDB).
    struct WatchProvidersAppend: Decodable {
        let results: [String: Region]
        struct Region: Decodable { let flatrate: [Provider]? }   // subscription streaming (rent/buy ignored)
        struct Provider: Decodable {
            let providerId: Int
            let providerName: String
            let logoPath: String?
            let displayPriority: Int?
        }
    }

    /// `/watch/providers/{movie|tv}` — the region's service *directory* (not a title's availability).
    struct WatchProviderList: Decodable {
        let results: [Entry]
        struct Entry: Decodable {
            let providerId: Int
            let providerName: String
            let logoPath: String?
            /// The GLOBAL prominence hint. Sorting a country's picker by this puts services in the order they
            /// matter worldwide, not in that country — Viaplay outranks nothing globally but leads in Sweden.
            let displayPriority: Int?
            /// Country → prominence. TMDB ships this on every entry, so one request for the global list
            /// already carries every market's ordering. Preferred over `displayPriority` when the country
            /// is known (SVC-2), which is exactly when a picker is being sorted.
            let displayPriorities: [String: Int]?
        }
    }

    /// `/watch/providers/regions` — the 139 countries a directory can be fetched for (SVC-2).
    struct WatchRegionList: Decodable {
        let results: [Entry]
        struct Entry: Decodable {
            let iso31661: String
            let englishName: String
            let nativeName: String?
        }
    }

    /// Region entries → `WatchRegion`, dropping anything that can't name a country. A malformed entry must
    /// cost that one row, not the whole list.
    static func regions(_ list: WatchRegionList) -> [WatchRegion] {
        list.results.compactMap { WatchRegion(code: $0.iso31661, name: $0.englishName) }
            .sorted()
    }

    /// Directory entries → `WatchService`, collapsing tier/channel variants ("Netflix Standard with Ads",
    /// "Max Amazon Channel") onto the primary service via the same `canonicalProviderName` rule the per-title
    /// row uses — so the picker lists "Netflix" once, not four near-duplicates.
    ///
    /// `region` picks the prominence to sort by. TMDB's flat `display_priority` is a *global* hint, so
    /// sorting a country's picker by it lists services in worldwide order — the local ones people actually
    /// subscribe to sink below globals they don't. `display_priorities[<CC>]` is that country's own ordering,
    /// and it rides along on the same response, so preferring it costs no extra request.
    static func services(_ list: WatchProviderList, mediaType: MediaType,
                         region: String? = nil) -> [WatchService] {
        let country = region?.uppercased()
        // Gather every id per canonical service first, so the winner can carry the others as variants — a
        // saved pick referring to a folded variant must still resolve.
        var idsByCanonical: [String: Set<Int>] = [:]
        var byCanonical: [String: WatchService] = [:]
        for entry in list.results {
            let key = canonicalProviderName(entry.providerName)
            let local = country.flatMap { entry.displayPriorities?[$0] }
            let priority = local ?? entry.displayPriority ?? .max
            idsByCanonical[key, default: []].insert(entry.providerId)
            // Keep the most prominent variant's identity — that's the one whose name/logo users recognise.
            if let existing = byCanonical[key], existing.displayPriority <= priority { continue }
            byCanonical[key] = WatchService(id: entry.providerId, name: entry.providerName,
                                           logoPath: entry.logoPath, displayPriority: priority,
                                           mediaTypes: [mediaType])
        }
        return byCanonical.map { key, service in
            WatchService(id: service.id, name: service.name, logoPath: service.logoPath,
                         displayPriority: service.displayPriority, mediaTypes: service.mediaTypes,
                         variantIDs: (idsByCanonical[key] ?? []).subtracting([service.id]))
        }
        .sorted { ($0.displayPriority, $0.name) < ($1.displayPriority, $1.name) }
    }

    /// The `watch/providers` append decoded on its own — its JSON key has a slash, so it can't be a plain
    /// property on the big detail structs; pulled from the same response bytes with an explicit CodingKey.
    struct WatchProvidersWrapper: Decodable {
        let watchProviders: WatchProvidersAppend?
        enum CodingKeys: String, CodingKey { case watchProviders = "watch/providers" }
    }

    /// Every country's first non-empty certification, by uppercased ISO code.
    static func certificationsByCountry(_ byCountry: [(iso: String, cert: String)]) -> [String: String] {
        var all: [String: String] = [:]
        for entry in byCountry where !entry.cert.isEmpty && all[entry.iso.uppercased()] == nil {
            all[entry.iso.uppercased()] = entry.cert
        }
        return all
    }

    /// Pick the age certification for `region` (uppercased), falling back to US, then the first non-empty.
    static func pickCertification(_ byCountry: [(iso: String, cert: String)], region: String?) -> String? {
        let nonEmpty = byCountry.filter { !$0.cert.isEmpty }
        let wanted = region?.uppercased()
        return nonEmpty.first(where: { $0.iso.uppercased() == wanted })?.cert
            ?? nonEmpty.first(where: { $0.iso.uppercased() == "US" })?.cert
            ?? nonEmpty.first?.cert
    }

    struct MovieDetail: Decodable {
        let id: TMDBID
        /// Movie details carry the IMDb bridge at the top level; no `external_ids` append is needed.
        let imdbId: String?
        let title: String
        let overview: String
        let tagline: String?
        let posterPath: String?
        let backdropPath: String?
        let voteAverage: Double
        let voteCount: Int?
        let releaseDate: String?
        let genres: [GenreDTO]
        let productionCountries: [CountryDTO]?
        let runtime: Int?
        let status: String?
        let homepage: String?
        let originalLanguage: String?
        let spokenLanguages: [SpokenLanguageDTO]?
        let productionCompanies: [NamedDTO]?
        let budget: Int?
        let revenue: Int?
        let releaseDates: ReleaseDatesAppend?     // append_to_response=release_dates
        let belongsToCollection: CollectionRef?   // null when the movie isn't part of a franchise
        let adult: Bool?

        struct CollectionRef: Decodable { let id: Int }

        func toDetail(region: String?, watchProviders: [WatchProvider] = []) -> MediaDetail {
            // A country lists one release per type (theatrical, digital, …): the strictest rating the limit can place
            // counts, else the first one given, so an unrated digital release can't hide a theatrical R.
            let byCountry = (releaseDates?.results ?? []).map { country in
                (country.iso31661,
                 ParentalRatings.strictest(country.releaseDates.map(\.certification), country: country.iso31661) ?? "")
            }
            let cert = TMDBWire.pickCertification(byCountry, region: region)
            return MediaDetail(
                identifier: MediaIdentifier(id: id, mediaType: .movie),
                title: title, overview: overview, tagline: tagline?.isEmpty == true ? nil : tagline,
                posterPath: posterPath, backdropPath: backdropPath, voteAverage: voteAverage,
                releaseDate: TMDBDate.parse(releaseDate), genres: genres.map { Genre(id: $0.id, name: $0.name) },
                runtime: runtime, status: status, homepage: homepage?.isEmpty == true ? nil : homepage,
                seasons: [], collectionID: belongsToCollection?.id, originalLanguage: originalLanguage,
                adult: adult ?? false,
                voteCount: voteCount ?? 0, productionCountries: (productionCountries ?? []).map(\.name),
                productionCountryCodes: (productionCountries ?? []).map(\.iso31661),
                spokenLanguages: (spokenLanguages ?? []).compactMap(\.englishName),
                spokenLanguageCodes: (spokenLanguages ?? []).compactMap {
                    $0.englishName == nil ? nil : ($0.iso6391 ?? "")
                },
                productionCompanies: (productionCompanies ?? []).map(\.name),
                budget: (budget ?? 0) > 0 ? budget : nil, revenue: (revenue ?? 0) > 0 ? revenue : nil,
                certification: cert, watchProviders: watchProviders,
                certifications: TMDBWire.certificationsByCountry(byCountry))
        }
    }

    struct SeasonDTO: Decodable {
        let id: TMDBID
        let seasonNumber: Int
        let name: String
        let overview: String
        let posterPath: String?
        let episodeCount: Int
        let airDate: String?

        func toSeason() -> Season {
            Season(id: id, seasonNumber: seasonNumber, name: name, overview: overview,
                   posterPath: posterPath, episodeCount: episodeCount, airDate: TMDBDate.parse(airDate))
        }
    }

    struct TVDetail: Decodable {
        let id: TMDBID
        /// Series expose IMDb only through `append_to_response=external_ids`.
        let externalIds: ExternalIDsResponse?
        let name: String
        let overview: String
        let tagline: String?
        let posterPath: String?
        let backdropPath: String?
        let voteAverage: Double
        let voteCount: Int?
        let firstAirDate: String?
        let lastAirDate: String?
        let genres: [GenreDTO]
        let productionCountries: [CountryDTO]?
        let episodeRunTime: [Int]?
        let status: String?
        let homepage: String?
        let originalLanguage: String?
        let spokenLanguages: [SpokenLanguageDTO]?
        let productionCompanies: [NamedDTO]?
        let networks: [NamedDTO]?
        let contentRatings: ContentRatingsAppend?     // append_to_response=content_ratings
        let seasons: [SeasonDTO]
        let lastEpisodeToAir: EpisodeRef?
        /// TMDB's `next_episode_to_air`: the episode announced but not yet out, with the date it is due. Knowing
        /// that date is what lets a caught-up series be left alone until there is actually something to show.
        let nextEpisodeToAir: EpisodeRef?
        let createdBy: [CreatorDTO]?

        struct EpisodeRef: Decodable { let seasonNumber: Int; let episodeNumber: Int; let airDate: String? }

        func toDetail(region: String?, watchProviders: [WatchProvider] = []) -> MediaDetail {
            let byCountry = (contentRatings?.results ?? []).map { ($0.iso31661, $0.rating) }
            let cert = TMDBWire.pickCertification(byCountry, region: region)
            return MediaDetail(
                identifier: MediaIdentifier(id: id, mediaType: .tv),
                title: name, overview: overview, tagline: tagline?.isEmpty == true ? nil : tagline,
                posterPath: posterPath, backdropPath: backdropPath, voteAverage: voteAverage,
                releaseDate: TMDBDate.parse(firstAirDate), genres: genres.map { Genre(id: $0.id, name: $0.name) },
                runtime: episodeRunTime?.first, status: status,
                homepage: homepage?.isEmpty == true ? nil : homepage,
                seasons: seasons.map { $0.toSeason() }, originalLanguage: originalLanguage,
                voteCount: voteCount ?? 0, productionCountries: (productionCountries ?? []).map(\.name),
                productionCountryCodes: (productionCountries ?? []).map(\.iso31661),
                spokenLanguages: (spokenLanguages ?? []).compactMap(\.englishName),
                spokenLanguageCodes: (spokenLanguages ?? []).compactMap {
                    $0.englishName == nil ? nil : ($0.iso6391 ?? "")
                },
                productionCompanies: (productionCompanies ?? []).map(\.name),
                networks: (networks ?? []).map(\.name), certification: cert,
                lastAirDate: TMDBDate.parse(lastAirDate), watchProviders: watchProviders,
                lastEpisodeToAir: lastEpisodeToAir.map {
                    EpisodeCoord(season: $0.seasonNumber, episode: $0.episodeNumber)
                },
                certifications: TMDBWire.certificationsByCountry(byCountry),
                nextEpisodeAirDate: nextEpisodeToAir.flatMap { TMDBDate.parse($0.airDate) },
                creators: creators)
        }
    }

    struct EpisodeDTO: Decodable {
        let id: TMDBID
        let episodeNumber: Int
        let seasonNumber: Int
        let name: String
        let overview: String
        let stillPath: String?
        let airDate: String?
        let runtime: Int?
        let voteAverage: Double

        func toEpisode() -> Episode {
            Episode(id: id, episodeNumber: episodeNumber, seasonNumber: seasonNumber, name: name,
                    overview: overview, stillPath: stillPath, airDate: TMDBDate.parse(airDate),
                    runtime: runtime, voteAverage: voteAverage)
        }
    }

    struct SeasonDetail: Decodable {
        let episodes: [EpisodeDTO]
    }

    // MARK: Credits

    struct CastDTO: Decodable {
        let id: TMDBID
        let name: String
        let character: String?
        let profilePath: String?
        let order: Int?
    }
    struct CrewDTO: Decodable {
        let id: TMDBID
        let name: String
        let job: String
        let department: String?
        let profilePath: String?
    }
    struct CreditsResponse: Decodable {
        let cast: [CastDTO]
        let crew: [CrewDTO]

        func toCredits() -> Credits {
            Credits(
                cast: cast.map { CastMember(id: $0.id, name: $0.name, character: $0.character ?? "",
                                            profilePath: $0.profilePath, order: $0.order ?? .max) },
                crew: crew.map { CrewMember(id: $0.id, name: $0.name, job: $0.job,
                                            department: $0.department ?? "", profilePath: $0.profilePath) }
            )
        }
    }

    // MARK: Keywords (DT-A)

    struct KeywordDTO: Decodable { let id: Int; let name: String }

    /// `/{movie,tv}/{id}/keywords` — movies key the list `keywords`, TV keys it `results`. One DTO decodes
    /// both so the client doesn't branch on media type.
    struct KeywordsResponse: Decodable {
        let keywords: [KeywordDTO]
        private enum CodingKeys: String, CodingKey { case keywords, results }
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if let movie = try container.decodeIfPresent([KeywordDTO].self, forKey: .keywords) {
                keywords = movie
            } else {
                keywords = try container.decodeIfPresent([KeywordDTO].self, forKey: .results) ?? []
            }
        }
    }

    // MARK: Videos (trailers)

    struct VideosResponse: Decodable {
        let results: [Video]
        struct Video: Decodable {
            let key: String
            let site: String
            let type: String
            let official: Bool?
            /// TMDB's reported YouTube resolution (360/480/720/1080/2160). Absent on older entries.
            let size: Int?
            let iso6391: String?
            /// Kept as the raw ISO-8601 string: it sorts chronologically as text, so the tiebreak needs no
            /// date parsing and can't break when TMDB's field format differs from the decoder's strategy.
            let publishedAt: String?
        }

        /// The best YouTube trailer key, RANKED rather than first-match.
        ///
        /// The previous version took whichever entry happened to come first in TMDB's arbitrary order, so a
        /// 480p upload could beat a 1080p one for the same film. `size` is TMDB's own record of the YouTube
        /// resolution, and it is the single biggest lever on how a trailer looks on a 4K panel — the
        /// downloader can only ever serve what the source has.
        ///
        /// Order of preference: a real Trailer over a Teaser over anything else; official over fan uploads;
        /// then the highest resolution; then the newest (a re-cut trailer usually supersedes the first one).
        var bestYouTubeTrailerKey: String? {
            results
                .filter { $0.site == "YouTube" }
                .max { Self.rank($0) < Self.rank($1) }?
                .key
        }

        /// Sortable rank — higher wins. Kind dominates resolution: a 1080p teaser is still a teaser, and
        /// showing the teaser when a full trailer exists is the wrong call however sharp it is.
        struct Rank: Comparable {
            let kind: Int
            let official: Int
            let resolution: Int
            let published: String
            static func < (a: Rank, b: Rank) -> Bool {
                (a.kind, a.official, a.resolution, a.published)
                    < (b.kind, b.official, b.resolution, b.published)
            }
        }

        static func rank(_ video: Video) -> Rank {
            let kind: Int
            switch video.type {
            case "Trailer": kind = 2
            case "Teaser": kind = 1
            default: kind = 0
            }
            // Cap the resolution term: above 1080p YouTube only serves VP9/AV1, which the downloader won't
            // take (no hardware decode on the device), so a 2160 entry is worth no more than a 1080 one.
            let resolution = min(video.size ?? 0, 1080)
            return Rank(kind: kind, official: video.official == true ? 1 : 0,
                        resolution: resolution, published: video.publishedAt ?? "")
        }
    }

    // MARK: Person + combined credits

    struct PersonDetail: Decodable {
        let id: TMDBID
        let name: String
        let biography: String
        let profilePath: String?
        let knownForDepartment: String?
        let birthday: String?
        let placeOfBirth: String?

        func toPerson() -> Person {
            Person(id: id, name: name, biography: biography, profilePath: profilePath,
                   knownForDepartment: knownForDepartment, birthday: TMDBDate.parse(birthday),
                   placeOfBirth: placeOfBirth)
        }
    }

    struct CombinedCreditDTO: Decodable {
        let id: TMDBID
        let mediaType: String
        let title: String?
        let name: String?
        let overview: String?
        let posterPath: String?
        let backdropPath: String?
        let voteAverage: Double?
        let voteCount: Int?
        let popularity: Double?
        var adult: Bool?
        let episodeCount: Int?
        let releaseDate: String?
        let firstAirDate: String?
        let character: String?
        let job: String?
        let department: String?

        /// Notability rank for actor expansion: the geometric mean of trending `popularity` and cumulative
        /// `vote_count`. Popularity alone lets a popular *title* with a minor role (a 4-episode early TV part)
        /// outrank iconic films; folding in vote_count (a stabler fame signal) fixes that while still letting a
        /// brand-new release surface. Falls back to popularity when vote_count is unknown.
        var notability: Double { ((popularity ?? 0) * max(1, Double(voteCount ?? 0))).squareRoot() }

        /// Talk-show / award "Self" spots and one-off TV guest appearances — noise in a "notable films" list
        /// (the title's popularity is high, but the person's role is a cameo).
        var isSelfOrGuestSpot: Bool {
            if let role = character?.lowercased(),
               role == "self" || role.hasPrefix("self ") || role.hasPrefix("self-")
                || role == "himself" || role == "herself" || role == "themselves" { return true }
            if mediaType == "tv", let episodes = episodeCount, episodes < 3 { return true }
            return false
        }

        func toEntry() -> FilmographyEntry? {
            let type: MediaType
            let displayTitle: String
            let date: String?
            switch mediaType {
            case "movie": type = .movie; displayTitle = title ?? ""; date = releaseDate
            case "tv": type = .tv; displayTitle = name ?? ""; date = firstAirDate
            default: return nil
            }
            let item = MediaItem.fromTMDB(id, type, title: displayTitle, fields: TMDBItemFields(
                overview: overview, posterPath: posterPath, backdropPath: backdropPath,
                voteAverage: voteAverage, voteCount: voteCount, date: date, adult: adult ?? false))
            // Cast entries carry a character → "Acting"; crew entries carry their department.
            let dept = character != nil ? "Acting" : (department ?? "Crew")
            return FilmographyEntry(item: item, role: character ?? job ?? "", department: dept)
        }
    }

    struct CombinedCreditsResponse: Decodable {
        let cast: [CombinedCreditDTO]
        let crew: [CombinedCreditDTO]
    }
}
