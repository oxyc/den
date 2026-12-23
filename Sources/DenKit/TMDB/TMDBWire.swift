import Foundation

/// The non-identity TMDB wire fields (artwork, rating, date, and discovery metadata) grouped so the
/// movie / tv / multi / credits decoders share one wiring instead of rebuilding an 8-argument call.
struct TMDBItemFields {
    var overview: String?
    var posterPath: String?
    var backdropPath: String?
    var voteAverage: Double?
    var voteCount: Int?
    var date: String?
    var genreIDs: [Int] = []
    var originalLanguage: String?
    var popularity: Double = 0
    var adult: Bool = false
}

extension MediaItem {
    /// Build a `MediaItem` from TMDB wire fields — one place for the wiring the movie / tv / multi /
    /// credits decoders each rebuilt (the "updated the movie branch, forgot the tv branch" class).
    /// The caller resolves the movie-vs-tv fields (title-or-name, releaseDate-or-firstAirDate); this parses
    /// the date and fills the rest.
    static func fromTMDB(_ id: TMDBID, _ mediaType: MediaType, title: String, fields: TMDBItemFields) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id: id, mediaType: mediaType),
                  title: title, overview: fields.overview ?? "", posterPath: fields.posterPath,
                  backdropPath: fields.backdropPath, voteAverage: fields.voteAverage ?? 0,
                  releaseDate: TMDBDate.parse(fields.date), genreIDs: fields.genreIDs,
                  originalLanguage: fields.originalLanguage, popularity: fields.popularity, adult: fields.adult,
                  voteCount: fields.voteCount)
    }
}

/// Wire DTOs mirroring TMDB JSON, decoded with `JSONDecoder.tmdb` (snake→camel),
/// then mapped to the domain models the app consumes. Required fields are
/// **non-optional** so a dropped/renamed upstream key throws `DecodingError`
/// immediately (TESTING §5 — fail loud on drift). Truly-optional fields (poster,
/// dates) stay optional because TMDB legitimately omits them.
enum TMDBWire {

    // MARK: Paging

    /// Decodes `T` or, on any per-element failure, captures `nil` — so a single drifted/null
    /// row can't blank an entire grid. The array decode itself never throws.
    struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: any Decoder) throws { value = try? T(from: decoder) }
    }

    struct Paged<Result: Decodable>: Decodable {
        let page: Int
        let totalPages: Int
        let results: [Result]

        enum CodingKeys: String, CodingKey { case page, totalPages, results }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            page = (try? c.decode(Int.self, forKey: .page)) ?? 1
            totalPages = (try? c.decode(Int.self, forKey: .totalPages)) ?? 1
            // Per-element lossy decode: drop the broken rows, keep the rest of the grid.
            results = (try c.decode([Lossy<Result>].self, forKey: .results)).compactMap(\.value)
        }
    }

    // MARK: List items (movies vs series differ in key names)

    struct MovieListItem: Decodable {
        let id: TMDBID
        let title: String
        // overview/voteAverage are tolerated as missing/null — TMDB nulls them on some rows,
        // and a missing rating shouldn't drop an otherwise-valid title from the grid.
        let overview: String?
        let posterPath: String?
        let backdropPath: String?
        let voteAverage: Double?
        let voteCount: Int?
        let releaseDate: String?
        let genreIds: [Int]?
        let originalLanguage: String?
        let popularity: Double?
        let adult: Bool?

        func toItem() -> MediaItem {
            .fromTMDB(id, .movie, title: title, fields: TMDBItemFields(
                overview: overview, posterPath: posterPath, backdropPath: backdropPath,
                voteAverage: voteAverage, voteCount: voteCount, date: releaseDate, genreIDs: genreIds ?? [],
                originalLanguage: originalLanguage, popularity: popularity ?? 0, adult: adult ?? false))
        }
    }

    /// `/collection/{id}` — a movie franchise: its display name + member films (`parts`).
    struct CollectionResponse: Decodable {
        let name: String
        let parts: [MovieListItem]
    }

    struct TVListItem: Decodable {
        let id: TMDBID
        let name: String
        let overview: String?
        let posterPath: String?
        let backdropPath: String?
        let voteAverage: Double?
        let voteCount: Int?
        let firstAirDate: String?
        let genreIds: [Int]?
        let originalLanguage: String?
        let popularity: Double?

        func toItem() -> MediaItem {
            .fromTMDB(id, .tv, title: name, fields: TMDBItemFields(
                overview: overview, posterPath: posterPath, backdropPath: backdropPath,
                voteAverage: voteAverage, voteCount: voteCount, date: firstAirDate, genreIDs: genreIds ?? [],
                originalLanguage: originalLanguage, popularity: popularity ?? 0))
        }
    }

    /// The ordinary `/{movie,tv}/{id}` body projected directly into a poster card. Unlike `MovieDetail` /
    /// `TVDetail`, this intentionally ignores seasons, companies, networks and every appended subresource.
    /// Atlas/search hydration needs artwork and card metadata, not the title page's provider directory.
    struct CardDetail: Decodable {
        let id: TMDBID
        let title: String?
        let name: String?
        let overview: String?
        let posterPath: String?
        let backdropPath: String?
        let voteAverage: Double?
        let voteCount: Int?
        let releaseDate: String?
        let firstAirDate: String?
        let genres: [GenreDTO]?
        let originalLanguage: String?
        let popularity: Double?
        let adult: Bool?
        /// A movie's franchise; absent for a series and for a movie in none.
        let belongsToCollection: MovieDetail.CollectionRef?

        func toItem(_ mediaType: MediaType) -> MediaItem {
            .fromTMDB(id, mediaType, title: mediaType == .movie ? title ?? "" : name ?? "", fields: .init(
                overview: overview, posterPath: posterPath, backdropPath: backdropPath,
                voteAverage: voteAverage, voteCount: voteCount,
                date: mediaType == .movie ? releaseDate : firstAirDate,
                genreIDs: (genres ?? []).map(\.id), originalLanguage: originalLanguage,
                popularity: popularity ?? 0, adult: adult ?? false
            ))
        }
    }

    // MARK: Multi-search (discriminated by media_type)

    struct MultiItem: Decodable {
        let mediaType: String
        let id: TMDBID
        // movie/tv
        let title: String?
        let name: String?
        let overview: String?
        let posterPath: String?
        let backdropPath: String?
        let voteAverage: Double?
        let voteCount: Int?
        let releaseDate: String?
        let firstAirDate: String?
        // person
        let profilePath: String?
        let knownForDepartment: String?
        let adult: Bool?

        func toSearchItem() -> SearchItem? {
            switch mediaType {
            case "movie":
                return .media(.fromTMDB(id, .movie, title: title ?? "", fields: TMDBItemFields(
                    overview: overview, posterPath: posterPath, backdropPath: backdropPath,
                    voteAverage: voteAverage, voteCount: voteCount, date: releaseDate, adult: adult ?? false)))
            case "tv":
                return .media(.fromTMDB(id, .tv, title: name ?? "", fields: TMDBItemFields(
                    overview: overview, posterPath: posterPath, backdropPath: backdropPath,
                    voteAverage: voteAverage, voteCount: voteCount, date: firstAirDate)))
            case "person":
                return .person(Person(
                    id: id, name: name ?? "", biography: "", profilePath: profilePath,
                    knownForDepartment: knownForDepartment, birthday: nil, placeOfBirth: nil))
            default:
                return nil   // unknown media_type → skip, don't fail the page
            }
        }
    }
}
