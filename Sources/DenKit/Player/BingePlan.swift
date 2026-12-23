import Foundation

/// Seamless-binge decisions (VX-08): when to prefetch the next episode, and which of its sources to lock
/// onto for continuity. Pure + tested; the app performs the effects (resolve/warm/advance) and persists
/// the per-series quality memory.
public enum BingePlan {
    /// Prefetch the next episode once we're at/past `threshold` of a known-duration episode. Debouncing +
    /// once-only firing are the caller's job (this is the level check).
    public static func shouldPrefetch(time: TimeInterval, duration: TimeInterval,
                                      threshold: Double = 0.5) -> Bool {
        guard duration > 0, threshold > 0 else { return false }
        return time / duration >= threshold
    }

    /// Pick the next episode's source for continuity: the same `bingeGroup` first (addon-declared
    /// continuity — same pack/release), else the series' remembered quality (resolution), else the ranker's
    /// top pick. `nil` only when there are no candidates.
    public static func continuationSource(from candidates: [RankedStream],
                                          bingeGroup: String?,
                                          preferredResolution: Resolution?) -> RankedStream? {
        guard !candidates.isEmpty else { return nil }
        // Match WITHIN sources that can play now, when any can: direct streams (no neutral control) or
        // neutral options with readiness `.ready` / `.unknown`. Exclude `.preparing` and `.unavailable`.
        let ready = candidates.filter { candidate in
            guard let control = candidate.stream.sourceControl else { return true }
            return control.readiness == .ready || control.readiness == .unknown
        }
        // Same reasoning excludes a release this device can only decode in software: continuity is not
        // worth handing an unattended viewer a stuttering picture, and the memory being matched against
        // ("last episode was 4K") is exactly how the sunk AV1 gets floated back to the front.
        let playable = ready.filter { !$0.metadata.needsSoftwareDecode }
        let pool = playable.isEmpty ? (ready.isEmpty ? candidates : ready) : playable
        // Add-ons pad the group string now and then; a family is the same family with or without it.
        let family = bingeGroup?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !family.isEmpty,
           let match = pool.first(where: {
               $0.stream.behaviorHints.bingeGroup?.trimmingCharacters(in: .whitespacesAndNewlines) == family
           }) {
            return match
        }
        if let res = preferredResolution, res != .unknown,
           let match = pool.first(where: { $0.metadata.resolution == res }) {
            return match
        }
        return pool.first   // ranker order is authoritative (server-side ranked; the top is "Best Pick")
    }

    /// Respect binge fatigue: start the next episode on its own only while under `limit` consecutive
    /// auto-advances with no remote input, so a series doesn't play on to an empty room (an HDMI input
    /// switch gives the app no signal). At the limit the player asks "Still watching?" instead. The caller
    /// resets the count on a manual play or any remote press.
    public static func shouldAutoAdvance(consecutiveAutoAdvances: Int, limit: Int = 2) -> Bool {
        consecutiveAutoAdvances < limit
    }
}
