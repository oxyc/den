import Foundation

/// What the link has actually proven able to deliver, so Den can stop choosing releases too heavy to
/// stream. Learned from playback rather than configured, because the answer differs per home, per debrid
/// account, and per evening.
public struct DeliveryRateEstimate: Codable, Sendable, Equatable {
    /// The sustained rate observed while playback was STARVING — a real capacity measurement.
    public var mbps: Double
    public var measuredAt: Date

    public init(mbps: Double, measuredAt: Date) {
        self.mbps = mbps
        self.measuredAt = measuredAt
    }
}

/// The estimator. Pure and asymmetric by design — see `recording` and `ceiling`.
public enum DeliveryRate {
    /// Below this a reading is a hiccup or a dead link, not a measurement of what the pipe can carry.
    public static let plausibleFloor = 0.5
    /// How much headroom the ceiling regains per day since it was measured.
    public static let recoveryPerDay = 1.5
    /// After this long with no starvation, the estimate is discarded entirely and nothing is constrained.
    public static let expiry: TimeInterval = 7 * 86_400

    /// Fold in a rate observed **while the buffer was draining**, keeping the WORST.
    ///
    /// Only a starving session measures capacity. Once playback is comfortably buffered the player pulls
    /// no faster than it consumes, so throughput reads back the file's own bitrate and says nothing about
    /// the link — learn from that and the estimate collapses onto whatever was last played, then only ever
    /// picks files that small, and can never discover the link improved. Recovery is `ceiling`'s job, not
    /// this one's.
    public static func recording(_ observedMbps: Double,
                                 into existing: DeliveryRateEstimate?,
                                 now: Date) -> DeliveryRateEstimate? {
        guard observedMbps >= plausibleFloor else { return existing }
        guard let existing, existing.mbps <= observedMbps, now.timeIntervalSince(existing.measuredAt) < expiry
        else { return DeliveryRateEstimate(mbps: observedMbps, measuredAt: now) }
        return existing
    }

    /// The rate to plan with — nil meaning "no evidence, constrain nothing".
    ///
    /// Recovers upward with age so a fixed cable, a quieter network or a faster debrid is found by trying
    /// rather than by never trying. A measurement is a fact about one evening, not a property of the setup.
    public static func ceiling(_ estimate: DeliveryRateEstimate?, now: Date) -> Double? {
        guard let estimate else { return nil }
        let age = now.timeIntervalSince(estimate.measuredAt)
        guard age < expiry else { return nil }
        guard age > 0 else { return estimate.mbps }
        return estimate.mbps * pow(recoveryPerDay, age / 86_400)
    }

    /// The largest file that plays through at `mbps` over `runtime`, with a little slack for the fact that
    /// a mean bitrate is not a peak one.
    public static func maxBytes(mbps: Double, runtime: TimeInterval, headroom: Double = 0.9) -> Int? {
        guard mbps > 0, runtime > 0 else { return nil }
        return Int(mbps * 1_000_000 * headroom * runtime / 8)
    }

    /// The release an automatic Play opens, given the ranked list (`sizes` and `ready` in rank order).
    ///
    /// The top-ranked release unless the link has proven it can't carry it: then the first ready release in rank
    /// order whose size plays through at `ceilingMbps`, which is the best quality that fits, since the ranking
    /// already puts quality first. A slow link measured on the last play otherwise lands Play on a 10 GB 4K file it
    /// demonstrably cannot stream. nil (keep the top) without a ceiling or a runtime, when the top fits or reports
    /// no size, or when nothing ready fits: this is a preference, never a filter.
    ///
    /// One rule outranks the ranking: when the top release is not ready and a later one is, the pick is a ready one
    /// (the best that fits the ceiling, else the first). Play never waits on a source that may not be deliverable
    /// while one that is sits further down the list.
    ///
    /// When nothing is ready, the source to prepare is the one whose availability tier (`tiers`, rank order) says
    /// it is likeliest to prepare quickly: strong before fair before weak, the ranking breaking ties
    /// (`SourceAvailability.preparationPick`).
    public static func autoPickIndex(sizes: [Int?], ready: [Bool], runtime: TimeInterval?,
                                     ceilingMbps: Double?, tiers: [SourceAvailabilityTier?] = []) -> Int? {
        let limit = ceilingMbps.flatMap { mbps in runtime.flatMap { maxBytes(mbps: mbps, runtime: $0) } }
        if ready.first == false, let firstReady = ready.firstIndex(of: true) {
            let fitting = limit.flatMap { limit in
                ready.indices.first { ready[$0] && sizes.indices.contains($0)
                    && sizes[$0].map { $0 > 0 && $0 <= limit } == true }
            }
            return fitting ?? firstReady
        }
        if !ready.contains(true), let pick = SourceAvailability.preparationPick(tiers: tiers) {
            return pick > 0 ? pick : nil
        }
        guard let maxBytes = limit, let top = sizes.first, let topBytes = top, topBytes > maxBytes else { return nil }
        return sizes.indices.first { index in
            index > 0 && ready.indices.contains(index) && ready[index]
                && sizes[index].map { $0 > 0 && $0 <= maxBytes } == true
        }
    }

    /// How long after a source opens its origin download is judged (see `startupShortfall`).
    public static let startupWindow: TimeInterval = 20

    /// The origin rate a source's first seconds proved, when that rate is short of the release's own bitrate.
    ///
    /// `bytes` is what the engine pulled from the SOURCE (not its loopback) over `seconds` since the open. A rate at
    /// or above the bitrate says nothing, and nil is returned. nil too before `startupWindow`, or without a known
    /// bitrate. A rate below it is evidence only from a window in which the reader starved: a reader with a full
    /// window parks, and its mean then reads the playback rate, which the caller rules out first
    /// (`PlaybackSession.WindowBuffer`).
    public static func startupShortfall(bytes: Int64, seconds: TimeInterval, releaseMbps: Double?) -> Double? {
        guard seconds >= startupWindow, let releaseMbps, releaseMbps > 0, bytes >= 0 else { return nil }
        let measured = Double(bytes) * 8 / 1_000_000 / seconds
        return measured < releaseMbps ? measured : nil
    }

    /// A download rate that can't carry the release, in whole Mbps for showing to the viewer.
    public struct Shortfall: Equatable, Sendable {
        public let arrivingMbps: Int
        public let neededMbps: Int

        public init(arrivingMbps: Int, neededMbps: Int) {
            self.arrivingMbps = arrivingMbps
            self.neededMbps = neededMbps
        }
    }

    /// Below this share of what the release needs, the download rate is the reason for a stall. Closer to the
    /// need than that, the stall could as well be a burst gap or the release, and a rate line would mislead.
    public static let shortfallShare = 0.9

    /// The shortfall to show while playback is starved, or nil when the rate does not explain the stall.
    ///
    /// `arriving` is the measured link rate and `needed` the release's own (size over runtime); nil or below
    /// `plausibleFloor` is "not known / stopped", never a slow-download rate. The two must also differ once rounded,
    /// so the viewer never reads "Downloading at 22 Mbps — this release needs 22 Mbps".
    public static func shortfall(arrivingMbps arriving: Double?, neededMbps needed: Double?) -> Shortfall? {
        guard let arriving, let needed, arriving >= plausibleFloor, needed > 0,
              arriving < needed * shortfallShare else {
            return nil
        }
        let shown = Shortfall(arrivingMbps: Int(arriving.rounded()), neededMbps: Int(needed.rounded()))
        return shown.arrivingMbps < shown.neededMbps ? shown : nil
    }
}
