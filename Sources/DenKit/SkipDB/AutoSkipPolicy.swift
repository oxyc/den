import Foundation

/// Skip buttons and the cancellable auto-skip countdown, decided once for both native players.
///
/// The tvOS and touch players each wrote this, and they disagreed: Cancel lasted the whole play on the TV but only
/// the visit on the iPhone, only the TV fell back to a credits chapter when SkipDB had no outro, and only the TV
/// finished the title when the credits ran to the end (a seek to the last frame is never served). The web player's
/// `skipdb.ts` (`nextAutoSkip`, `cancelsAutoSkip`, `activeAt`) is the reference for the countdown; the native
/// players add the retry of a skip the engine undid and the end-of-title finish, which only they need.
///
/// Each app feeds its progress ticks and viewer actions here and performs the `Skip` it gets back. Pure: the clock
/// arrives as an input, a monotonic one, so a wall-clock change can neither shorten nor extend the warning.
public struct AutoSkipPolicy: Sendable {
    /// How long the countdown runs before it skips: long enough to refuse a bad boundary through ordinary playback
    /// interaction, short enough not to make an intro feel slower. The web's `AUTO_SKIP_GRACE_MS`.
    public static let countdown: Duration = .seconds(8)
    /// How close to the duration a skip may land before it is taken as the end of the title instead.
    public static let toEndSlack: TimeInterval = 5
    /// A skip at the very start of an item can be undone: the player's own opening scrub lands 0.2 s later and puts
    /// the playhead back at 0. A skip still inside its segment `retryDelay` on is tried again, up to `maximumAttempts`
    /// within `retryWindow`; after that, being back in the segment means the viewer scrubbed there.
    static let retryDelay: Duration = .seconds(2)
    static let retryWindow: Duration = .seconds(10)
    static let maximumAttempts = 3

    /// A countdown on screen. Changes once a second, so a view observing it does not redraw on every tick.
    public struct Prompt: Equatable, Sendable {
        public let segment: SkipSegment
        /// Whole seconds left: 8 when it starts, never 0 (the skip itself replaces the 1).
        public let secondsRemaining: Int

        public init(segment: SkipSegment, secondsRemaining: Int) {
            self.segment = segment
            self.secondsRemaining = secondsRemaining
        }
    }

    /// What a skip does.
    public enum Skip: Equatable, Sendable {
        /// Seek to just past the segment.
        case seek(to: TimeInterval)
        /// The segment runs to the end of the title: finish it the way a natural end does, which marks it watched
        /// and hands over to the next episode. The engine defers a seek to the last frame and plays on through the
        /// credits instead.
        case finish
    }

    public struct Output: Equatable, Sendable {
        public let prompt: Prompt?
        public let skip: Skip?
        /// Which try this skip is: 1 for the countdown's own, more for a retry of one the engine undid.
        public let attempt: Int

        public init(prompt: Prompt? = nil, skip: Skip? = nil, attempt: Int = 0) {
            self.prompt = prompt
            self.skip = skip
            self.attempt = attempt
        }

        public static let none = Output()
    }

    private struct Pending: Sendable {
        let segment: SkipSegment
        let deadline: ContinuousClock.Instant
    }

    private struct Attempts: Sendable {
        let first: ContinuousClock.Instant
        var last: ContinuousClock.Instant
        var count: Int
    }

    private var pending: Pending?
    /// Kinds this play already skipped, cancelled or counted down: they keep their Skip button but are not counted
    /// down again, so scrubbing back into the credits is not yanked out of them a second time.
    private var settled = Set<SkipSegment.Kind>()
    private var attempts: [SkipSegment.Kind: Attempts] = [:]

    public init() {}

