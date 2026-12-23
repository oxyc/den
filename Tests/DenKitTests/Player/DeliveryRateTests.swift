import Foundation
import Testing
@testable import DenKit

/// The estimator has to be asymmetric: it may only LEARN from starvation, and it must RECOVER on its own.
/// Get either half wrong and it either never protects playback, or it locks quality down forever.
@Suite("DeliveryRate — learned from starvation, recovered by time")
struct DeliveryRateTests {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test("the worst starving observation wins")
    func test_keepsTheWorst() {
        var e = DeliveryRate.recording(20, into: nil, now: t0)
        e = DeliveryRate.recording(13, into: e, now: t0)
        e = DeliveryRate.recording(18, into: e, now: t0)   // better, but not evidence of more capacity
        #expect(e?.mbps == 13)
    }

    @Test("an implausible reading is not a measurement")
    func test_ignoresNoise() {
        let e = DeliveryRate.recording(13, into: nil, now: t0)
        #expect(DeliveryRate.recording(0, into: e, now: t0)?.mbps == 13)
    }

    @Test("no evidence constrains nothing")
    func test_noEstimateNoCeiling() {
        #expect(DeliveryRate.ceiling(nil, now: t0) == nil)
    }

    @Test("the ceiling recovers with age, so a fixed link is discovered by trying")
    func test_recoversUpward() {
        let e = DeliveryRateEstimate(mbps: 13, measuredAt: t0)
        let sameDay = DeliveryRate.ceiling(e, now: t0)!
        let nextDay = DeliveryRate.ceiling(e, now: t0.addingTimeInterval(86_400))!
        #expect(sameDay == 13)
        #expect(nextDay > sameDay)
        #expect(nextDay == 13 * DeliveryRate.recoveryPerDay)
    }

    @Test("a stale measurement is forgotten rather than believed forever")
    func test_expires() {
        let e = DeliveryRateEstimate(mbps: 13, measuredAt: t0)
        #expect(DeliveryRate.ceiling(e, now: t0.addingTimeInterval(DeliveryRate.expiry + 1)) == nil)
        // ...and a fresh starvation after expiry replaces it outright, rather than being held to the old worst.
        let refreshed = DeliveryRate.recording(30, into: e, now: t0.addingTimeInterval(DeliveryRate.expiry + 1))
        #expect(refreshed?.mbps == 30)
    }

    @Test("tonight's numbers: a 7GB episode cannot play through 13 Mbps and a 4GB one can")
    func test_realWorldPick() {
        let runtime: TimeInterval = 3084          // 51 min
        let cap = DeliveryRate.maxBytes(mbps: 13, runtime: runtime)!
        let sevenGB = 7 * 1024 * 1024 * 1024
        let fourGB = 4 * 1024 * 1024 * 1024
        #expect(sevenGB > cap)                    // ~19.5 Mbps — cannot play through
        #expect(fourGB < cap)                     // ~11 Mbps — fits
    }

