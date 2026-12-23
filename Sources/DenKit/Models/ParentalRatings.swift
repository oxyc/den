import Foundation

/// Age ratings by country as the parental limit reads them (den-spec library-v2 §3, `den.maturityCeiling`): each
/// rating is a level, 0 allowed under PG-13, 1 allowed under R, 2 above R. A rating missing from its country's table,
/// or a country with no table, is unknown.
///
/// **The web app ports these tables**, in `oxyc/den-edge` `web/src/lib/parental.ts` — same countries, same levels,
/// same "US and the viewer's region, stricter wins", same rule that an unmapped rating is unknown rather than
/// blocked. The ceiling is one household setting synced through the record log, so the two must agree: a rating
/// added or re-levelled here and not there means the same title is blocked on the TV and playable in the browser.
/// Move that file in the same change.
public enum ParentalRatings {
    /// Keyed by the uppercased rating, so "Btl" and "BTL" are one.
    public static let levels: [String: [String: Int]] = [
        "US": ["G": 0, "PG": 0, "PG-13": 0, "R": 1, "NC-17": 2,
               "TV-Y": 0, "TV-Y7": 0, "TV-Y7-FV": 0, "TV-G": 0, "TV-PG": 0, "TV-14": 0, "TV-MA": 1],
        "FI": ["S": 0, "K-7": 0, "K-12": 0, "T": 0, "7": 0, "12": 0, "K-16": 1, "K-18": 1, "16": 1, "18": 1],
        "SE": ["BTL": 0, "7": 0, "11": 0, "15": 1],
        "NO": ["A": 0, "6": 0, "9": 0, "12": 0, "15": 1, "18": 1],
        "DK": ["A": 0, "7": 0, "11": 0, "15": 1, "F": 1],
        "DE": ["0": 0, "6": 0, "12": 0, "16": 1, "18": 1],
        "GB": ["U": 0, "PG": 0, "12": 0, "12A": 0, "15": 1, "18": 1, "R18": 2],
        "FR": ["U": 0, "10": 0, "12": 0, "16": 1, "18": 1],
        "NL": ["AL": 0, "6": 0, "9": 0, "12": 0, "14": 0, "16": 1, "18": 1],
        "ES": ["APTA": 0, "A": 0, "7": 0, "12": 0, "16": 1, "18": 1, "X": 2],
    ]

    /// A rating's level in its country's system; nil when that country or rating isn't mapped.
    public static func level(certification: String?, country: String) -> Int? {
        guard let cert = certification?.trimmingCharacters(in: .whitespaces).uppercased(), !cert.isEmpty else { return nil }
        return levels[country.uppercased()]?[cert]
    }

    /// A title's level: the stricter of its US rating and its rating in `region`. nil only when neither maps.
    public static func level(certifications: [String: String], region: String?) -> Int? {
        let countries = Set(["US", region?.uppercased()].compactMap { $0 })
        return countries.compactMap { country in
            level(certification: certifications[country], country: country)
        }.max()
    }

    /// Whether a household's legacy `den.maturityCeiling` ("pg13" allows level 0, "r" allows up to 1) blocks a title
    /// with these ratings. No ceiling, an unrecognised one, and a title whose level is unknown all block nothing.
    /// The one rule behind the TV's `ParentalControls` and the iPhone's resolver.
    public static func isBlocked(certifications: [String: String], region: String?, ceiling: String?) -> Bool {
        guard let allowed = allowedLevel(ceiling: ceiling),
              let level = level(certifications: certifications, region: region) else { return false }
        return level > allowed
    }

    /// The highest level a ceiling admits; nil when it restricts nothing.
    public static func allowedLevel(ceiling: String?) -> Int? {
        switch ceiling {
        case "pg13": 0
        case "r": 1
        default: nil
        }
    }

    /// Of one country's ratings (a movie lists one per release: theatrical, digital, …), the strictest that maps,
    /// else the first one given; nil when none is given. An unrated release listed first can't hide a rated one.
    public static func strictest(_ ratings: [String], country: String) -> String? {
        let given = ratings.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let placed = given.compactMap { rating in level(certification: rating, country: country).map { (rating, $0) } }
        return placed.max { $0.1 < $1.1 }?.0 ?? given.first
    }
}
