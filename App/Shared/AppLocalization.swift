import DenKit
import Foundation

/// Localizes runtime-computed copy shared by the tvOS and iOS/iPadOS apps.
///
/// SwiftUI localizes string literals automatically, but values assembled as `String` otherwise bypass the
/// profile-selected locale injected by each app root. This file lives in the Shared synchronized group, which
/// is compiled into the free and paid targets on both platforms.
enum AppLocalization {
    static let justWatchCreditKey = "Streaming availability by JustWatch"
    static let justWatchAndMovieOfTheNightCreditKey =
        "Streaming availability by JustWatch and Movie of the Night"

    private static let localizedBundles: [String: Bundle] = Dictionary(
        uniqueKeysWithValues: ["es", "sv"].compactMap { language in
            Bundle.main.path(forResource: language, ofType: "lproj")
                .flatMap(Bundle.init(path:))
                .map { (language, $0) }
        }
    )

    static func string(_ key: String, locale: Locale) -> String {
        let language = locale.language.languageCode?.identifier ?? "en"
        // English is the catalog source language. Keep its hot path allocation- and lookup-free.
        guard language != "en", let bundle = localizedBundles[language] else { return key }
        return bundle.localizedString(forKey: key, value: key, table: "Localizable")
    }

    static func format(_ key: String, locale: Locale, arguments: [CVarArg]) -> String {
        String(format: string(key, locale: locale), locale: locale, arguments: arguments)
    }

    /// The compliance caption shown beside every surface backed by JustWatch availability data.
    static func justWatchCredit(withMovieOfTheNight: Bool = false, locale: Locale) -> String {
        string(
            withMovieOfTheNight ? justWatchAndMovieOfTheNightCreditKey : justWatchCreditKey,
            locale: locale
        )
    }

    /// Default role names are product copy, not user-authored names. Preserve every custom name verbatim.
    static func profileName(_ name: String, defaultKey: String, locale: Locale) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.caseInsensitiveCompare(defaultKey) == .orderedSame {
            return string(defaultKey, locale: locale)
        }
        return trimmed
    }

    static func seasons(_ count: Int, locale: Locale) -> String {
        format(count == 1 ? "%lld season" : "%lld seasons", locale: locale, arguments: [Int64(count)])
    }

    static func episodes(_ count: Int, locale: Locale) -> String {
        format(count == 1 ? "%lld episode" : "%lld episodes", locale: locale, arguments: [Int64(count)])
    }

    /// What a season download pass says when the add-on set changed under it: how many episodes were already queued,
    /// and that the rest needs another press. Shared by Apple TV and iPhone.
    static func pluginsChanged(afterQueued queued: Int, locale: Locale) -> String {
        guard queued > 0 else {
            return string("Your plugins changed while this season was being prepared. Download the season again.",
                          locale: locale)
        }
        return format(
            queued == 1
                ? "Your plugins changed after %lld episode was queued. Download the season again for the rest."
                : "Your plugins changed after %lld episodes were queued. Download the season again for the rest.",
            locale: locale, arguments: [Int64(queued)]
        )
    }

    /// A Kid's age limit as one phrase on every surface: "Age 12 and under", "Rated titles only" (no age, unrated
    /// blocked) or "No age limit".
    static func ageLimitLabel(maximumAge: Int?, blocksUnknownRatings: Bool = false, locale: Locale) -> String {
        if let maximumAge {
            return format("Age %lld and under", locale: locale, arguments: [Int64(maximumAge)])
        }
        return string(blocksUnknownRatings ? "Rated titles only" : "No age limit", locale: locale)
    }

    /// The official-rating line every Apple target shows (`MaturityProvenance` decides what and in which order);
    /// authority names and labels are authority text and stay verbatim, only the runtime unit is localized.
    static func maturityLine(_ ratings: [AtlasMaturityRating], locale: Locale) -> String {
        MaturityProvenance.line(ratings) { format("%lld min", locale: locale, arguments: [Int64($0)]) }
    }

    /// The same line as VoiceOver reads it, introduced as one grouped official classification.
    static func maturitySpoken(_ ratings: [AtlasMaturityRating], locale: Locale) -> String {
        format("Official content ratings: %@", locale: locale, arguments: [maturityLine(ratings, locale: locale)])
    }

    /// An Other Versions card's line: its year and its note ("1998 · Remake"), the note alone when undated.
    /// "Remake" is localized; a franchise label is addon copy and stays verbatim. `spoken` is the note for VoiceOver.
    static func versionCaption(year: Int?, note: VersionNote, locale: Locale) -> (text: String, spoken: String) {
        let text = switch note {
        case .remake: string("Remake", locale: locale)
        case .franchise(let label): label
        }
        return (year.map { "\($0) · \(text)" } ?? text, text.lowercased())
    }

    /// A poster caption the row supplied, localized part by part ("S2 · E3"). Counts are worded from numbers by
    /// `seasons` and `episodes`, never parsed back out of English text.
    static func posterCaption(_ caption: String, locale: Locale) -> String {
        caption.split(separator: " · ", omittingEmptySubsequences: false)
            .map { string(String($0), locale: locale) }
            .joined(separator: " · ")
    }
}

