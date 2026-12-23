import Foundation

/// A ratings provider the UI can show. TMDB ships with every catalog response; the other three come
/// from OMDb (BYO key) and so are per-title. Cards show at most the highest-priority enabled source
/// they have data for; the detail page shows every enabled + available source.
public enum RatingSource: String, CaseIterable, Sendable, Hashable {
    case imdb, tmdb, rottenTomatoes, metacritic

    public var displayName: String {
        switch self {
        case .imdb: return "IMDb"
        case .tmdb: return "TMDB"
        case .rottenTomatoes: return "Rotten Tomatoes"
        case .metacritic: return "Metacritic"
        }
    }

    /// A short token for the inline detail chips (the full name is too wide beside the score).
    public var shortName: String {
        switch self {
        case .imdb: return "IMDb"
        case .tmdb: return "TMDB"
        case .rottenTomatoes: return "RT"
        case .metacritic: return "MC"
        }
    }

    /// Display / selection order: IMDb, TMDB, Rotten Tomatoes, Metacritic. Also the card priority —
    /// the first enabled + available source wins.
    public static let byPriority: [RatingSource] = [.imdb, .tmdb, .rottenTomatoes, .metacritic]

    /// The one score a poster card shows, and which source it is from.
    public struct CardScore: Equatable, Sendable {
        public let source: RatingSource
        public let value: Double

        public init(source: RatingSource, value: Double) {
            self.source = source
            self.value = value
        }
    }

    /// The score a poster card shows for `item`, honouring the profile's enabled sources, or nil for no badge:
    /// a cached IMDb score (a detail visit fetched it) when IMDb is enabled, else the card's own score from its
    /// catalog source when that source is enabled. RT/Metacritic are %-scores, not a star badge, so cards stay
    /// IMDb-or-catalog. With the catalog's source switched off in Settings the card shows nothing.
    public static func cardScore(item: MediaItem, enabled: Set<RatingSource>, cachedIMDb: Double?) -> CardScore? {
        if enabled.contains(.imdb), let cachedIMDb {
            return CardScore(source: .imdb, value: cachedIMDb)
        }
        if enabled.contains(item.ratingSource), item.voteAverage > 0 {
            return CardScore(source: item.ratingSource, value: item.voteAverage)
        }
        return nil
    }
}
