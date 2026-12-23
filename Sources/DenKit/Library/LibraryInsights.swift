import Foundation

/// IDF-style rarity weights per genre (DT-A — the "Drama is too broad" fix). Broad genres that co-occur
/// with almost everything (Drama, Comedy) are down-weighted; rare/specific ones (Crime, Western,
/// Documentary, War) up-weighted, so a Crime+Drama title leans **Crime**. Heuristic priors over TMDB genre
/// prevalence — superseded by the pre-computed `primaryGenre` (DT-E) once a title is indexed.
public enum GenreRarity {
    private static let weights: [Int: Double] = [
        18: 0.50,   // Drama (most common)
        35: 0.65,   // Comedy
        28: 0.85,   // Action
        53: 0.90,   // Thriller
        12: 1.00,   // Adventure
        10749: 1.00, // Romance
        878: 1.10,  // Science Fiction
        14: 1.15,   // Fantasy
        10751: 1.15, // Family
        27: 1.20,   // Horror
        16: 1.20,   // Animation
        9648: 1.25, // Mystery
        80: 1.35,   // Crime
        99: 1.45,   // Documentary
        36: 1.45,   // History
        10402: 1.55, // Music
        10752: 1.55, // War
        37: 1.85,   // Western (rarest)
    ]
    /// Rarity weight for a genre id (1.0 for unknown ids — neutral).
    public static func weight(_ id: Int) -> Double { weights[id] ?? 1.0 }
}

/// Derives taste signals from the library (M4-06 personalization). Pure + tested —
/// drives the "Because you watch …" genre rows under Movies/Series.
public enum LibraryInsights {
    /// The genre ids the user gravitates to for a media type, most-preferred first. Per-record reaction/
    /// status weight (love +3 … dislike −2) is multiplied by the genre's **IDF rarity** (DT-A) so common
    /// genres (Drama/Comedy) don't crowd out the specific ones the user actually distinguishes. Genres with
    /// a net-positive score win; ties break by lower id (deterministic). Only active records of the
    /// requested media type count.
    /// `primaryGenre` resolves a title's tmdb id → its pre-computed **primary** genre from the taxonomy index
    /// (DT-E); when it returns a genre that one authoritative genre is scored (kills the Drama-pollution bug),
    /// and when it returns nil the title **falls back** to the IDF-weighted Phase-A heuristic over its TMDB
    /// genres. Default resolver = always-nil, so callers without an index get the original behavior.
    /// Convenience overload: resolve the primary genre from a snapshot of the labels `AtlasIndex` has
    /// fetched, so callers don't re-write the `labels[…]?.primaryGenre.flatMap { GenreCatalog.id(named:) }`
    /// closure. An empty snapshot ⇒ the IDF fallback, which is also what an unreachable atlas gives.
    public static func topGenres(_ records: [LibraryRecord], labels: [MediaIdentifier: IndexRecord],
                                 mediaType: MediaType, limit: Int = 4) -> [Int] {
        topGenres(records, mediaType: mediaType, limit: limit) { tmdbID in
            let identifier = MediaIdentifier(id: TMDBID(tmdbID), mediaType: mediaType)
            guard let label = labels[identifier]?.primaryGenre else { return nil }
            return GenreCatalog.id(named: label, mediaType)
        }
    }

    /// The genres Home's category tail leads with, per media type. The index's primary-genre label outranks the
    /// record's own genre ids where a client has an index (Apple TV); a client without one (iPhone) passes none
    /// and ranks by the ids alone, which is the same rule with nothing to override it.
    public static func homeGenres(_ records: [LibraryRecord],
                                  labels: [MediaIdentifier: IndexRecord] = [:]) -> [MediaType: [Int]] {
        [MediaType.movie, .tv].reduce(into: [:]) { result, type in
            result[type] = topGenres(records, labels: labels, mediaType: type, limit: 3)
        }
    }

    public static func topGenres(_ records: [LibraryRecord], mediaType: MediaType, limit: Int = 4,
                                 primaryGenre resolve: (Int) -> Int? = { _ in nil }) -> [Int] {
        var score: [Int: Double] = [:]
        for record in records where record.isActive && record.id.mediaType == mediaType {
            let weight = weight(of: record)
            guard weight != 0 else { continue }
            if let indexed = resolve(record.id.id.rawValue) {
                score[indexed, default: 0] += Double(weight) * GenreRarity.weight(indexed)   // authoritative primary
            } else {
                for genre in record.genreIDs { score[genre, default: 0] += Double(weight) * GenreRarity.weight(genre) }  // fallback
            }
        }
        return score
            .filter { $0.value > 0 }
            .sorted { ($0.value, Double(-$0.key)) > ($1.value, Double(-$1.key)) }
            .prefix(limit)
            .map(\.key)
    }

    /// The single most-specific genre of a title (DT-A Drama fix) — the highest-IDF-rarity genre among the
    /// title's ids. A Crime+Drama title → Crime. The Phase-A primary-genre heuristic; the indexed
    /// `primaryGenre` (DT-E) supersedes it once available.
    public static func primaryGenre(_ genreIDs: [Int]) -> Int? {
        genreIDs.reduce(nil as Int?) { best, id in
            guard let best else { return id }
            return GenreRarity.weight(id) > GenreRarity.weight(best) ? id : best
        }
    }

    private static func weight(of record: LibraryRecord) -> Int {
        var weight = 0
        switch record.reaction.value {
        case .love: weight += 3
        case .like: weight += 2
        case .seen: weight += 1
        case .dislike: weight -= 2
        case nil: break
        }
        switch record.status.value {
        case .watched: weight += 2
        case .inProgress, .watchlist: weight += 1
        case .none: break
        }
        return weight
    }
}
