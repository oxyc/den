import SwiftUI

/// The JustWatch source credit that must accompany any surface showing streaming availability.
///
/// TMDB's watch-provider terms make this a condition of API access — *"you must attribute the source of the
/// data as JustWatch. If we find any usage not complying with these terms we will revoke access to the API"* —
/// and TMDB staff put the bar at a reference on **each media item**, not once in About.
///
/// One type owns the wording so a required change can't miss a surface. `Self.text` is for composing into a
/// sentence on a service screen; the view is for a standalone credit under a row or header. About and Terms take
/// their credits from `SourceCredits` (`CreditsText`).
struct JustWatchCredit: View {
    /// The canonical sentence, without trailing punctuation, so callers can place it in a list or alone.
    static let text = AppLocalization.justWatchCreditKey
    /// The caption for surfaces that also show den-atlas's Movie of the Night data (its service charts and the
    /// billboard it ranks). The full statement that source's terms require is `MovieOfTheNightCredit.text`.
    static let withMovieOfTheNightText = AppLocalization.justWatchAndMovieOfTheNightCreditKey

    var font: Font = .caption2
    var withMovieOfTheNight = false
    @Environment(\.locale) private var locale

    var body: some View {
        Text(verbatim: AppLocalization.justWatchCredit(withMovieOfTheNight: withMovieOfTheNight, locale: locale))
            .font(font)
            .foregroundStyle(.secondary)
    }
}
