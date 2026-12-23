@testable import DenKit
import Foundation
import Testing

@Suite("Structured performance audit")
struct PerformanceAuditTests {
    @Test("the wire event carries bounded diagnostics, den-edge's field names, and no identity fields")
    func eventShape() throws {
        var playback = PerformanceAudit.Playback()
        playback.outcome = .error
        playback.failure = .noSource
        playback.decode = .software
        playback.cached = false
        playback.attempts = 3
        playback.waitMs = 4_000
        playback.openMs = 1_200
        playback.rebufferMs = 800
        playback.seeks = [2, 900, 600]
        let event = PerformanceAudit.Event(
            platform: .appleTv, release: "1.2.3+45", journey: .playback, stage: .ended, route: .player,
            durationMs: 9_500,
            memory: .init(residentMb: 210, footprintMb: 260, peakResidentMb: 300, availableMb: 420, warnings: 1),
            playback: playback
        )
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
        #expect(object["platform"] as? String == "apple_tv")
        #expect(object["durationMs"] as? Int == 9_500)
        // The exact names den-edge's `NativeMemory` and `PerformancePlayback` accept (`deny_unknown_fields`): any
        // other spelling is refused, and the whole event with it.
        let memory = try #require(object["memory"] as? [String: Any])
        #expect(Set(memory.keys) == ["residentMb", "footprintMb", "peakResidentMb", "availableMb", "warnings"])
        let wire = try #require(object["playback"] as? [String: Any])
        #expect(Set(wire.keys) == ["outcome", "failure", "decode", "cached", "attempts", "waitMs", "openMs",
                                   "rebufferMs", "seeks"])
        #expect(wire["failure"] as? String == "no_source")
        #expect(wire["seeks"] as? [Int] == [2, 900, 600])
        #expect(Set(object.keys).isDisjoint(with: ["title", "url", "query", "profile", "library", "deviceId"]))
    }

    @Test("continuation and next-skip telemetry has only fixed-cardinality privacy fields")
    func continuationWireShape() throws {
        var playback = PerformanceAudit.Playback()
        playback.continuationWarmOutcome = .reservedForPlay
        playback.continuationWarmMs = 321
        playback.nextSkipReadiness = .manualOnly
        playback.sampledMinBufferMs = 500
        playback.appPlaybackInstances = 1
        let event = PerformanceAudit.Event(
            platform: .ios, release: nil, journey: .playback, stage: .continuationWarm, route: .player,
            memory: .init(), playback: playback
        )
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
        let wire = try #require(object["playback"] as? [String: Any])
        #expect(Set(wire.keys) == [
            "continuationWarmOutcome", "continuationWarmMs", "nextSkipReadiness", "sampledMinBufferMs",
            "appPlaybackInstances",
        ])
        #expect(wire["continuationWarmOutcome"] as? String == "reserved_for_play")
        #expect(wire["continuationWarmMs"] as? Int == 321)
        #expect(wire["nextSkipReadiness"] as? String == "manual_only")
        #expect(wire["sampledMinBufferMs"] as? Int == 500)
        #expect(wire["appPlaybackInstances"] as? Int == 1)
        let encoded = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        for forbidden in ["title", "profile", "library", "bingeGroup", "url", "token", "season", "episode"] {
            #expect(!encoded.localizedCaseInsensitiveContains(forbidden))
        }
    }

    @Test("a process memory snapshot is non-negative and always counts warnings")
    func memorySnapshot() {
        let memory = PerformanceAudit.Memory.current(warnings: 2)
        #expect(memory.warnings == 2)
        #expect(memory.residentMb.map { $0 > 0 } ?? true)
        #expect(memory.footprintMb.map { $0 > 0 } ?? true)
    }

    @Test("stalls are counted against the screen showing while they happened, once, as it is left")
    func stallsBelongToTheirScreen() {
        var ledger = PerformanceAudit.StallLedger()
        #expect(ledger.enter(.home) == nil)
        ledger.record(120)
        ledger.record(300)
        // Re-entering the screen already showing (a return from a push) leaves its count open.
        #expect(ledger.enter(.home) == nil)
        #expect(ledger.enter(.title) == .init(route: .home, stalls: [2, 420, 300], frames: nil))
        // A screen that never stalled sends nothing.
        #expect(ledger.enter(.search) == nil)
    }

    @Test("closing a covering screen returns to the one beneath, which counts again from there")
    func playerReturnsToTheScreenBeneath() {
        var ledger = PerformanceAudit.StallLedger()
        _ = ledger.enter(.title)
        _ = ledger.enter(.player)
        ledger.record(500)
        #expect(ledger.leave(.player) == .init(route: .player, stalls: [1, 500, 500], frames: nil))
        #expect(ledger.route == .title)
        // Leaving a screen that isn't the current one changes nothing.
        #expect(ledger.leave(.player) == nil)
        #expect(ledger.route == .title)
    }

    @Test("going to the background sends what the current screen stalled and keeps it current")
    func flushKeepsTheScreen() {
        var ledger = PerformanceAudit.StallLedger()
        _ = ledger.enter(.home)
        ledger.record(150)
        #expect(ledger.flush() == .init(route: .home, stalls: [1, 150, 150], frames: nil))
        #expect(ledger.flush() == nil)
        #expect(ledger.route == .home)
    }

    @Test("a stalls event carries the frames field under den-edge's exact names")
    func framesWireShape() throws {
        let event = PerformanceAudit.Event(
            platform: .appleTv, release: nil, journey: .navigation, stage: .stalls, route: .home,
            frames: .init(delivered: 600, missed: 3, hitchMs: 50, longestMs: 67, visibleMs: 10_000),
            memory: .init()
        )
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
        // `PerformanceFrames` in den-edge's diagnostics.rs is `deny_unknown_fields`: these, and only these.
        let frames = try #require(object["frames"] as? [String: Any])
        #expect(Set(frames.keys) == ["delivered", "missed", "hitchMs", "longestMs", "visibleMs"])
        #expect(frames["hitchMs"] as? Int == 50)
        #expect(object["stalls"] == nil)
    }

    @Test("a steady 60 Hz display counts frames and visible time, and no hitches")
    func steadyFramesAreClean() throws {
        var meter = PerformanceAudit.FrameMeter()
        let budget = 1.0 / 60
        for i in 0...60 { meter.frame(at: 100 + Double(i) * budget, budget: budget) }
        let drained = meter.drain()
        let frames = try #require(drained)
        #expect(frames == .init(delivered: 60, missed: 0, hitchMs: 0, longestMs: 17, visibleMs: 1_000))
        #expect(frames.hitchRatio == 0)
        #expect(meter.drain() == nil)
    }

    @Test("a late frame is a hitch: time past one budget, the frames it skipped, the longest interval")
    func lateFramesAreHitches() throws {
        var meter = PerformanceAudit.FrameMeter()
        let budget = 1.0 / 60
        // 0 … 10 on time, then the next frame three budgets later (two missed), then one jittery frame at 1.3
        // budgets, which is within the slack and not a hitch.
        var time = 50.0
        for _ in 0...10 { meter.frame(at: time, budget: budget); time += budget }
        time += 2 * budget
        meter.frame(at: time, budget: budget)
        time += 1.3 * budget
        meter.frame(at: time, budget: budget)
        let drained = meter.drain()
        let frames = try #require(drained)
        #expect(frames.delivered == 12)
        #expect(frames.missed == 2)
        #expect(frames.hitchMs == 33)        // 3 budgets − 1 = 33.3 ms
        #expect(frames.longestMs == 50)
        #expect(frames.visibleMs == 238)     // 10 + 3 + 1.3 budgets
        #expect(abs(frames.hitchRatio - 33.0 / 0.238) < 0.5)
    }

    @Test("a paused display is not one long frame when it resumes")
    func pauseDropsTheGap() throws {
        var meter = PerformanceAudit.FrameMeter()
        let budget = 1.0 / 60
        meter.frame(at: 10, budget: budget)
        meter.frame(at: 10 + budget, budget: budget)
        meter.pause()
        meter.frame(at: 400, budget: budget)
        meter.frame(at: 400 + budget, budget: budget)
        let drained = meter.drain()
        let frames = try #require(drained)
        #expect(frames.delivered == 2)
        #expect(frames.missed == 0)
        #expect(frames.visibleMs == 33)
    }

    @Test("missed frames send a screen's event even without a stall; a smooth screen sends nothing")
    func framesBelongToTheirScreen() {
        var ledger = PerformanceAudit.StallLedger()
        _ = ledger.enter(.home)
        ledger.record(PerformanceAudit.Frames(delivered: 300, missed: 0, hitchMs: 0, longestMs: 17, visibleMs: 5_000))
        #expect(ledger.enter(.movies) == nil)
        ledger.record(PerformanceAudit.Frames(delivered: 100, missed: 2, hitchMs: 30, longestMs: 50, visibleMs: 2_000))
        ledger.record(PerformanceAudit.Frames(delivered: 100, missed: 1, hitchMs: 20, longestMs: 33, visibleMs: 2_000))
        let drawn = PerformanceAudit.Frames(delivered: 200, missed: 3, hitchMs: 50, longestMs: 50, visibleMs: 4_000)
        #expect(ledger.enter(.title) == .init(route: .movies, stalls: nil, frames: drawn))
        #expect(drawn.hitchRatio == 12.5)
        // Stalls and frames on one screen travel together.
        ledger.record(200)
        ledger.record(PerformanceAudit.Frames(delivered: 10, missed: 0, hitchMs: 0, longestMs: 17, visibleMs: 170))
        #expect(ledger.flush() == .init(route: .title, stalls: [1, 200, 200],
                                        frames: .init(delivered: 10, longestMs: 17, visibleMs: 170)))
    }
}
