import Foundation

/// The one way every player surface writes a position or duration.
public enum Timecode {
    /// `m:ss` below an hour, `h:mm:ss` from an hour up, rounded to the nearest second. A negative or
    /// non-finite input (an unknown duration, a clock that has not started) reads `0:00`.
    public static func string(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        let (hours, minutes, secs) = (total / 3_600, (total % 3_600) / 60, total % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}
