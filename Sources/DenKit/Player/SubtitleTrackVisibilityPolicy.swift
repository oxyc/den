import Foundation

/// Shared language allow-list and per-source subtitle menu policy.
///
/// Untagged tracks stay visible: an allow-list can reject a positively identified language, but must not turn
/// missing container/add-on metadata into a false exclusion. Embedded and external inventories are capped
/// independently so a built-in track cannot silently consume an add-on result's allowance.
public enum SubtitleTrackVisibilityPolicy {
    public static func allows(language: String?, shownLanguages: [String]) -> Bool {
        let shown = Set(shownLanguages.map(LanguageCatalog.canonical))
        guard !shown.isEmpty, !isUnknown(language) else { return true }
        return shown.contains(LanguageCatalog.canonical(language ?? ""))
    }

    public static func visibleIndices(
        languages: [String?], shownLanguages: [String], maximumPerLanguage: Int
    ) -> [Int] {
        var counts: [String: Int] = [:]
        return languages.indices.filter { index in
            let language = languages[index]
            guard allows(language: language, shownLanguages: shownLanguages) else { return false }
            guard maximumPerLanguage > 0 else { return true }
            let bucket = canonicalBucket(language)
            guard counts[bucket, default: 0] < maximumPerLanguage else { return false }
            counts[bucket, default: 0] += 1
            return true
        }
    }

    public static func isUnknown(_ raw: String?) -> Bool {
        guard let raw else { return true }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty || unknownTags.contains(normalized)
    }

    static func canonicalBucket(_ language: String?) -> String {
        isUnknown(language) ? "unknown" : LanguageCatalog.canonical(language ?? "")
    }

    private static let unknownTags: Set<String> =
        ["srt", "sub", "subrip", "ass", "ssa", "vtt", "pgs", "sup", "idx", "und", "unknown"]
}
