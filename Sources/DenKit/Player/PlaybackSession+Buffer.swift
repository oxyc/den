import Foundation

/// "Show what's happening" and "keep downloading ahead": the one projection of delivery
/// both players render, and each load's read-ahead window. Split from `PlaybackSession.swift` so that file stays
/// about the ladder; the stored state lives there.
extension PlaybackSession {
    /// The delivery facts shown while a source loads, buffers or runs short of what it needs.
    public struct BufferStatus: Sendable, Equatable {
        /// Seconds of the release held ahead of the playhead, while the picture waits for more (or a play-through
        /// wait is shown).
        public let readySeconds: Int?
        /// The origin's rate against the release's, while the first is short of the second.
        public let shortfall: DeliveryRate.Shortfall?
        /// Whole minutes until the rest plays through without stopping, from the measured rate (`playThroughWait`).
        public let playsThroughInMinutes: Int?
        /// The session paused the picture to build a lead (`holdToBuffer`), so the viewer is told it stopped on
        /// purpose and resumes by itself.
        public let holding: Bool

        public init(readySeconds: Int?, shortfall: DeliveryRate.Shortfall?, playsThroughInMinutes: Int? = nil,
                    holding: Bool = false) {
            self.readySeconds = readySeconds
            self.shortfall = shortfall
            self.playsThroughInMinutes = playsThroughInMinutes
            self.holding = holding
        }

        /// `readySeconds` in whole minutes from a minute up, the unit a long lead is read in ("4 min ready").
        public var readyMinutes: Int? { readySeconds.flatMap { $0 >= 60 ? $0 / 60 : nil } }
    }

    // MARK: - Read-ahead

    /// The engine's forward window for an ordinary load, in ~4 s segments: about ten minutes ahead.
    public static let standardReadAhead = 150
    /// The window for a link close to or under the release's bitrate: as much of the release as the device can
    /// hold. AetherEngine clamps it to the source and parks the producer at a quarter of the free space, and the
    /// session cache goes with the session; nothing is stored anywhere but this device.
    public static let wholeSourceReadAhead = Int.max
    /// A link under this multiple of the release's bitrate reads ahead as far as it can.
    public static let readAheadHeadroom = 1.2

    /// The forward window for the load being opened: the whole source when the rate the session plans this
    /// release's pipe with (measured, else stored) is under `readAheadHeadroom` × its bitrate, so a slow but
    /// steady link builds a growing lead; the standard window otherwise, or with nothing known. The engine
    /// fixes the window at load, so a rate measured mid-load applies from the next load on.
    public mutating func readAheadSegments(duration: TimeInterval?) -> Int {
        guard let current, let needed = requiredMbps(duration: duration),
              let rate = current.usesReadyRate ? planningMbps : planningPreparedMbps,
              rate < needed * Self.readAheadHeadroom else {
            readsWholeSource = false
            return Self.standardReadAhead
        }
        readsWholeSource = true
        return Self.wholeSourceReadAhead
    }

    /// How long to wait before playing the rest through without stopping.
    ///
    /// With `lead` seconds held ahead and the origin delivering `arriving` against the release's `needed`, every
    /// second of waiting or playing adds `arriving / needed` seconds of media. Playing the `remaining` seconds
    /// through needs `lead + (wait + remaining) × ratio ≥ remaining`. nil when it already plays through, or a term
    /// is unknown or zero.
    public static func playThroughWait(lead: TimeInterval, arrivingMbps arriving: Double, neededMbps needed: Double,
                                       remaining: TimeInterval) -> TimeInterval? {
        guard arriving > 0, needed > 0, remaining > 0, arriving < needed else { return nil }
        let ratio = arriving / needed
        let wait = (remaining * (1 - ratio) - lead) / ratio
        return wait > 0 ? wait : nil
    }

    // MARK: - What the viewer is told

