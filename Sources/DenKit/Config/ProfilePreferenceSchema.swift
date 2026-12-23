/// The profile-owned preference namespace shared by Apple clients.
///
/// Household migration inputs such as `den.maturityCeiling` deliberately do not belong here: profile maturity is
/// enforced by the authenticated profile directory policy, not by a writable preference row.
public enum ProfilePreferenceSchema {
    public static let keys: [String] = [
        InterfaceLanguageContract.key,
        "den.autoSkipSegments", "den.autoplayTrailers", "den.preferredAudioLanguage",
        "den.preferredSubtitleLanguage", "den.hasExplicitSubtitlePreference",
        "den.shownSubtitleLanguages", "den.maxSubtitlesPerLanguage",
        "den.excludedGenreIDs", "den.excludedLanguages", "den.hideAnime", "den.hideWatched",
        "den.minReleaseYear", "den.enabledRatingSources", "den.shownWarningCategories",
        "den.watchRegion", "den.myServicePicks",
    ]

    public static let keySet = Set(keys)

    // The exhaustive schema is clearer as one closed switch than as independently drifting validators.
    // swiftlint:disable cyclomatic_complexity
    /// Canonical value validation for every profile-owned preference. Transport adapters must use this before
    /// accepting a remote value so one malformed client cannot make another client's authenticated snapshot fail.
    public static func accepts(_ value: ConfigValue?, for key: String) -> Bool {
        switch key {
        case InterfaceLanguageContract.key:
            value == nil || string(value).flatMap(InterfaceLanguage.init(rawValue:)) != nil
        case "den.autoSkipSegments", "den.autoplayTrailers", "den.hideAnime", "den.hideWatched":
            value == nil || bool(value) != nil
        case SubtitlePreferenceContract.explicitPreferenceKey:
            value == nil || bool(value) == true
        case "den.preferredAudioLanguage", SubtitlePreferenceContract.preferredLanguageKey:
            value == nil || string(value).map(isLanguage) == true
        case "den.shownSubtitleLanguages", "den.excludedLanguages":
            value == nil || strings(value).map { $0.count <= 64 && $0.allSatisfy(isLanguage) } == true
        case "den.maxSubtitlesPerLanguage":
            value == nil || int(value).map { (0...100).contains($0) } == true
        case "den.excludedGenreIDs":
            value == nil || ints(value).map { $0.count <= 128 && $0.allSatisfy { $0 > 0 } } == true
        case "den.minReleaseYear":
            value == nil || int(value).map { (1880...2200).contains($0) } == true
        case "den.enabledRatingSources":
            value == nil || strings(value).map { values in
                values.count <= RatingSource.allCases.count
                    && values.allSatisfy { RatingSource(rawValue: $0) != nil }
            } == true
        case "den.shownWarningCategories":
            value == nil || strings(value).map { values in
                values.count <= ContentWarningCatalog.allCategories.count
                    && values.allSatisfy { ContentWarningCatalog.allCategories.contains($0) }
            } == true
        case "den.watchRegion":
            value == nil || string(value).map { code in
                code.count == 2 && code.allSatisfy { $0.isASCII && $0.isUppercase }
            } == true
        case "den.myServicePicks":
            value == nil || strings(value).map { values in
                values.count <= 256 && ServicePick.parse(values).count == values.count
            } == true
        default:
            false
        }
    }
    // swiftlint:enable cyclomatic_complexity

    private static func bool(_ value: ConfigValue?) -> Bool? {
        guard case .bool(let value)? = value else { return nil }
        return value
    }

    private static func string(_ value: ConfigValue?) -> String? {
        guard case .string(let value)? = value else { return nil }
        return value
    }

    private static func strings(_ value: ConfigValue?) -> [String]? {
        guard case .stringArray(let value)? = value else { return nil }
        return value
    }

    private static func int(_ value: ConfigValue?) -> Int? {
        guard case .int(let value)? = value else { return nil }
        return value
    }

    private static func ints(_ value: ConfigValue?) -> [Int]? {
        guard case .intArray(let value)? = value else { return nil }
        return value
    }

    private static func isLanguage(_ value: String) -> Bool {
        value.count == 2 && value.allSatisfy { $0.isASCII && $0.isLowercase }
    }
}
