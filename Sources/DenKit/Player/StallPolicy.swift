import Foundation

/// The stall ladder's *decisions*, as pure functions of what was observed.
///
/// Every one of these rules was written after a specific failure — a false "Reconnecting…" over a healthy
/// stream, a decode blamed for a network dip, twenty releases walked and marked dead in a night — and each
/// lived inside `PlayerModel`, reachable only through a stub backend and a running watchdog. That is a poor
/// place for logic this easy to get subtly wrong: the interesting cases are combinations of a few flags,
/// and they should be enumerable in a table rather than staged through a fake player.
///
/// So the judgements live here, take everything they need as arguments, and touch nothing. `PlayerModel`
/// keeps the state, the timers and the actions.
public enum StallPolicy {
    /// What the engine said, for the log line: the whole point of reading it is being able to tell these apart
    /// after the fact instead of guessing from a frozen picture.
    public static func describe(_ stall: PlaybackStall?) -> String {
        switch stall {
        case .reconnecting: "source reconnecting"
        case .rebuffering: "buffer underrun"
        case .seeking: "seeking"
        case .some(.none): "engine reports playing"
        case nil: "engine phase unknown"
        }
    }

    // MARK: - What the delivery looks like

    /// Whether bytes are measurably arriving, from a health snapshot: true or false only when something was
    /// measured, nil when nothing could be — "unknown", never "dead".
    ///
    /// The measured link rate answers when there is one: it is measured over the seconds bytes actually arrived
    /// in. Without it, only a positive demuxer figure counts: the reader fetches a large range and then parks on
    /// backpressure, so a zero there proves nothing.
    public static func arriving(_ telemetry: PlaybackTelemetry?) -> Bool? {
        guard let telemetry else { return nil }
        if let observed = telemetry.throughputMbps { return observed >= 0.05 }
        if let demuxed = telemetry.bitrateMbps, demuxed >= 0.05 { return true }
        return nil
    }

    /// Is the source still delivering, and is the DECODER the thing that can't keep up?
    ///
    /// Taken from the engine's reported phase when it has one, and inferred from the arrival rate only when
    /// it doesn't (an older backend, or the AVPlayer-HLS live path, which has no reader to report). Decode
    /// starvation needs positive evidence the bytes are flowing, not merely an absence of evidence they
    /// aren't — a stream nobody can measure is not a stream whose decoder is at fault.
    ///
    /// - Parameters:
    ///   - arriving: whether bytes are measurably arriving; nil when nothing could be measured.
    ///   - softwareDecode: whether this release is on the software path. Hardware decode is never starved.
    public static func delivery(reported: PlaybackStall?, arriving: Bool?,
                                softwareDecode: Bool) -> (fetching: Bool, decodeStarved: Bool) {
        let fetching: Bool
        switch reported {
        case .reconnecting: fetching = false               // the source connection itself is in trouble
        case .rebuffering, .some(.none): fetching = true    // healthy connection, just not enough of it
        case .seeking, nil: fetching = arriving ?? true     // unknown ⇒ patient, never "dead"
        }
        // Decode starvation means the transport is FINE and the frames still aren't coming. When the engine
        // has a verdict it DECIDES that — it must not be one term of an OR with a rate reading, because the
        // rate agrees with the wrong answer: throughput is measured over the seconds bytes actually arrived
        // in, so a throttled origin "reads a steady 2.10 Mbps" (the engine's words) through the very
        // underrun it is reporting. Reading that as healthy delivery is what told a viewer whose AV1 stream
        // hit a network dip that their release couldn't decode on this Apple TV.
        let deliveringFine: Bool
        switch reported {
        case .rebuffering, .reconnecting: deliveringFine = false   // the engine says bytes are the problem
        case .some(.none): deliveringFine = true                   // it says playback is otherwise normal
        case .seeking, nil: deliveringFine = arriving == true       // no verdict — fall back to measurement
        }
        return (fetching, deliveringFine && softwareDecode)
    }

    // MARK: - How long to wait

