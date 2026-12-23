import Foundation

/// Decisions about *where a source starts* and *what a source has earned* — pure, so the cases that
/// actually bite can be written as a table rather than staged through a player.
///
/// Companion to `StallPolicy`, which decides when a stream has failed. These are the quieter judgements
/// around it: whether a stored position is still usable, whether a release deserves to be remembered as
/// unplayable, and whether the "this isn't starting" prompt has any business appearing.
public enum ResumePolicy {
    /// A resume point that would land past the end, corrected.
    ///
    /// Stored positions and reported durations come from different places and can disagree — one resume
    /// point reached 2535s for a 2530s release — and seeking past the last frame wedges the engine into a
    /// spinner with no way forward. A duration of 0 means the source hasn't reported one yet, which is not
    /// evidence the position is wrong, so the request stands.
    ///
    /// Returns nil only when nil was asked for; otherwise a position that is safe to seek to.
    public static func clampedResume(_ requested: TimeInterval?, duration: TimeInterval,
                                     endGuard: TimeInterval = 5) -> TimeInterval? {
        guard let requested, duration > 0, requested > duration - endGuard else { return requested }
        return 0
    }

    /// Whether a release should be remembered as one that never plays.
    ///
    /// Only when nothing was ever drawn AND the playhead never got anywhere. A source abandoned partway
    /// through a watch is a different thing entirely, and marking it would punish releases that work — the
    /// memory lasts a fortnight, so a wrong entry costs the viewer a good release for two weeks.
    public static func neverPlayed(everRenderedAFrame: Bool, playhead: TimeInterval,
                                   startedAt: TimeInterval, threshold: TimeInterval = 30) -> Bool {
        !everRenderedAFrame && playhead - startedAt < threshold
    }

    /// Whether the playhead has moved at all since the last reading — in EITHER direction.
    ///
    /// Backwards counts. A seek is movement, and so is switching to a source that opens earlier than the
    /// one it replaced: the position tracker resets per load but the last reported progress does not, so
    /// the first readings after a switch still carry the outgoing source's position. Treating only forward
    /// motion as alive left the new source with a high-water mark to climb back to, and until it did, a
    /// stream playing perfectly well accumulated time counted as frozen.
    ///
    /// Asymmetric on purpose: forward needs only a twitch (0.5 s) because a playing stream reports one
    /// every tick, while backwards wants a full second so ordinary jitter in a position reading can't read
    /// as a seek.
    public static func playheadMoved(_ now: TimeInterval, from last: TimeInterval,
                                     forward: TimeInterval = 0.5, backward: TimeInterval = 1) -> Bool {
        now > last + forward || now < last - backward
    }

    /// Whether a source is far enough past where this load began to count as genuinely started.
    ///
    /// Latched by the caller rather than re-tested, so scrubbing back towards the beginning cannot make a
    /// started source look unstarted again.
    public static func hasStarted(playhead: TimeInterval, startedAt: TimeInterval,
                                  threshold: TimeInterval) -> Bool {
        playhead - startedAt >= threshold
    }

    /// Whether the "this source isn't starting" prompt may appear.
    ///
    /// Every term here was added after the prompt appeared over something that was fine. It must not show
    /// for a source that already started (a pause twenty minutes in is not a failed start), nor while the
    /// picture is moving, nor before a slow-but-healthy open has had time — a 5.5 GB 4K release took ~15s
    /// to produce its first frame.
    public static func shouldOfferStuckPrompt(_ state: StuckPromptState, limits: StuckPromptLimits) -> Bool {
        guard !state.dismissed, !state.sourceEverPlayed, !state.isPaused else { return false }
        return state.sinceLoad > limits.afterLoad && state.sincePlayheadMoved > limits.afterPlayheadMoved
    }

    /// What the prompt is judged against. A value type because six loose booleans and intervals at a call
    /// site is where two of them get swapped and nobody notices until the prompt appears over a good film.
    public struct StuckPromptState: Sendable, Equatable {
        public let dismissed: Bool
        public let sourceEverPlayed: Bool
        public let isPaused: Bool
        public let sinceLoad: TimeInterval
        public let sincePlayheadMoved: TimeInterval

        public init(dismissed: Bool, sourceEverPlayed: Bool, isPaused: Bool,
                    sinceLoad: TimeInterval, sincePlayheadMoved: TimeInterval) {
            self.dismissed = dismissed
            self.sourceEverPlayed = sourceEverPlayed
            self.isPaused = isPaused
            self.sinceLoad = sinceLoad
            self.sincePlayheadMoved = sincePlayheadMoved
        }
    }

    /// The two waits the stuck prompt is gated on. Grouped so a call site can't transpose them.
    public struct StuckPromptLimits: Sendable, Equatable {
        /// How long a source gets to open before the prompt is even considered.
        public let afterLoad: TimeInterval
        /// How long the picture must have been still.
        public let afterPlayheadMoved: TimeInterval

        public init(afterLoad: TimeInterval, afterPlayheadMoved: TimeInterval) {
            self.afterLoad = afterLoad
            self.afterPlayheadMoved = afterPlayheadMoved
        }
    }
}