    /// How far back `arrivingMbps` looks.
    public static let rateWindow: TimeInterval = 10
    /// Ahead of the playhead by this much, the engine's reader may be parked on a full window, so a low rate then
    /// is the reader resting, not the link's limit.
    public static let parkedBuffer: TimeInterval = 60
    /// How long the status stays up once playback runs normally (`bufferStatus`).
    public static let statusLinger: TimeInterval = 5

    /// The rate the origin delivered over the last `rateWindow` seconds, from `sample`'s byte counts. nil until the
    /// samples span half the window: unknown, never zero.
    public var arrivingMbps: Double? {
        guard let first = originSamples.first, let last = originSamples.last,
              last.at - first.at >= Self.rateWindow / 2, last.bytes >= first.bytes else { return nil }
        return Double(last.bytes - first.bytes) * 8 / 1_000_000 / (last.at - first.at)
    }

    /// What to show now, or nil for nothing.
    ///
    /// `waiting` is the caller's "the picture is waiting for data": loading, buffering or stalled, never paused.
    /// While waiting, the seconds held ahead are shown, and the rate whenever it is short. While playing, the rate
    /// is shown only when this load's startup proved it short (`loadIsShort`) and the lead is small enough that the
    /// reader can't be resting on a full window. `softwareDecode`: that path's buffer is a decoded-frame cushion,
    /// not media held ahead, so it is never shown as seconds ready. The comparison itself is
    /// `DeliveryRate.shortfall`: both figures known, and different once rounded.
    ///
    /// While paused, or while the rate is shown, the wait until the rest plays through (`playThroughWait`) is
    /// added with the seconds held ahead: "4 min ready · plays through without stopping in ~32 min". `position`
    /// is the playhead, for what remains.
    ///
    /// A hold (`isHolding`) is the picture waiting for data, whatever the engine's paused state says.
    ///
    /// The status never sits over healthy playback: once the picture plays normally (not waiting, paused or
    /// holding, and its buffer not draining, `isDraining`) it is shown for `statusLinger` more, then hidden until
    /// the picture waits again. A shortfall just found (`originDelivered`) gets the same `statusLinger`. `now` is
    /// any monotonic clock in seconds.
    public mutating func bufferStatus(bufferSeconds: Double?, waiting: Bool, paused: Bool = false,
                                      softwareDecode: Bool, duration: TimeInterval?, position: TimeInterval? = nil,
                                      at now: TimeInterval) -> BufferStatus? {
        let waiting = waiting || isHolding
        let paused = paused && !isHolding
        if waiting || paused || isDraining {
            playingNormallySince = nil
        } else {
            let since = playingNormallySince ?? now
            playingNormallySince = since
            if now - since >= Self.statusLinger { return nil }
        }
        let lead = softwareDecode ? nil : bufferSeconds.map { max(0, $0) }
        // A reader resting on a full standard window delivers little, which is not the link's limit.
        let rateTrusted = readsWholeSource || (lead ?? 0) < Self.parkedBuffer
        let needed = requiredMbps(duration: duration)
        let showsRate = waiting || (loadIsShort && rateTrusted)
        let shortfall = showsRate ? DeliveryRate.shortfall(arrivingMbps: arrivingMbps, neededMbps: needed) : nil
        var minutes: Int?
        if paused || shortfall != nil, rateTrusted, let lead, let needed, let arriving = arrivingMbps,
           let total = duration.flatMap({ $0.isFinite && $0 > 0 ? $0 : nil }) ?? runtime, let position,
           let wait = Self.playThroughWait(lead: lead, arrivingMbps: arriving, neededMbps: needed,
                                           remaining: total - position) {
            minutes = Int((wait / 60).rounded(.up))
        }
        let ready = waiting || minutes != nil ? lead.map { Int($0.rounded(.down)) } : nil
        guard ready != nil || shortfall != nil || minutes != nil || isHolding else { return nil }
        return BufferStatus(readySeconds: ready, shortfall: shortfall, playsThroughInMinutes: minutes,
                            holding: isHolding)
    }
}
