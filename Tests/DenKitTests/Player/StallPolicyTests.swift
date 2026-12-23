import Foundation
import Testing
@testable import DenKit

/// Every rule here cost a real failure to learn, and each was previously reachable only through a stub
/// backend and a running watchdog. As plain functions the interesting cases are a table.
@Suite("StallPolicy — the judgements, without a player")
struct StallPolicyTests {
    private let timing = StallPolicy.Timing(frozen: 8, buffering: 30, sourcePatience: 2, rebufferPatience: 3)

    @Test("a freeze over a full buffer is waited out, then treated as a stall")
    func test_bufferedThroughFreeze() {
        #expect(StallPolicy.bufferedThroughFreeze(bufferSeconds: 240, frozenFor: 20))
        #expect(!StallPolicy.bufferedThroughFreeze(bufferSeconds: 240, frozenFor: 61))
        #expect(!StallPolicy.bufferedThroughFreeze(bufferSeconds: 3, frozenFor: 20))
        #expect(!StallPolicy.bufferedThroughFreeze(bufferSeconds: nil, frozenFor: 20), "unknown is not full")
    }

    @Test("arrival is measured or unknown, never a guessed zero")
    func test_arriving() {
        func telemetry(bitrate: Double?, throughput: Double?) -> PlaybackTelemetry {
            PlaybackTelemetry(engine: "stub", bitrateMbps: bitrate, throughputMbps: throughput)
        }
        #expect(StallPolicy.arriving(nil) == nil)
        #expect(StallPolicy.arriving(telemetry(bitrate: nil, throughput: nil)) == nil)
        #expect(StallPolicy.arriving(telemetry(bitrate: 0, throughput: nil)) == nil, "a parked reader proves nothing")
        #expect(StallPolicy.arriving(telemetry(bitrate: 12, throughput: nil)) == true)
        #expect(StallPolicy.arriving(telemetry(bitrate: 12, throughput: 0)) == false, "the measured rate answers")
        #expect(StallPolicy.arriving(telemetry(bitrate: 0, throughput: 8)) == true)
        #expect(StallPolicy.describe(.rebuffering) == "buffer underrun")
        #expect(StallPolicy.describe(nil) == "engine phase unknown")
    }

    @Test("a stuck seek refill is re-issued at most twice")
    func test_shouldReissueSeek() {
        #expect(!StallPolicy.shouldReissueSeek(refillStalledFor: 5, reissued: 0))
        #expect(StallPolicy.shouldReissueSeek(refillStalledFor: 8, reissued: 0))
        #expect(StallPolicy.shouldReissueSeek(refillStalledFor: 30, reissued: 1))
        #expect(!StallPolicy.shouldReissueSeek(refillStalledFor: 30, reissued: 2))
    }

    // MARK: - Delivery

    /// The engine's own verdict decides; measurement is consulted only when it has none.
    @Test("what the engine reports beats what the rate reads", arguments: [
        // (reported, arriving, softwareDecode, fetching, decodeStarved)
        (PlaybackStall.reconnecting, true, true, false, false),
        (PlaybackStall.rebuffering, false, true, true, false),
        (PlaybackStall.none, nil, true, true, true),
        (PlaybackStall.none, nil, false, true, false),
    ])
    func test_delivery(reported: PlaybackStall, arriving: Bool?, software: Bool,
                       fetching: Bool, starved: Bool) {
        let got = StallPolicy.delivery(reported: reported, arriving: arriving, softwareDecode: software)
        #expect(got.fetching == fetching)
        #expect(got.decodeStarved == starved)
    }

    /// The bug this encodes: a throttled origin reads a steady rate THROUGH the underrun it is reporting,
    /// so a rebuffer must never be read as healthy delivery and blamed on the decoder.
    @Test("a reported rebuffer is never decode starvation, however good the rate looks")
    func test_rebufferIsNeverDecodeStarved() {
        for arriving in [true, false, nil] as [Bool?] {
            let got = StallPolicy.delivery(reported: .rebuffering, arriving: arriving, softwareDecode: true)
            #expect(got.decodeStarved == false)
            #expect(got.fetching, "the engine says the connection is fine, only slow")
        }
    }

