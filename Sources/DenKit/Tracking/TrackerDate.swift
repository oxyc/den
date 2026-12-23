import Foundation

/// Parse the timestamps trackers actually emit (TRACK-01). A default `ISO8601DateFormatter` handles
/// **neither** the fractional-second form (`2014-10-11T17:00:54.000Z`) NOR SIMKL's space-separated
/// form (`2020-05-16 19:38:36`) — so a naive parse silently drops every watched-pull row. This tries all
/// three shapes. Also the canonical encoder for `watched_at`/`rated_at` we send.
public enum TrackerDate {
    public static func parse(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: string) { return date }

        let spaced = DateFormatter()
        spaced.locale = Locale(identifier: "en_US_POSIX")
        spaced.timeZone = TimeZone(identifier: "UTC")
        spaced.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return spaced.date(from: string)
    }

    /// ISO-8601 with fractional seconds for the timestamps we send.
    public static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
