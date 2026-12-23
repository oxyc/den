import Foundation

/// The mid-playback stall ladder (VX-07), made once for both native players: a source that played and whose playhead
/// has frozen is waited out, handed back to its download, reloaded in place, moved off once to a release that fits,
/// or given up on. Each app keeps the clock, the grace after a reload and what it shows; what each freeze means is
/// decided here. Split from `PlaybackSession.swift` so that file stays about starting a source; the stored state
/// lives there and resets with every load (`move(to:)`).
extension PlaybackSession {
    /// What the app observed of a confirmed source whose playhead is not moving.
    public struct StallObservation: Sendable, Equatable {
        /// How long the playhead has been still, on a clock the caller re-anchors on a pause, on a seek the engine
        /// is still serving, and on a reload. A pause therefore never counts as a stall.
        public var frozenFor: TimeInterval
        /// The engine's own account of why playback isn't advancing, when it has one.
        public var reported: PlaybackStall?
        /// Bytes measurably arriving (`StallPolicy.arriving`); nil when nothing could be measured.
        public var arriving: Bool?
        /// This release is on the software decode path.
        public var softwareDecode: Bool
        /// Seconds held ahead of the playhead, when known.
        public var bufferSeconds: Double?
        /// For the stalled-release memory: whether this load ever drew a frame, where its playhead is and where
        /// it started (`ResumePolicy.neverPlayed`).
        public var everRenderedAFrame: Bool
        public var playhead: TimeInterval
        public var startedAt: TimeInterval

        public init(frozenFor: TimeInterval, reported: PlaybackStall?, arriving: Bool?, softwareDecode: Bool,
                    bufferSeconds: Double?, everRenderedAFrame: Bool, playhead: TimeInterval,
                    startedAt: TimeInterval) {
            self.frozenFor = frozenFor
            self.reported = reported
            self.arriving = arriving
            self.softwareDecode = softwareDecode
            self.bufferSeconds = bufferSeconds
            self.everRenderedAFrame = everRenderedAFrame
            self.playhead = playhead
            self.startedAt = startedAt
        }
    }

    /// The ladder's dials. `patience` (how much is left to fall back to) is the session's own.
    public struct StallTiming: Sendable, Equatable {
        /// Frozen with a dry pipe: the shortest wait, since nothing is coming.
        public let frozen: TimeInterval
        /// Frozen while bytes still arrive: a slow (re)buffer, which deserves longer.
        public let buffering: TimeInterval
        /// Extra multiplier for a rebuffer the engine has confirmed: the one case we know the stream itself is fine.
        public let rebufferPatience: Double
        /// How long a seek the engine reports may excuse a frozen picture (`StallPolicy.seekStillExcuses`). Generous,
        /// since a seek into a large file over a debrid link can take a while, but bounded: an unbounded one
        /// disables every stall recovery.
        public let seekPatience: TimeInterval
        /// How long after a reload (from when it finished) its rebuffer is not judged.
        public let reloadGrace: TimeInterval

        public init(frozen: TimeInterval, buffering: TimeInterval, rebufferPatience: Double,
                    seekPatience: TimeInterval, reloadGrace: TimeInterval) {
            self.frozen = frozen
            self.buffering = buffering
            self.rebufferPatience = rebufferPatience
            self.seekPatience = seekPatience
            self.reloadGrace = reloadGrace
        }

        public static let standard = StallTiming(frozen: 8, buffering: 30, rebufferPatience: 3, seekPatience: 45,
                                                 reloadGrace: 6)
    }

    /// What the app does about a frozen playhead.
    public enum StallStep: Sendable, Equatable {
        /// Not a stall, or not yet: keep watching.
        case watch
        /// Frozen over a full buffer: the bytes aren't the problem, so wait. `first` marks the first tick of this
        /// wait, for one log line.
        case waitOutBufferedFreeze(first: Bool)
        /// Reopen the current release at the playhead. `attempt` counts this stall's reloads.
        case reload(attempt: Int)
        /// Load this release, resuming at the playhead. The session's one switch for slowness is spent.
        case next(Int)
        /// Reloads ran out and nothing is left to move to.
        case end(EndReason)
    }

