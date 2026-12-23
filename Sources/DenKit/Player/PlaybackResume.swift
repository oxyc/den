import Foundation

/// Where Play opens a title, from its saved row: both native players start every episode and movie here.
public enum PlaybackResume {
    /// A saved position this early is a start, not a place to come back to. Den Web's `resumeSeekSeconds` uses the
    /// same rule: more than 5 s resumes, exactly 5 s does not.
    public static let minimumSeconds: TimeInterval = 5

    /// The saved seconds, or 0 (from the start) for an episode that is effectively finished, has no position past
    /// `minimumSeconds`, or whose position lies well past its own runtime. A resume point can outrun its file, and
    /// seeking past the last frame wedges the engine. TMDB episode runtimes are rounded, so the runtime gets a 10%
    /// margin. `episodeRuntimeMinutes` is that episode's own runtime only: the series' average would restart a long
    /// finale partway through, so without the episode's own the check is skipped.
    public static func episodeStart(progress: Double, seconds: Double?, episodeRuntimeMinutes: Int?) -> TimeInterval {
        guard progress < LibraryRecord.watchedThreshold, let seconds,
              seconds.isFinite, seconds > minimumSeconds else { return 0 }
        if let episodeRuntimeMinutes, episodeRuntimeMinutes > 0,
           seconds > Double(episodeRuntimeMinutes) * 60 * 1.1 { return 0 }
        return seconds
    }

    /// The seconds an in-progress movie resumes at, or 0 for the start. The exact saved position wins; a legacy
    /// record that predates saved seconds falls back to `progress × runtime`. Either must pass `minimumSeconds`.
    public static func movieStart(progress: Double, seconds: Double?, runtimeMinutes: Int?) -> TimeInterval {
        let at: TimeInterval
        if let seconds, seconds.isFinite, seconds > 0 {
            at = seconds
        } else if let runtimeMinutes, runtimeMinutes > 0 {
            at = Double(runtimeMinutes) * 60 * progress
        } else {
            at = 0
        }
        return at > minimumSeconds ? at : 0
    }
}
