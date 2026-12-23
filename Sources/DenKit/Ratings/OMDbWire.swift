import Foundation

/// OMDb wire decoding (no OpenAPI spec → hand-written tolerant reader, TESTING §10).
/// OMDb returns everything as strings, uses `"N/A"` for unknowns, and signals
/// failure with `Response: "False"` + an `Error` message rather than an HTTP error.
enum OMDbWire {
    struct Response: Decodable {
        let response: String                 // "True" / "False"
        let error: String?
        let imdbRating: String?
        let imdbVotes: String?
        let awards: String?
        let ratings: [RatingEntry]?

        enum CodingKeys: String, CodingKey {
            case response = "Response"
            case error = "Error"
            case imdbRating
            case imdbVotes
            case awards = "Awards"
            case ratings = "Ratings"
        }

        var isSuccess: Bool { response == "True" }

        func toRatings() -> Ratings {
            Ratings(
                imdb: OMDbWire.parseDouble(imdbRating),
                imdbVotes: OMDbWire.parseInt(imdbVotes),
                rottenTomatoes: ratings.flatMap { OMDbWire.percent(in: $0, source: "Rotten Tomatoes") },
                metacritic: ratings.flatMap { OMDbWire.outOf100(in: $0, source: "Metacritic") },
                awards: OMDbWire.parseString(awards)
            )
        }
    }

    struct RatingEntry: Decodable {
        let source: String
        let value: String
        enum CodingKeys: String, CodingKey {
            case source = "Source"
            case value = "Value"
        }
    }

    /// A non-empty display string, or nil for OMDb's "N/A"/blank sentinels.
    static func parseString(_ s: String?) -> String? {
        guard let s, s != "N/A", !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return s
    }

    /// "8.4" → 8.4 ; "N/A"/nil → nil.
    static func parseDouble(_ s: String?) -> Double? {
        guard let s, s != "N/A" else { return nil }
        return Double(s)
    }

    /// "2,000,000" → 2000000 ; "N/A"/nil → nil.
    static func parseInt(_ s: String?) -> Int? {
        guard let s, s != "N/A" else { return nil }
        return Int(s.replacingOccurrences(of: ",", with: ""))
    }

    /// Rotten Tomatoes "79%" → 79.
    static func percent(in ratings: [RatingEntry], source: String) -> Int? {
        guard let value = ratings.first(where: { $0.source == source })?.value else { return nil }
        return Int(value.replacingOccurrences(of: "%", with: ""))
    }

    /// Metacritic "66/100" → 66.
    static func outOf100(in ratings: [RatingEntry], source: String) -> Int? {
        guard let value = ratings.first(where: { $0.source == source })?.value else { return nil }
        return Int(value.split(separator: "/").first.map(String.init) ?? "")
    }
}