    /// The segment a Skip button offers at `time`, if any.
    ///
    /// SkipDB's segments first (`SkipSegments.active`: an outro in the front half, or before the duration is known,
    /// is never credits). Without a SkipDB outro, a chapter named like the credits stands in for it. An outro that
    /// runs to the end is offered only when `allowsEndSkip`, a next episode to hand over to: skipping a finale's
    /// credits would only close the player.
    public static func active(in segments: SkipSegments, chapters: [(name: String, start: TimeInterval)],
                              time: TimeInterval, duration: TimeInterval, allowsEndSkip: Bool) -> SkipSegment? {
        let useful = { (segment: SkipSegment) in
            segment.kind != .outro || duration <= 0 || segment.end < duration - toEndSlack || allowsEndSkip
        }
        if let segment = segments.active(at: time, duration: duration) {
            return useful(segment) ? segment : nil
        }
        guard segments.byKind[.outro] == nil,
              let credits = WatchCompletion.creditsChapter(chapters: chapters, duration: duration),
              credits.contains(time), useful(credits) else { return nil }
        return credits
    }

    /// One progress tick: nothing, a countdown, or the skip. `active` is what `active(in:…)` offers now.
    ///
    /// Entering a segment (or a different one) starts its countdown; leaving it drops the countdown, and coming back
    /// starts a new one unless the kind is settled. A segment below `SkipSegment.autoSkipConfidence` only ever offers
    /// its button.
    public mutating func update(active: SkipSegment?, duration: TimeInterval, enabled: Bool,
                                now: ContinuousClock.Instant) -> Output {
        guard enabled, let active, active.canAutoSkip else {
            pending = nil
            return .none
        }
        if let tries = attempts[active.kind] {
            pending = nil
            guard tries.count < Self.maximumAttempts, tries.first.duration(to: now) < Self.retryWindow,
                  tries.last.duration(to: now) >= Self.retryDelay else { return .none }
            return Output(skip: skipped(active, duration: duration, now: now), attempt: tries.count + 1)
        }
        guard !settled.contains(active.kind) else {
            pending = nil
            return .none
        }
        guard let pending, pending.segment == active else {
            let deadline = now.advanced(by: Self.countdown)
            self.pending = Pending(segment: active, deadline: deadline)
            return Output(prompt: Self.prompt(active, now: now, deadline: deadline))
        }
        guard now >= pending.deadline else {
            return Output(prompt: Self.prompt(active, now: now, deadline: pending.deadline))
        }
        return Output(skip: skipped(active, duration: duration, now: now), attempt: 1)
    }

    /// The viewer chose to keep watching: the counting-down kind keeps its button for the rest of the play.
    public mutating func cancel() {
        guard let pending else { return }
        settled.insert(pending.segment.kind)
        self.pending = nil
    }

    /// A viewer's seek. One landing inside the counting-down segment means they are watching it, and cancels;
    /// one that leaves it only drops the countdown (the web's `cancelsAutoSkip`).
    public mutating func viewerSeeked(to time: TimeInterval) {
        guard let pending else { return }
        if pending.segment.contains(time) { cancel() } else { self.pending = nil }
    }

    /// `segment` is being skipped, by the Skip button or the countdown: what to do, and remember it.
    public mutating func skipped(_ segment: SkipSegment, duration: TimeInterval,
                                 now: ContinuousClock.Instant) -> Skip {
        pending = nil
        settled.insert(segment.kind)
        if var tries = attempts[segment.kind] {
            tries.last = now
            tries.count += 1
            attempts[segment.kind] = tries
        } else {
            attempts[segment.kind] = Attempts(first: now, last: now, count: 1)
        }
        if duration > 0, segment.end >= duration - Self.toEndSlack { return .finish }
        return .seek(to: duration > 0 ? min(duration, segment.end) : segment.end)
    }

    /// A new source, title or session: nothing carries over.
    public mutating func reset() {
        pending = nil
        settled.removeAll()
        attempts.removeAll()
    }

    private static func prompt(_ segment: SkipSegment, now: ContinuousClock.Instant,
                               deadline: ContinuousClock.Instant) -> Prompt {
        let remaining = now.duration(to: deadline)
        let seconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
        return Prompt(segment: segment, secondsRemaining: max(1, Int(ceil(seconds))))
    }
}
