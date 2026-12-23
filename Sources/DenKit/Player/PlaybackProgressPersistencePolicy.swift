import Foundation

/// The cross-platform rules for deciding when a playback position is trustworthy and useful enough to persist.
/// Storage and authority fencing stay with each app; floors, completion normalization and cadence do not.
public enum PlaybackProgressPersistencePolicy {
    public enum Content: Sendable { case movie, episode }

    public struct Evidence: Equatable, Sendable {
        public var naturallyFinished: Bool
        public var creditsReached: Bool
        public var everRenderedAFrame: Bool
        public var sourceEverPlayed: Bool

        public init(naturallyFinished: Bool = false, creditsReached: Bool = false,
                    everRenderedAFrame: Bool = false, sourceEverPlayed: Bool = false) {
            self.naturallyFinished = naturallyFinished
            self.creditsReached = creditsReached
            self.everRenderedAFrame = everRenderedAFrame
            self.sourceEverPlayed = sourceEverPlayed
        }

        public var provesPlayback: Bool {
            naturallyFinished || everRenderedAFrame || sourceEverPlayed
        }
    }

    public static let pollInterval: Duration = .seconds(3)
    public static let saveInterval: Duration = .seconds(30)

    /// Prefer the media source's authoritative duration, falling back to trusted title metadata only while the
    /// source has no usable value. Keeping this choice beside `fraction` gives every native host the same finite,
    /// positive-duration contract without changing its sampling or save cadence.
    public static func duration(source: TimeInterval, expected: TimeInterval?) -> TimeInterval {
        if source.isFinite, source > 0 { return source }
        if let expected, expected.isFinite, expected > 0 { return expected }
        return 0
    }

    /// The normalized fraction worth writing. Episodes use the lower time floor so an early crash resumes the
    /// episode that actually started; movies avoid adding a briefly sampled title to Continue Watching.
    public static func fraction(duration: TimeInterval, time: TimeInterval, content: Content,
                                evidence: Evidence) -> Double? {
        guard evidence.provesPlayback, time.isFinite, time >= 0 else { return nil }
        // A platform EOF event is authoritative even when the asset never published a usable duration. This keeps
        // native playback's completion durable while ordinary progress still requires a denominator.
        if evidence.naturallyFinished, !duration.isFinite || duration <= 0 { return 1 }
        guard duration.isFinite, duration > 0 else { return nil }
        let measured = min(1, max(0, time / duration))
        let minimumSeconds: TimeInterval = content == .episode ? 8 : 30
        guard measured > 0.02 || time > minimumSeconds else { return nil }
        if evidence.naturallyFinished || evidence.creditsReached
            || measured >= LibraryRecord.watchedThreshold { return 1 }
        return measured
    }

    /// Whether a save goes out to the library log now rather than with whatever sync runs next. A playing position
    /// always does: the phone and the web count a play live only for `RemotePlays.liveRetention` after its last
    /// write, and nothing else syncs while the player is up, so a periodic save kept local eventually leaves them
    /// showing the play paused (or not at all). A periodic save while paused repeats the last position and stays local.
    public static func delivers(periodic: Bool, playing: Bool) -> Bool {
        !periodic || playing
    }

    /// First eligible progress saves immediately; subsequent periodic writes are spaced by `saveInterval`.
    public struct Cadence: Sendable {
        private var lastSaved: ContinuousClock.Instant?

        public init() {}

        /// False until the first save: the one that says the play has started.
        public var hasSaved: Bool { lastSaved != nil }

        public func due(at now: ContinuousClock.Instant) -> Bool {
            lastSaved.map { now - $0 >= PlaybackProgressPersistencePolicy.saveInterval } ?? true
        }

        public mutating func saved(at now: ContinuousClock.Instant) {
            lastSaved = now
        }
    }
}
