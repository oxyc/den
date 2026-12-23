import Foundation

/// "Don't switch streams like crazy": the shared session's one switch for slowness, and the
/// patience a source that is still filling earns. Split from `PlaybackSession.swift` so that file stays about the
/// ladder; the stored state lives there.
extension PlaybackSession {
    /// The origin byte count and forward buffer at a moment, for `isFilling`.
    struct FillSample: Sendable, Equatable {
        let at: TimeInterval
        let bytes: Int64
        let buffer: Double
    }

    /// Automatic moves for slowness one session may make: one switch, so at most two loads before a picture.
    /// Every such move spends a release, and past one the viewer reads the list better than a guess does.
    /// A hard failure (a dead link, a refusal, an engine that can't open it) is not counted: that release
    /// could never play, and moving on from it is not "switching streams".
    public static let maxSpeedSwitches = 1

    /// Within this share of what the release needs, a measured shortfall is waited out by buffering (read-ahead)
    /// rather than switched away from: a 22 Mbps link on a 25 Mbps release plays through after a short lead.
    public static let bufferableShare = 0.8

    public var maySwitchForSpeed: Bool { speedSwitches < Self.maxSpeedSwitches }

    /// Where a move for slowness goes. With a measured or stored rate, only a release that plays through at it:
    /// a move to another one the link can't carry is the same stall again. Without a rate, a real step lighter.
    /// nil when the budget is spent or nothing qualifies, and the caller keeps what it has.
    public func speedTarget() -> Int? {
        guard maySwitchForSpeed else { return nil }
        if runtime != nil, planningMbps != nil { return nextFitting() }
        return lighterAlternative()
    }

    /// Spend the budget on a move for slowness: the target, or nil (nothing spent) when there is none.
    public mutating func switchForSpeed() -> Int? {
        guard let target = speedTarget() else { return nil }
        speedSwitches += 1
        return target
    }

    /// The source in hand has played through a proving run (`StallPolicy.hasProvedItself`): a later, unrelated
    /// slowdown gets the budget back.
    public mutating func provedItself() { speedSwitches = 0 }

    /// The move to make once `originDelivered` reports `measured` for the current release: switch once, to the
    /// best ready release that fits, when the rate is too far below what this one needs to catch up by
    /// buffering. nil keeps the source (close enough to buffer, nothing fits, or the budget is spent).
    public mutating func shortfallSwitch(measured: Double, duration: TimeInterval?) -> Int? {
        guard let needed = requiredMbps(duration: duration), measured < needed * Self.bufferableShare else {
            return nil
        }
        guard maySwitchForSpeed, runtime != nil, let target = nextFitting() else { return nil }
        speedSwitches += 1
        return target
    }

    /// How far apart `isFilling` compares samples.
    public static let fillInterval: TimeInterval = 5
    /// A buffer that fell by less than this over `fillInterval` is holding, not draining (`isDraining`).
    public static let drainTolerance: TimeInterval = 1

    /// Feed what the engine reports, each telemetry tick: origin bytes, the forward buffer and the bitrate of what
    /// it has played (`PlaybackTelemetry.playedBitrateMbps`), on any monotonic clock in seconds. nil for any is
    /// "unknown", which never counts as filling and never replaces a known bitrate.
    public mutating func sample(originBytes: Int64?, bufferSeconds: Double?, playedMbps: Double? = nil,
                                at now: TimeInterval) {
        windowBuffer.note(bufferSeconds)
        if let playedMbps, playedMbps.isFinite, playedMbps > 0 { self.playedMbps = playedMbps }
        if let originBytes {
            originSamples.append(OriginSample(at: now, bytes: originBytes))
            originSamples.removeAll { now - $0.at > Self.rateWindow }
        } else {
            originSamples = []
        }
        guard let originBytes, let bufferSeconds else {
            lastFill = nil
            isFilling = false
            isDraining = false
            return
        }
        guard let last = lastFill else {
            lastFill = FillSample(at: now, bytes: originBytes, buffer: bufferSeconds)
            return
        }
        guard now - last.at >= Self.fillInterval else { return }
        isFilling = originBytes > last.bytes && bufferSeconds > last.buffer
        isDraining = bufferSeconds < last.buffer - Self.drainTolerance
        lastFill = FillSample(at: now, bytes: originBytes, buffer: bufferSeconds)
    }

    /// How long a source that plays without drawing a frame is given before it counts as unplayable.
    public static let noFrameDeadline: TimeInterval = 25
    /// The bound on that patience while the source is still filling (bytes arriving, buffer growing): a slow
    /// first frame on a slow link is not a missing picture, but it can't be waited for forever.
    public static let fillingDeadline: TimeInterval = 120

    /// Whether a source that plays but has never drawn a frame has used up its time. `elapsed` comes from a clock
    /// the caller re-anchors while paused, so a pause never counts.
    public func hasNoFrame(elapsed: TimeInterval) -> Bool {
        elapsed > (isFilling ? Self.fillingDeadline : Self.noFrameDeadline)
    }
}
