import Foundation

/// The compact date in a poster's corner for a title not out yet, and what VoiceOver says for it. One rule on
/// every client: TMDB release dates are calendar days at midnight UTC, so "not out yet" compares that nominal day
/// with the viewer's own calendar day (`AirWindow.isFutureRelease`) and the date is written in UTC, never shifted
/// by the viewer's zone (which would show the previous day west of Greenwich).
public struct PosterReleaseBadge: Equatable, Sendable {
    public let text: String
    public let accessibilityLabel: String

    public init(text: String, accessibilityLabel: String) {
        self.text = text
        self.accessibilityLabel = accessibilityLabel
    }

    /// The badge for `item`, or nil once its release day has come (or it has no date).
    public static func of(_ item: MediaItem, now: Date = Date(), locale: Locale = .current,
                          timeZone: TimeZone = .current) -> PosterReleaseBadge? {
        guard let release = item.releaseDate,
              AirWindow.isFutureRelease(release, now: now, timeZone: timeZone) else { return nil }
        let prefix = item.mediaType == .tv ? "Airs" : "Releases"
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let style = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale,
                                     calendar: calendar, timeZone: .gmt)
        return PosterReleaseBadge(
            text: release.formatted(style.year(.omitted)),
            accessibilityLabel: "\(prefix) " + release.formatted(style)
        )
    }
}
