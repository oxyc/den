import Foundation

/// Which search result a title spoken to Siri means.
public enum SpokenTitleMatch {
    /// The result whose title is `spoken`, ignoring case, accents and surrounding whitespace ("amelie" is "Amélie");
    /// the first result when none is.
    public static func best(_ spoken: String, in items: [MediaItem], locale: Locale = .current) -> MediaItem? {
        let requested = folded(spoken, locale: locale)
        return items.first { folded($0.title, locale: locale) == requested } ?? items.first
    }

    private static func folded(_ text: String, locale: Locale) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