    /// How long a frozen playhead is tolerated before the ladder acts.
    ///
    /// A confirmed rebuffer earns the longest wait: it is the one case the engine tells us the stream
    /// itself is fine and only the bytes are late. A decode-bound stall earns the shortest — waiting cannot
    /// make a device faster.
    public static func patience(reported: PlaybackStall?, decodeStarved: Bool, fetching: Bool,
                                timing: Timing) -> TimeInterval {
        let base = PlaybackFallback.stallTimeout(networkActive: fetching,
                                                 frozen: timing.frozen, buffering: timing.buffering)
        var timeout = decodeStarved ? base : base * timing.sourcePatience
        if reported == .rebuffering, !decodeStarved { timeout *= timing.rebufferPatience }
        return timeout
    }

    /// The dials the patience calculation reads. Grouped rather than passed loose because they are one
    /// setting, not four — and because a future "fast / balanced / stall-first" profile is then a choice of
    /// `Timing`, not a change to every call site.
    public struct Timing: Sendable, Equatable {
        /// Frozen with a dry pipe — the shortest wait, since nothing is coming.
        public let frozen: TimeInterval
        /// Frozen while bytes still arrive — a slow (re)buffer, which deserves longer.
        public let buffering: TimeInterval
        /// Scales both, by how much is left to fall back to.
        public let sourcePatience: Double
        /// Extra multiplier for a rebuffer the engine has confirmed — the one stall we know isn't a broken
        /// stream.
        public let rebufferPatience: Double

        public init(frozen: TimeInterval, buffering: TimeInterval,
                    sourcePatience: Double, rebufferPatience: Double) {
            self.frozen = frozen
            self.buffering = buffering
            self.sourcePatience = sourcePatience
            self.rebufferPatience = rebufferPatience
        }
    }

    // MARK: - Whether this source has earned anything

    /// Whether a source has played long enough, uninterrupted, to forgive the budget spent before it.
    ///
    /// Borrowed wholesale from the same rule in VortX's stall policy: a release that frames for a moment
    /// and stalls again has proved nothing, and crediting it is what lets a reload loop run forever.
    /// `steadySince` nil means the picture is not currently advancing at all.
    public static func hasProvedItself(steadySince: Date?, now: Date, provingRun: TimeInterval) -> Bool {
        guard let steadySince else { return false }
        return now.timeIntervalSince(steadySince) >= provingRun
    }

    /// Whether a frozen picture should be waited out because the engine already holds plenty ahead.
    ///
    /// With ten seconds or more buffered the bytes are not the problem — the player has stopped consuming
    /// them. Switching source for that spends a release, and a reload throws the whole on-disk read-ahead
    /// away, to fix something the engine's own item revive usually fixes first. So wait; past `patience` it
    /// is a stall like any other.
    public static func bufferedThroughFreeze(bufferSeconds: Double?, frozenFor: TimeInterval,
                                             minimumBuffer: Double = 10, patience: TimeInterval = 60) -> Bool {
        guard let bufferSeconds, bufferSeconds >= minimumBuffer else { return false }
        return frozenFor < patience
    }

    /// Whether a seek whose refill has stopped growing should be issued again.
    ///
    /// After a seek the engine refills from the new position; when the buffered amount stops growing the
    /// range read under it is stuck, and re-issuing the same seek drops it. Keyed on growth, never on time
    /// alone, because each seek restarts the engine's producer.
    public static func shouldReissueSeek(refillStalledFor: TimeInterval, reissued: Int,
                                         after: TimeInterval = 8, maxReissues: Int = 2) -> Bool {
        refillStalledFor >= after && reissued < maxReissues
    }

    /// Whether a reported seek still excuses a frozen picture.
    ///
    /// It does — but not forever. Held open-endedly this re-armed the watchdog on every tick, so an engine
    /// stuck in `seeking` disabled every recovery Den has: observed with the playhead frozen and throughput
    /// at 0.0 Mbps for minutes and nothing escalating. Past the bound it is a stall wearing a seek's clothes.
    public static func seekStillExcuses(_ reported: PlaybackStall?, seekingSince: Date?, now: Date,
                                        patience: TimeInterval) -> Bool {
        guard reported == .seeking, let seekingSince else { return reported == .seeking }
        return now.timeIntervalSince(seekingSince) < patience
    }
}
