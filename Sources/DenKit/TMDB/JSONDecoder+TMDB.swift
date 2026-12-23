import Foundation

extension JSONDecoder {
    /// The decoder for all TMDB payloads: snake_case → camelCase. Dates are kept as
    /// strings on the wire DTOs and parsed via `TMDBDate` (TMDB emits `""` for unknown
    /// dates, which a `dateDecodingStrategy` would choke on).
    static let tmdb: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()
}

/// Parses TMDB's `yyyy-MM-dd` dates. Empty / malformed → nil (never a throw):
/// a missing air date must not fail a whole page decode.
public enum TMDBDate {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    public static func parse(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        return formatter.date(from: string)
    }

    /// The `yyyy-MM-dd` form TMDB's `/discover` date bounds expect — same formatter as the parse side, so
    /// a query bound and a parsed air date can never disagree about the calendar.
    public static func day(_ date: Date) -> String { formatter.string(from: date) }
}
