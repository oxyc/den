import Foundation

/// Whether a final playback position is already durable in the store, and which viewing it belongs to. Both
/// native players read the saved row back after their last save (and before a retry) and ask this.
public enum PlaybackReceiptCoverage {
    /// The viewing a final save at `progress` belongs to. Dropping below the watched threshold after a finished
    /// viewing starts a new one (a replay), so a finished row can never cover the replay's partial position.
    public static func viewing(prior: Int, priorProgress: Double, progress: Double) -> Int {
        prior + (priorProgress >= LibraryRecord.watchedThreshold && progress < LibraryRecord.watchedThreshold ? 1 : 0)
    }

    // swiftlint:disable function_parameter_count
    /// Whether the saved row (`progress`, `seconds`, `playing`, `viewing`) holds the desired final position: the
    /// same viewing, paused, and at least as far. At an equal fraction the saved seconds must reach the desired
    /// ones too, unless there are none to compare.
    public static func covers(progress: Double?, seconds: Double?, playing: Bool?, viewing: Int?,
                              desiredProgress: Double, desiredSeconds: Double, desiredViewing: Int) -> Bool {
        guard let progress, progress.isFinite else { return false }
        let tolerance = 0.000_001
        guard playing != true, viewing == desiredViewing else { return false }
        guard progress + tolerance >= desiredProgress else { return false }
        if progress > desiredProgress + tolerance { return true }
        guard desiredSeconds.isFinite, desiredSeconds > 0 else { return true }
        return (seconds ?? -1) + tolerance >= desiredSeconds
    }
    // swiftlint:enable function_parameter_count
}
