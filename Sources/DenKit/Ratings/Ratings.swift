import Foundation

/// Cross-source ratings for a title. **IMDb is the primary inline rating** (SPEC
/// "Ratings: IMDb primary"); RT + Metacritic are shown on the detail page. Any
/// source may be absent (`nil`) — never fabricate a 0.
public struct Ratings: Hashable, Sendable {
    public let imdb: Double?            // e.g. 8.4 (out of 10)
    public let imdbVotes: Int?          // e.g. 2_000_000
    public let rottenTomatoes: Int?     // 0–100 (%)
    public let metacritic: Int?         // 0–100
    public let awards: String?          // OMDb `Awards`, e.g. "Won 2 Oscars. 164 wins & 246 nominations."

    public init(imdb: Double?, imdbVotes: Int?, rottenTomatoes: Int?, metacritic: Int?, awards: String? = nil) {
        self.imdb = imdb
        self.imdbVotes = imdbVotes
        self.rottenTomatoes = rottenTomatoes
        self.metacritic = metacritic
        self.awards = awards
    }

    public static let empty = Ratings(imdb: nil, imdbVotes: nil, rottenTomatoes: nil, metacritic: nil)

    /// The headline string for the inline IMDb badge, or nil if unrated.
    public var imdbDisplay: String? {
        guard let imdb else { return nil }
        return String(format: "%.1f", imdb)
    }
}
