import Foundation
import Testing
@testable import DenKit

/// The marks are built from one fixed instant plus offsets, so nothing here reads the clock's passage.
@Suite("Playback start phases")
struct PlaybackStartPhasesTests {
    private let start = ContinuousClock.now

    private func at(_ ms: Int) -> ContinuousClock.Instant { start.advanced(by: .milliseconds(ms)) }

    /// The device run this line was made for: Play, an 881 ms ask, the open, a 2.9 s Dolby Vision switch,
    /// and the rest of the first segment.
    @Test("each phase runs from one mark to the next, so they add up to the total")
    func test_phasesAddUp() {
        var phases = PlaybackStartPhases()
        phases.opened = at(909)
        phases.probed = at(1_403)
        phases.sessionBuilt = at(4_331)
        phases.askMs = 881
        #expect(phases.line(started: start, firstFrame: at(11_856))
                == "play: start phases 11856ms — den 909, open 494, display 2928, segment 7525 (den: ask 881)")
    }

    /// A path that never builds a session the usual way (or a backend that reports no checkpoints) must not
    /// fold the unknown stretch into a neighbour — that is how a slow switch would read as a slow segment.
    @Test("a missing mark leaves both phases it bounds unknown")
    func test_missingMark() {
        var phases = PlaybackStartPhases()
        phases.opened = at(20)
        phases.sessionBuilt = at(3_000)
        #expect(phases.line(started: start, firstFrame: at(4_000))
                == "play: start phases 4000ms — den 20, open ?, display ?, segment 1000")
    }

    @Test("a debrid wait is named inside the den phase")
    func test_wait() {
        var phases = PlaybackStartPhases()
        phases.opened = at(60_000)
        phases.waitMs = 59_000
        #expect(phases.line(started: start, firstFrame: at(61_000)).hasSuffix("(den: wait 59000)"))
    }

    /// A short `display` phase has to say why: the switch began at Play, not at the probe.
    @Test("criteria written at Play are noted beside the ask")
    func test_criteriaPreset() {
        var phases = PlaybackStartPhases()
        phases.opened = at(748)
        phases.askMs = 732
        phases.criteriaPreset = true
        #expect(phases.line(started: start, firstFrame: at(3_500)).hasSuffix("(den: ask 732, criteria preset)"))
    }
}
