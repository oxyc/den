import Foundation

/// The measured-rate picks of the shared session: what the origin delivers, and which release an
/// automatic move or a suggestion lands on because of it. Split from `PlaybackSession.swift` so that file stays
/// about the ladder; the stored state lives there.
extension PlaybackSession {
    /// What the link has proven able to deliver, per delivery path (`DeliveryRateStore.Mode`).
    public struct Rates: Sendable, Equatable {
        public var ready: Double?
        public var prepared: Double?

        public init(ready: Double? = nil, prepared: Double? = nil) {
            self.ready = ready
            self.prepared = prepared
        }

        mutating func set(_ mbps: Double, isReady: Bool) {
            if isReady { ready = mbps } else { prepared = mbps }
        }
    }

    /// The engine's origin byte count at a moment on the caller's clock.
    struct OriginSample: Sendable, Equatable {
        let at: TimeInterval
        let bytes: Int64
    }

    /// The forward buffer over a delivery window, from `sample`'s readings.
    ///
    /// A buffer that held through the window while the picture played kept pace with it, so the link kept up: the
    /// engine's reader filled its window and then parked on backpressure, and the origin's mean over the window is
    /// the release's own bitrate, not the link's limit. Only a buffer that ran dry, or was dry when the window
    /// closed, says the reader was pulling as fast as the link allows.
    struct WindowBuffer: Sendable, Equatable {
        /// The latest reading; nil before one, or once the backend stopped reporting it.
        var last: Double?
        /// It held at least `starvedBuffer` at some reading in the window.
        var filled = false
        /// It ran dry after it had filled: an underrun inside the window.
        var ranDry = false

        mutating func note(_ seconds: Double?) {
            last = seconds
            guard let seconds else { return }
            if seconds >= PlaybackSession.starvedBuffer {
                filled = true
            } else if filled {
                ranDry = true
            }
        }

        /// The buffer held from its fill to the window's end. An unknown buffer (the software path reports none)
        /// never counts as held.
        var held: Bool { !ranDry && last.map { $0 >= PlaybackSession.starvedBuffer } == true }

        /// A window starting from the reading in hand.
        func restarted() -> WindowBuffer {
            WindowBuffer(last: last, filled: last.map { $0 >= PlaybackSession.starvedBuffer } == true)
        }
    }

    /// The rate to plan a ready source with: this session's measurement, else the stored one.
    public var planningMbps: Double? { measuredRates.ready ?? storedRates.ready }

    /// The rate to plan a source that needed preparation with.
    public var planningPreparedMbps: Double? { measuredRates.prepared ?? storedRates.prepared }

    /// The largest file that plays through at `mbps` over the runtime, or nil when either is unknown.
    private func maxBytes(at mbps: Double?) -> Int? {
        guard let mbps, let runtime else { return nil }
        return DeliveryRate.maxBytes(mbps: mbps, runtime: runtime)
    }

    /// The candidate an automatic Play opens first: the top-ranked one, unless the rate the session plans with
    /// says it can't play through, then the best ready release that does (`DeliveryRate.autoPickIndex`, the rule
    /// the touch player applies to its list too). A ready release is picked over a top one that isn't. 0 without a
    /// rate, a runtime, or a fitting release, and always when the viewer chose the first source themselves.
    public func firstPick() -> Int {
        guard !viewerChosen.contains(0) else { return 0 }
        return DeliveryRate.autoPickIndex(sizes: candidates.map(\.sizeBytes), ready: candidates.map(\.isReady),
                                          runtime: runtime, ceilingMbps: planningMbps) ?? 0
    }

    /// The first ready candidate after the current one, in rank order, whose size plays through at
    /// `planningMbps`. nil without a rate, a runtime, or a fitting release: a preference, never a filter.
    public func nextFitting() -> Int? {
        guard let limit = maxBytes(at: planningMbps) else { return nil }
        return candidates.indices.first { i in
            movable(i) && candidates[i].isReady && candidates[i].sizeBytes.map { $0 > 0 && $0 <= limit } == true
        }
    }

    /// The release to escape to when the current one can't be sustained: the best that fits the proven rate,
    /// else the best-ranked ready one a real step lighter (85% of the current size or less), else the next ready.
    /// Forward only, like every automatic move: what lies behind was already tried.
    public func lighterAlternative() -> Int? {
        if let fitting = nextFitting() { return fitting }
        guard let size = current?.sizeBytes else { return nextReady() }
        let ceiling = Int(Double(size) * 0.85)
        return candidates.indices.first { i in
            movable(i) && candidates[i].isReady && candidates[i].sizeBytes.map { $0 > 0 && $0 <= ceiling } == true
        } ?? nextReady()
    }

