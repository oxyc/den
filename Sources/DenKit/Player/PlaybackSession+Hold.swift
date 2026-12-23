import Foundation

/// "Let it buffer": after an underrun on a link a little short of what the release
/// needs, hold the picture until the lead covers the shortfall, instead of resuming on a few seconds and stalling
/// again moments later. Split from `PlaybackSession.swift`; the stored state lives there and resets with every load.
///
/// Kept apart from the stall ladder. The app holds by pausing its engine, and a paused engine is never judged as
/// a stall, so a hold is only taken where the ladder has nothing better to do: the rate is close enough to buffer
/// (`bufferableShare`), or no release that fits it is left to switch to. Further below, the ladder's one switch
/// to a fitting release changes the outcome and a hold would only delay it.
extension PlaybackSession {
    struct Hold: Sendable, Equatable {
        let target: Double
        let since: TimeInterval
    }

    /// What the app does with its engine.
    public enum HoldStep: Sendable, Equatable {
        case none
        /// Pause the engine until `target` seconds are held ahead.
        case begin(target: TimeInterval)
        /// Play again.
        case release
    }

    /// Held ahead below this, the picture has run dry.
    public static let starvedBuffer = 0.5
    /// The longest one hold waits for its lead, at the measured rate. A minute buys `rate/need` minutes of lead,
    /// which plays for `lead / (1 − rate/need)`: at 90 % of the need, nine minutes without a stop.
    public static let maxHoldWait: TimeInterval = 60
    /// A hold whose buffer hasn't reached its target by then is let go, and none is taken again on this load.
    public static let holdEscape: TimeInterval = 2 * maxHoldWait
    /// A hold that would add less lead than this isn't worth stopping the picture for.
    public static let minHoldGain: TimeInterval = 5
    /// An engine seen playing this long into a hold was resumed by someone else (the viewer, through a transport
    /// the app doesn't route), and the hold is dropped. Shorter than that, it is the engine's state lagging the
    /// pause.
    public static let holdResumeGrace: TimeInterval = 3

    /// A hold is in progress: the engine is paused by the session, not by the viewer.
    public var isHolding: Bool { hold != nil }

    /// The target of the hold in progress, in whole seconds, for the log and the notice.
    public var holdTargetSeconds: Int? { hold.map { Int($0.target.rounded(.up)) } }

    /// One telemetry tick. `started` is a source that has shown a picture; `enginePaused` is the engine's own
    /// state, which during a hold is the session's pause; `now` any monotonic clock in seconds.
    ///
    /// Begins a hold when a started picture has run dry (`starvedBuffer`) and the origin's measured rate is short
    /// of the release's: the target is the lead that plays the rest through, capped at what `maxHoldWait`
    /// delivers. Releases it once that lead is held, or when it can't be: the buffer is no longer known, the decode
    /// path's buffer isn't media held ahead, or `holdEscape` passed.
    public mutating func holdToBuffer(bufferSeconds: Double?, enginePaused: Bool, started: Bool,
                                      softwareDecode: Bool = false, duration: TimeInterval? = nil,
                                      position: TimeInterval, at now: TimeInterval) -> HoldStep {
        if let hold {
            if !enginePaused {
                if now - hold.since >= Self.holdResumeGrace { self.hold = nil }
                return .none
            }
            guard let bufferSeconds, !softwareDecode else {
                self.hold = nil
                return .release
            }
            if bufferSeconds >= hold.target {
                self.hold = nil
                return .release
            }
            if now - hold.since >= Self.holdEscape {
                self.hold = nil
                holdGaveUp = true
                return .release
            }
            return .none
        }
        guard started, !enginePaused, !softwareDecode, !holdGaveUp, let bufferSeconds,
              bufferSeconds < Self.starvedBuffer,
              let target = holdTarget(buffer: bufferSeconds, duration: duration, position: position) else {
            return .none
        }
        hold = Hold(target: target, since: now)
        return .begin(target: target)
    }

    /// The viewer paused or played: the engine is theirs again. Returns whether a hold was in progress.
    @discardableResult
    public mutating func endHold() -> Bool {
        defer { hold = nil }
        return hold != nil
    }

    /// The lead to hold for, or nil when a hold can't help or isn't the session's call.
    ///
    /// With the origin delivering `ratio` of what the release needs, each second played drains `1 − ratio` seconds
    /// of lead, so the `remaining` seconds play through on `remaining × (1 − ratio)`. Capped at the lead
    /// `maxHoldWait` delivers. nil with either rate unknown (never read as zero), with a rate that carries the
    /// release, or where the ladder's switch to a fitting release is the better move.
    func holdTarget(buffer: Double, duration: TimeInterval?, position: TimeInterval) -> TimeInterval? {
        guard let arriving = arrivingMbps, let needed = requiredMbps(duration: duration),
              arriving > 0, needed > 0, arriving < needed,
              let total = duration.flatMap({ $0.isFinite && $0 > 0 ? $0 : nil }) ?? runtime else { return nil }
        let ratio = arriving / needed
        guard ratio >= Self.bufferableShare || speedTarget() == nil else { return nil }
        let remaining = max(0, total - position)
        let target = min(remaining * (1 - ratio), Self.maxHoldWait * ratio)
        return target - buffer >= Self.minHoldGain ? target : nil
    }
}