    public struct StallDecision: Sendable, Equatable {
        public let step: StallStep
        /// The decoder, not the delivery, is what can't keep up: the bytes arrive and the frames don't.
        public let decodeBound: Bool
        /// Remember the release being left in `StalledSourceStore`: it never drew a frame or got anywhere.
        public let marksStalled: Bool

        public init(_ step: StallStep, decodeBound: Bool = false, marksStalled: Bool = false) {
            self.step = step
            self.decodeBound = decodeBound
            self.marksStalled = marksStalled
        }
    }

    /// How long a frozen playhead is tolerated before the ladder acts (`StallPolicy.patience`).
    public func stallPatience(_ observed: StallObservation, timing: StallTiming = .standard) -> TimeInterval {
        let (fetching, decodeStarved) = StallPolicy.delivery(reported: observed.reported, arriving: observed.arriving,
                                                             softwareDecode: observed.softwareDecode)
        return StallPolicy.patience(reported: observed.reported, decodeStarved: decodeStarved, fetching: fetching,
                                    timing: .init(frozen: timing.frozen, buffering: timing.buffering,
                                                  sourcePatience: patience, rebufferPatience: timing.rebufferPatience))
    }

    /// One watchdog tick on a confirmed source that is not paused.
    public mutating func stalled(_ observed: StallObservation, timing: StallTiming = .standard) -> StallDecision {
        let decodeStarved = StallPolicy.delivery(reported: observed.reported, arriving: observed.arriving,
                                                 softwareDecode: observed.softwareDecode).decodeStarved
        guard PlaybackFallback.isPostConfirmStall(playheadFrozenFor: observed.frozenFor,
                                                  timeout: stallPatience(observed, timing: timing)) else {
            waitingOnBufferedFreeze = false
            return StallDecision(.watch)
        }
        // Plenty buffered ahead means the player stopped consuming bytes it holds. A switch would spend a release
        // and a reload would throw the read-ahead away, for something the engine's own item revive usually fixes.
        if StallPolicy.bufferedThroughFreeze(bufferSeconds: observed.bufferSeconds, frozenFor: observed.frozenFor) {
            defer { waitingOnBufferedFreeze = true }
            return StallDecision(.waitOutBufferedFreeze(first: !waitingOnBufferedFreeze))
        }
        waitingOnBufferedFreeze = false
        // A reload reopens the source: it fixes a dropped connection, cannot fix a decoder that can't keep up, and
        // against a healthy-but-slow link throws away the warm connection and the filling buffer. So a rebuffer
        // takes its patience as waiting and then moves on, unless there is nowhere to move to (`speedTarget`: the
        // one switch for slowness, onto a release that fits the measured rate), where the in-place budget is the
        // only patience left.
        let target = speedTarget()
        let reloadCanHelp = !decodeStarved && (observed.reported != .rebuffering || target == nil)
        switch stallRecovery.nextAction(hasNextSource: target != nil, reloadCanHelp: reloadCanHelp) {
        case .reload:
            return StallDecision(.reload(attempt: stallRecovery.reloadAttempts), decodeBound: decodeStarved)
        case .nextSource:
            guard let next = switchForSpeed() else { return StallDecision(.watch, decodeBound: decodeStarved) }
            let neverPlayed = ResumePolicy.neverPlayed(everRenderedAFrame: observed.everRenderedAFrame,
                                                       playhead: observed.playhead, startedAt: observed.startedAt)
            return StallDecision(.next(next), decodeBound: decodeStarved, marksStalled: neverPlayed)
        case .error:
            return StallDecision(.end(decodeStarved ? .decodeTooSlow : .stalled), decodeBound: decodeStarved)
        }
    }

    /// The playhead of a confirmed source moved again: a later, unrelated stall gets a fresh reload budget.
    public mutating func playheadMoved() { stallRecovery.recovered() }
}
