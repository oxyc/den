import Foundation

public extension Optional where Wrapped == Date {
    /// The Gregorian calendar year of the date, or nil when there's no date — the shared "year for a
    /// badge" helper (`MediaItem`/`MediaDetail` both derived this identically).
    var gregorianYear: Int? {
        guard let self else { return nil }
        return Calendar(identifier: .gregorian).component(.year, from: self)
    }
}

public extension Date {
    /// A stand-in date for a source that gives only a YEAR — an atlas row card, the poster sidecar — so it
    /// can travel as `MediaItem.releaseDate` and be read back by `gregorianYear`.
    ///
    /// **Noon UTC, not midnight.** `gregorianYear` reads the date in the DEVICE's time zone, so a midnight-UTC
    /// January 1st is December 31st of the previous year anywhere west of UTC, and every poster badge in the
    /// Americas showed a year too low. Noon is more than twelve hours from either boundary, so the date reads
    /// as January 1st from UTC-12 to UTC+14.
    static func gregorianYearStart(_ year: Int) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar.date(from: DateComponents(year: year, month: 1, day: 1, hour: 12))
    }
}
