import Foundation

extension TMDBWire {
    /// The user-region streaming providers, in TMDB's display-priority order, ONE entry per service — tier /
    /// channel variants ("Netflix" + "Netflix Standard with Ads", "Max" + "Max Amazon Channel") collapse to
    /// the primary (lowest-priority) tier. Region-specific by design — we don't fall back to US, since "on
    /// Netflix" in another country may not hold for this title.
    static func pickWatchProviders(_ append: WatchProvidersAppend?, region: String?) -> [WatchProvider] {
        guard let region = region?.uppercased(),
              let flatrate = append?.results[region]?.flatrate else { return [] }
        let ordered = flatrate.sorted { ($0.displayPriority ?? .max) < ($1.displayPriority ?? .max) }
        var primaryByCanonical: [String: WatchProvidersAppend.Provider] = [:]
        var idsByCanonical: [String: Set<Int>] = [:]
        for provider in ordered {
            let key = canonicalProviderName(provider.providerName)
            if primaryByCanonical[key] == nil { primaryByCanonical[key] = provider }
            idsByCanonical[key, default: []].insert(provider.providerId)
        }
        return ordered.compactMap { provider in
            let key = canonicalProviderName(provider.providerName)
            guard primaryByCanonical[key]?.providerId == provider.providerId else { return nil }
            return WatchProvider(
                id: provider.providerId, name: provider.providerName, logoPath: provider.logoPath,
                variantIDs: (idsByCanonical[key] ?? []).subtracting([provider.providerId])
            )
        }
    }

    /// Collapse a provider's tier / channel / bundle variant to its base service so the row shows it once —
    /// "Netflix Standard with Ads" → "netflix", "Max Amazon Channel" → "max", "Paramount+ with Showtime" →
    /// "paramount+". The displayed name/logo remains the primary (lowest-priority) variant's.
    static func canonicalProviderName(_ name: String) -> String {
        var value = name.lowercased()
        for marker in [" with ", " amazon channel", " apple tv channel", " apple tv+ channel",
                       " roku premium channel", " ("] {
            if let range = value.range(of: marker) { value = String(value[..<range.lowerBound]) }
        }
        for tier in [" standard", " basic", " premium"] where value.hasSuffix(tier) {
            value = String(value.dropLast(tier.count))
        }
        return value.trimmingCharacters(in: .whitespaces)
    }
}