extension NewEpisodePolicy.ComingUpEntry {
    /// Home's Coming up caption: date first and compact so it fits on a poster card ("Fri, Nov 6", or
    /// "Fri, Nov 20 · S3" for a season premiere).
    func caption(locale: Locale) -> String {
        let day = ReleaseNotice.day(release.date, locale: locale)
        return release.isPremiere ? "\(day) · S\(release.coord.season)" : day
    }

    /// Descriptive VoiceOver label for a Coming up card ("New episode · Fri, Nov 6", or
    /// "Season 3 · Fri, Nov 20" for a premiere).
    func spokenCaption(locale: Locale) -> String {
        let day = ReleaseNotice.day(release.date, locale: locale)
        return release.isPremiere
            ? AppLocalization.format("Season %lld · %@", locale: locale,
                                     arguments: [Int64(release.coord.season), day])
            : AppLocalization.format("New episode · %@", locale: locale, arguments: [day])
    }
}

extension SkipSegment.Kind {
    /// Presentation copy stays outside DenKit so the visible control follows a live profile-language change.
    func localizedSkipLabel(locale: Locale) -> String {
        let key = switch self {
        case .intro: "Skip Intro"
        case .recap: "Skip Recap"
        case .outro: "Skip Credits"
        case .preview: "Skip Preview"
        }
        return AppLocalization.string(key, locale: locale)
    }
}

extension SourceAvailabilityTier {
    /// The tier's word, as the source rows show it.
    func localizedLabel(locale: Locale) -> String {
        switch self {
        case .instant: AppLocalization.string("Instant", locale: locale)
        case .strong: AppLocalization.string("Strong", locale: locale)
        case .fair: AppLocalization.string("Fair", locale: locale)
        case .weak: AppLocalization.string("Weak", locale: locale)
        case .unavailable: AppLocalization.string("Unavailable", locale: locale)
        }
    }

    /// "Availability: Fair", for VoiceOver.
    func accessibilityLabel(locale: Locale) -> String {
        AppLocalization.format("Availability: %@", locale: locale, arguments: [localizedLabel(locale: locale)])
    }

    /// The Detail note when nothing is ready and the best source to prepare reports this tier. Same wording as
    /// Den Web's note beside Play.
    func preparationNote(locale: Locale) -> String {
        switch self {
        case .strong: AppLocalization.string("Needs preparing — strong availability", locale: locale)
        case .fair: AppLocalization.string("Needs preparing — fair availability, may take a while", locale: locale)
        case .weak: AppLocalization.string("Needs preparing — weak availability, may take a while", locale: locale)
        case .instant, .unavailable: AppLocalization.string("Needs preparing — may take a while", locale: locale)
        }
    }
}

enum SkipControlLocalization {
    static func seekHint(locale: Locale) -> String {
        AppLocalization.string("Seeks to the end of this segment", locale: locale)
    }

    static func countdown(_ seconds: Int, locale: Locale) -> String {
        AppLocalization.format("Auto-skip in %llds", locale: locale, arguments: [Int64(seconds)])
    }

    static func automaticValue(_ seconds: Int, locale: Locale) -> String {
        AppLocalization.format(
            seconds == 1 ? "Skips automatically in %lld second" : "Skips automatically in %lld seconds",
            locale: locale, arguments: [Int64(seconds)]
        )
    }

    static func automaticHint(locale: Locale) -> String {
        AppLocalization.string("Press to skip now. Use playback controls to keep watching", locale: locale)
    }

    static func keepWatching(locale: Locale) -> String {
        AppLocalization.string("Keep Watching", locale: locale)
    }

    static func cancelHint(locale: Locale) -> String {
        AppLocalization.string("Cancels this automatic skip", locale: locale)
    }

    static func manualHint(locale: Locale) -> String {
        AppLocalization.string("Skips this section", locale: locale)
    }
}