    /// An unmeasurable pipe is unknown, never dead — the rule that stopped Den condemning streams nobody
    /// could measure.
    @Test("no verdict and no measurement is patient, not fatal")
    func test_unknownIsPatient() {
        let got = StallPolicy.delivery(reported: nil, arriving: nil, softwareDecode: true)
        #expect(got.fetching, "unknown must read as still fetching")
        #expect(got.decodeStarved == false, "absence of evidence is not evidence of starvation")
    }

    @Test("hardware decode is never starved, whatever else is true")
    func test_hardwareNeverStarved() {
        for reported in [PlaybackStall.none, .seeking, .rebuffering, .reconnecting] {
            #expect(StallPolicy.delivery(reported: reported, arriving: true,
                                         softwareDecode: false).decodeStarved == false)
        }
    }

    // MARK: - Patience

    @Test("a confirmed rebuffer waits longest; a decode stall waits least")
    func test_patienceOrdering() {
        let rebuffer = StallPolicy.patience(reported: .rebuffering, decodeStarved: false, fetching: true,
                                            timing: timing)
        let ordinary = StallPolicy.patience(reported: nil, decodeStarved: false, fetching: true, timing: timing)
        let decode = StallPolicy.patience(reported: PlaybackStall.none, decodeStarved: true, fetching: true,
                                          timing: timing)
        #expect(rebuffer > ordinary, "the one stall we know isn't a broken stream earns the longest wait")
        #expect(ordinary > decode, "waiting cannot make a device decode faster")
    }

    @Test("a dry pipe is judged sooner than a slow one")
    func test_dryPipeIsShorter() {
        let dry = StallPolicy.patience(reported: nil, decodeStarved: false, fetching: false, timing: timing)
        let slow = StallPolicy.patience(reported: nil, decodeStarved: false, fetching: true, timing: timing)
        #expect(dry < slow)
    }

    /// A decode-bound stall must not inherit the rebuffer multiplier — that would wait three times as long
    /// to tell someone their device can't play the release.
    @Test("the rebuffer multiplier never applies to a decode stall")
    func test_decodeIgnoresRebufferMultiplier() {
        let starved = StallPolicy.patience(reported: .rebuffering, decodeStarved: true, fetching: true,
                                           timing: timing)
        let base = StallPolicy.patience(reported: nil, decodeStarved: true, fetching: true, timing: timing)
        #expect(starved == base)
    }

    // MARK: - Earning the budget back

    @Test("only a full, uninterrupted run proves a source")
    func test_provingRun() {
        let now = Date(timeIntervalSince1970: 10_000)
        #expect(StallPolicy.hasProvedItself(steadySince: now.addingTimeInterval(-61), now: now,
                                            provingRun: 60))
        #expect(StallPolicy.hasProvedItself(steadySince: now.addingTimeInterval(-59), now: now,
                                            provingRun: 60) == false)
        // Exactly the threshold counts — the boundary belongs to the source that reached it.
        #expect(StallPolicy.hasProvedItself(steadySince: now.addingTimeInterval(-60), now: now,
                                            provingRun: 60))
        // nil means the picture is not advancing at all, which can never prove anything. This is the guard
        // against a reload loop that frames for a tick and calls it progress.
        #expect(StallPolicy.hasProvedItself(steadySince: nil, now: now, provingRun: 60) == false)
    }

    // MARK: - Seeks

    /// An engine stuck in `seeking` used to disable every recovery Den has, indefinitely.
    @Test("a seek excuses a frozen picture, but not forever")
    func test_seekPatience() {
        let now = Date(timeIntervalSince1970: 10_000)
        #expect(StallPolicy.seekStillExcuses(.seeking, seekingSince: now.addingTimeInterval(-10),
                                             now: now, patience: 45))
        #expect(StallPolicy.seekStillExcuses(.seeking, seekingSince: now.addingTimeInterval(-46),
                                             now: now, patience: 45) == false)
        // Anything that is not a seek is not excused at all.
        for reported in [PlaybackStall.rebuffering, .reconnecting, .none] {
            #expect(StallPolicy.seekStillExcuses(reported, seekingSince: now, now: now, patience: 45) == false)
        }
    }
}