    @Test("the iPad night of 2026-11-21: a measured 9 Mbps lands Play on the 1080p, not the 4K at the top")
    func test_autoPickSkipsTheTopTheLinkCannotCarry() {
        let gib = 1_073_741_824
        let runtime: TimeInterval = 58 * 60
        // Ranked: two 2160p DV releases (10.25 and 6.5 GiB), an uncached 1080p, a ready 1080p (3 GiB), a 720p.
        // 9 Mbps with 10% headroom carries ~3.5 GB over 58 minutes.
        let sizes: [Int?] = [10 * gib + gib / 4, 6 * gib + gib / 2, 2 * gib + gib / 2, 3 * gib, gib / 2]
        let ready = [true, true, false, true, true]
        #expect(DeliveryRate.autoPickIndex(sizes: sizes, ready: ready, runtime: runtime, ceilingMbps: 9) == 3,
                "the best-ranked READY release that plays through at 9 Mbps; an uncached one is never auto-picked")
        #expect(DeliveryRate.autoPickIndex(sizes: sizes, ready: ready, runtime: runtime, ceilingMbps: 60) == nil,
                "a link that carries the top keeps the top")
        #expect(DeliveryRate.autoPickIndex(sizes: sizes, ready: ready, runtime: runtime, ceilingMbps: nil) == nil,
                "no measurement constrains nothing")
        #expect(DeliveryRate.autoPickIndex(sizes: sizes, ready: ready, runtime: nil, ceilingMbps: 9) == nil)
        #expect(DeliveryRate.autoPickIndex(sizes: [nil] + sizes.dropFirst(), ready: ready, runtime: runtime,
                                           ceilingMbps: 9) == nil, "a top with no size is not known to be too big")
        #expect(DeliveryRate.autoPickIndex(sizes: sizes, ready: ready, runtime: runtime, ceilingMbps: 0.6) == nil,
                "nothing fitting keeps the ranked order")
    }

    @Test("a startup window records the origin rate only when it is short of the release's bitrate")
    func test_startupShortfall() {
        // 4K at ~25 Mbps; 20 s pulled 22.5 MB from the origin = 9 Mbps.
        #expect(DeliveryRate.startupShortfall(bytes: 22_500_000, seconds: 20, releaseMbps: 25) == 9)
        // The same bytes against a 6 Mbps 1080p: the link kept up, so the mean proves nothing about capacity.
        #expect(DeliveryRate.startupShortfall(bytes: 22_500_000, seconds: 20, releaseMbps: 6) == nil)
        #expect(DeliveryRate.startupShortfall(bytes: 1_000, seconds: 10, releaseMbps: 25) == nil,
                "too early to judge")
        #expect(DeliveryRate.startupShortfall(bytes: 1_000, seconds: 30, releaseMbps: nil) == nil,
                "without a bitrate there is nothing to be short of")
    }

    @Test("an away measurement never caps the home estimate")
    func test_awayIsItsOwnEstimate() throws {
        let defaults = try #require(UserDefaults(suiteName: "DeliveryRateTests.away.\(UUID().uuidString)"))
        DeliveryRateStore.record(9, mode: .ready, network: .away, now: t0, defaults: defaults)
        #expect(DeliveryRateStore.ceiling(.ready, network: .away, now: t0, defaults: defaults) == 9)
        #expect(DeliveryRateStore.ceiling(.ready, network: .home, now: t0, defaults: defaults) == nil)
        DeliveryRateStore.record(13, mode: .ready, now: t0, defaults: defaults)
        #expect(defaults.data(forKey: "den.deliveryRate.ready") != nil)
        #expect(DeliveryRateStore.ceiling(.ready, network: .away, now: t0, defaults: defaults) == 9)
    }

    @Test("a stall shows the rate only when the rate explains it")
    func test_shortfall() {
        // The 1080p release from 2026-10-30: 2.8 Mbps arriving for a 6.9 Mbps file.
        #expect(DeliveryRate.shortfall(arrivingMbps: 2.8, neededMbps: 6.9)
                == .init(arrivingMbps: 3, neededMbps: 7))
        #expect(DeliveryRate.shortfall(arrivingMbps: 21.9, neededMbps: 28.2)
                == .init(arrivingMbps: 22, neededMbps: 28))
        // Within a tenth of the need: a burst gap or the release could as well be the cause.
        #expect(DeliveryRate.shortfall(arrivingMbps: 21.9, neededMbps: 23.5) == nil)
        #expect(DeliveryRate.shortfall(arrivingMbps: 40, neededMbps: 28) == nil)
        // Never "needs 1 Mbps" against 1 Mbps arriving once rounded.
        #expect(DeliveryRate.shortfall(arrivingMbps: 0.6, neededMbps: 0.8) == nil)
        // Unknown or below plausibleFloor (0 Mbps / stopped / unmeasured remote HLS) is never a slow-download rate.
        #expect(DeliveryRate.shortfall(arrivingMbps: nil, neededMbps: 28) == nil)
        #expect(DeliveryRate.shortfall(arrivingMbps: 0, neededMbps: 34) == nil)
        #expect(DeliveryRate.shortfall(arrivingMbps: 0.4, neededMbps: 34) == nil)
        #expect(DeliveryRate.shortfall(arrivingMbps: 0.5, neededMbps: 34)
                == .init(arrivingMbps: 1, neededMbps: 34))
        #expect(DeliveryRate.shortfall(arrivingMbps: 10, neededMbps: nil) == nil)
    }
}
