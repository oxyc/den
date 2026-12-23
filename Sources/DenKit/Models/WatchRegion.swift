import Foundation

/// A country a service directory can be fetched for — TMDB's `/watch/providers/regions` (SVC-2).
///
/// 139 of them, which is why the picker drills down by country instead of offering one flat list of the ~800
/// providers that exist globally: a flat list mixes markets with no context, and people think "what do they
/// have in Sweden", not "find me Viaplay".
public struct WatchRegion: Hashable, Sendable, Codable, Identifiable, Comparable {
    /// ISO-3166 alpha-2, uppercased. Doubles as the id, since TMDB keys everything region-scoped on it.
    public let code: String
    /// TMDB's English name. Shown as-is rather than localised through `Locale`, so the label always matches
    /// what the directory behind it was published as.
    public let name: String

    public var id: String { code }

    public init?(code: String, name: String) {
        let country = code.trimmingCharacters(in: .whitespaces).uppercased()
        let label = name.trimmingCharacters(in: .whitespaces)
        guard country.count == 2, country.allSatisfy(\.isLetter), !label.isEmpty else { return nil }
        self.code = country
        self.name = label
    }

    /// By name, because that is the order the list is read in. Code breaks ties so the sort is total.
    public static func < (a: WatchRegion, b: WatchRegion) -> Bool {
        switch a.name.localizedCaseInsensitiveCompare(b.name) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return a.code < b.code
        }
    }

    /// The letter this country files under in an A–Z list.
    public var initial: String { String(name.prefix(1)).uppercased() }
}