    /// The smaller release to suggest while the current one can't keep up (the stuck prompt, a download wait).
    ///
    /// With a proven rate, the best-ranked other release that plays through at it and is smaller than this one:
    /// a ~9 Mbps link is offered a good 1080p of 3–4 GB, not the 587 MiB file the list happens to end on. Its
    /// pipe decides the rate: a release still to be fetched is judged by what fetches have delivered. Without a
    /// rate, only which download finishes first matters, so the smallest, and only when it is a real step down
    /// (70% of the current size or less): restarting a fetch for a marginal saving loses more than it gains.
    public func suggestedAlternative(liveMbps: Double? = nil) -> Int? {
        guard let size = current?.sizeBytes else { return nil }
        let others = candidates.indices.filter { $0 != index && candidates[$0].sizeBytes.map { $0 > 0 } == true }
        let readyFirst = others.filter { candidates[$0].isReady } + others.filter { !candidates[$0].isReady }
        let live = liveMbps.flatMap { $0 >= DeliveryRate.plausibleFloor ? $0 : nil }
        let readyRate = [planningMbps, live].compactMap { $0 }.min()
        let preparedRate = [planningPreparedMbps, live].compactMap { $0 }.min()
        if runtime != nil, readyRate != nil || preparedRate != nil {
            let fitting = readyFirst.first { i in
                let rate = candidates[i].usesReadyRate ? readyRate : preparedRate
                guard let limit = maxBytes(at: rate), let bytes = candidates[i].sizeBytes else { return false }
                return bytes <= limit && bytes < size
            }
            if let fitting { return fitting }
        }
        let ceiling = Int(Double(size) * 0.7)
        let readyPool = readyFirst.filter { candidates[$0].isReady && (candidates[$0].sizeBytes ?? .max) <= ceiling }
        let pool = readyPool.isEmpty
            ? readyFirst.filter { (candidates[$0].sizeBytes ?? .max) <= ceiling }
            : readyPool
        return pool.min { (candidates[$0].sizeBytes ?? 0) < (candidates[$1].sizeBytes ?? 0) }
    }

    /// The current candidate's engine opened: its origin delivery is judged from here.
    /// `originBytes` is the engine's count of bytes pulled from the source (never its loopback), `now` any
    /// monotonic clock in seconds.
    public mutating func opened(originBytes: Int64?, at now: TimeInterval) {
        deliveryWindow = OriginSample(at: now, bytes: originBytes ?? 0)
        windowBuffer = WindowBuffer()
    }

    /// Feed the origin byte count; once `DeliveryRate.startupWindow` has passed since the open, judge it.
    ///
    /// Returns the rate the origin delivered when it fell short of what the release needs (`requiredMbps`), which
    /// the session then plans with and the caller remembers for the next play. nil otherwise, and every later
    /// call for this load is nil: one judgement per load. Nothing is downloaded to measure it; these are the
    /// bytes the engine was pulling anyway.
    ///
    /// While `paused` nothing is judged and the window starts again from here: the engine may stop reading while
    /// paused (the software path parks its demuxer), so bytes over a window that held a pause would read as a
    /// slow link, and a pause must never count as one. The same for a window whose forward buffer held
    /// (`WindowBuffer.held`): its reader was resting on a full window, so its mean is the release's bitrate, not
    /// the link's. The judgement waits for a window in which the buffer ran dry.
    public mutating func originDelivered(bytes: Int64?, at now: TimeInterval, duration: TimeInterval?,
                                         paused: Bool = false) -> Double? {
        if paused, let window = deliveryWindow {
            deliveryWindow = OriginSample(at: now, bytes: bytes ?? window.bytes)
            windowBuffer = windowBuffer.restarted()
            return nil
        }
        guard let window = deliveryWindow, let bytes, now - window.at >= DeliveryRate.startupWindow,
              let current else { return nil }
        if windowBuffer.held {
            deliveryWindow = OriginSample(at: now, bytes: bytes)
            windowBuffer = windowBuffer.restarted()
            return nil
        }
        deliveryWindow = nil
        guard let measured = DeliveryRate.startupShortfall(bytes: bytes - window.bytes, seconds: now - window.at,
                                                           releaseMbps: requiredMbps(duration: duration)),
              measured >= DeliveryRate.plausibleFloor else { return nil }
        measuredRates.set(measured, isReady: current.usesReadyRate)
        loadIsShort = true
        playingNormallySince = nil   // a shortfall just found is shown, even over a picture that plays

        return measured
    }

    /// The rate the current release needs: the engine's measured bitrate of what it has played (`playedMbps`) once
    /// it has played something, before that its listed size over `duration`, else the runtime. A listed size can
    /// be wrong (a season pack's total listed for one episode read 112 Mbps for a 16 Mbps file); what the engine
    /// played is the file itself. Other candidates are still ranked by their listed size.
    public func requiredMbps(duration: TimeInterval?) -> Double? {
        if let playedMbps { return playedMbps }
        let seconds = (duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? runtime
        return current?.sizeBytes.flatMap { size in seconds.map { Double(size) * 8 / 1_000_000 / $0 } }
    }
}
