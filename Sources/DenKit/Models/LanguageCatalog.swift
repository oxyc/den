import Foundation

/// Common original languages (ISO 639-1 → display name) for the "hide by language"
/// setting — the codes TMDB returns in `original_language`. Curated to the languages
/// users typically want to filter (e.g. Hindi); not the full ISO list.
public enum LanguageCatalog {
    public static let common: [(code: String, name: String)] = [
        ("en", "English"), ("es", "Spanish"), ("fr", "French"), ("de", "German"),
        ("it", "Italian"), ("pt", "Portuguese"), ("ru", "Russian"), ("ja", "Japanese"),
        ("ko", "Korean"), ("zh", "Chinese"), ("hi", "Hindi"), ("ta", "Tamil"),
        ("te", "Telugu"), ("ml", "Malayalam"), ("ar", "Arabic"), ("tr", "Turkish"),
        ("th", "Thai"), ("sv", "Swedish"), ("da", "Danish"), ("nb", "Norwegian"),
        ("fi", "Finnish"), ("nl", "Dutch"), ("pl", "Polish"), ("id", "Indonesian"),
    ]

    /// ISO 639-2 (three-letter) codes that media tracks report — both the bibliographic (/B,
    /// e.g. "fre", "ger") and terminologic (/T, e.g. "fra", "deu") variants — mapped to the
    /// same display names as `common`. Embedded MKV audio/subtitle tracks usually use these.
    private static let iso639Part2: [String: String] = [
        "eng": "English", "spa": "Spanish", "fra": "French", "fre": "French",
        "deu": "German", "ger": "German", "ita": "Italian", "por": "Portuguese",
        "rus": "Russian", "jpn": "Japanese", "kor": "Korean", "zho": "Chinese", "chi": "Chinese",
        "hin": "Hindi", "tam": "Tamil", "tel": "Telugu", "mal": "Malayalam", "ara": "Arabic",
        "tur": "Turkish", "tha": "Thai", "swe": "Swedish", "dan": "Danish",
        "nor": "Norwegian", "nob": "Norwegian", "fin": "Finnish", "nld": "Dutch", "dut": "Dutch",
        "pol": "Polish", "ind": "Indonesian",
    ]

    /// Display name for a language code (ISO 639-1 `en`, 639-2 `eng`, or a BCP-47 tag like
    /// `pt-BR`), case-insensitively. Falls back to the system's localized name so any code a
    /// media file or addon reports (`hrv`, `fil`, …) resolves; nil only if even Foundation
    /// doesn't recognise it.
    public static func name(_ code: String) -> String? {
        let base = baseCode(code)
        if let hit = common.first(where: { $0.code == base })?.name { return hit }
        if let hit = iso639Part2[base] { return hit }
        return Locale(identifier: "en_US").localizedString(forLanguageCode: base)
    }

    /// A canonical 2-letter key for matching languages across 639-1/639-2 variants (so a
    /// `shownSubtitleLanguages` set of `en`/`es`/`sv` matches tracks reporting `eng`/`spa`/`swe`).
    /// Returns the base code unchanged when there's no 2-letter equivalent.
    public static func canonical(_ code: String) -> String {
        let base = baseCode(code)
        if common.contains(where: { $0.code == base }) { return base }
        // OpenSubtitles' own legacy codes, which no ISO table knows: Brazilian Portuguese, Serbian in
        // Cyrillic, and its old code for Croatian.
        if let alias = ["pob": "pt", "pb": "pt", "scc": "sr", "scr": "hr"][base] { return alias }
        // A track tagged with a full language name ("English") rather than a code ("eng"/"en").
        let lowered = code.lowercased()
        if let byName = common.first(where: { $0.name.lowercased() == lowered })?.code { return byName }
        if let resolved = name(base), let two = common.first(where: { $0.name == resolved })?.code {
            return two
        }
        return base
    }

    /// A normalized language identifier for a native media rendition. Unlike `canonical`, this retains valid
    /// BCP-47 script and region subtags so the engine can prefer the exact rendition while matching policy can
    /// continue grouping tracks by their base language.
    public static func renditionIdentifier(_ code: String) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let identifier = trimmed.replacingOccurrences(of: "_", with: "-")
        let subtags = identifier.split(separator: "-")
        guard let first = subtags.first else { return canonical(trimmed) }

        var normalized = [canonical(String(first))]
        normalized.append(contentsOf: subtags.dropFirst().map { subtag in
            if subtag.count == 4 {
                return subtag.prefix(1).uppercased() + subtag.dropFirst().lowercased()
            }
            if subtag.count == 2 { return subtag.uppercased() }
            return subtag.lowercased()
        })
        return normalized.joined(separator: "-")
    }

    /// Lowercased primary subtag — strips any region/script (`pt-BR` → `pt`, `eng` stays `eng`).
    private static func baseCode(_ code: String) -> String {
        String(code.lowercased().prefix { $0.isLetter })
    }
}
