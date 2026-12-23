import DenKit
import Foundation
import Testing
@testable import Den

/// Records what would reach `AVDisplayManager.preferredDisplayCriteria`; nil entries are clears.
@MainActor
final class FakePresetDisplay: PresetDisplay {
    var matchingEnabled = true
    var writes: [DisplayCriteriaPreset?] = []
    /// How many sources the backend had been asked to open when each write landed.
    var loadsAtWrite: [Int] = []
    var loads: () -> Int = { 0 }

    func write(_ preset: DisplayCriteriaPreset?) -> Bool {
        writes.append(preset)
        loadsAtWrite.append(loads())
        return true
    }
}

/// Display criteria written at Play: before the open, handed to the engine once it writes its own, and cleared
/// by Den when the load ends first. The HDMI switch itself is device-only; this pins who writes what, when.
@MainActor
@Suite("PlayerModel display criteria preset")
struct PlayerDisplayCriteriaTests {
    private let dv = URL(string: "https://scout/p/dv")!
    private let sdr = URL(string: "https://scout/p/sdr")!
    private let dvPreset = DisplayCriteriaPreset(range: .dolbyVision, frameRate: 23.976)

    private func dvMetadata(wasProbed: Bool = true) -> StreamMetadata {
        var meta = StreamMetadata()
        meta.isDolbyVision = true
        meta.isHDR = true
        meta.frameRate = 23.976
        meta.wasProbed = wasProbed
        meta.container = "mp4"
        return meta
    }

    private func model(_ candidates: [URL], stub: StubBackend, display: FakePresetDisplay) -> PlayerModel {
        display.loads = { stub.loadedURLs.count }
        return redirecting(PlayerModel(candidates: candidates, metadata: [dv: dvMetadata()],
                                       displayPresetter: DisplayCriteriaPresetter(display: display),
                                       makeBackend: { _ in stub }))
    }

    /// Every ticket redirects at once, so nothing here reaches the network.
    private func redirecting(_ player: PlayerModel) -> PlayerModel {
        player.ticketAsking.ask = { _, _ in .open }
        return player
    }

    /// The watcher polls every 100 ms; 5 s is a bound for a loaded machine, not an expected wait.
    private func until(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    @Test("a cached Dolby Vision source has its criteria written before the engine is asked to open it")
    func test_presetBeforeOpen() async {
        let stub = StubBackend(kind: .universal)
        let display = FakePresetDisplay()
        let player = model([dv], stub: stub, display: display)
        await player.start()
        #expect(display.writes == [dvPreset])
        #expect(display.loadsAtWrite == [0])
        player.stop()
    }

    @Test("a plausible but unprobed frame rate never reaches the display")
    func test_unprobedRateDoesNotPreset() async {
        let stub = StubBackend(kind: .universal)
        let display = FakePresetDisplay()
        display.loads = { stub.loadedURLs.count }
        let player = redirecting(PlayerModel(
            candidates: [dv], metadata: [dv: dvMetadata(wasProbed: false)],
            displayPresetter: DisplayCriteriaPresetter(display: display), makeBackend: { _ in stub }
        ))

        await player.start()

        #expect(stub.loadedURLs == [dv], "failing closed must not refuse otherwise valid playback")
        #expect(display.writes.isEmpty, "untrusted add-on rate metadata must not switch the physical output")
        player.stop()
        #expect(display.writes.isEmpty, "a skipped preset owns no stale clear on teardown")
    }

    @Test("once the engine has written its own criteria, a stop leaves them to the engine")
    func test_handedOverToEngine() async {
        let stub = StubBackend(kind: .universal)
        stub.writesCriteriaOnLoad = true
        let display = FakePresetDisplay()
        let presetter = DisplayCriteriaPresetter(display: display)
        display.loads = { stub.loadedURLs.count }
        let player = redirecting(PlayerModel(candidates: [dv], metadata: [dv: dvMetadata()],
                                             displayPresetter: presetter, makeBackend: { _ in stub }))
        await player.start()
        await until { presetter.outstanding == nil }
        #expect(presetter.outstanding == nil)
        player.stop()
        #expect(display.writes == [dvPreset]) // no clear: the engine's stop resets what it wrote
    }

    @Test("a stop before the engine wrote anything clears the preset")
    func test_clearedOnStop() async {
        let stub = StubBackend(kind: .universal)
        let display = FakePresetDisplay()
        let player = model([dv], stub: stub, display: display)
        await player.start()
        player.stop()
        await until { display.writes.count == 2 }
        #expect(display.writes == [dvPreset, nil])
    }

    @Test("a fallback to a source with no preset clears the one written for the failed source")
    func test_clearedOnFallback() async {
        let stub = StubBackend(kind: .universal)
        stub.loadResults = [false, true]
        let display = FakePresetDisplay()
        let player = model([dv, sdr], stub: stub, display: display)
        await player.start()
        await until { display.writes.count == 2 }
        #expect(display.writes == [dvPreset, nil])
        player.stop()
    }

    @Test("no criteria at all when Match Content is off")
    func test_matchingOff() async {
        let stub = StubBackend(kind: .universal)
        let display = FakePresetDisplay()
        display.matchingEnabled = false
        let player = model([dv], stub: stub, display: display)
        await player.start()
        player.stop()
        #expect(display.writes.isEmpty)
    }

    /// Two players share the one display: the closing episode's watcher must not clear the next one's preset.
    @Test("a later preset is not cleared by the earlier load's watcher")
    func test_laterPresetSurvives() async {
        let display = FakePresetDisplay()
        let presetter = DisplayCriteriaPresetter(display: display)
        let first = presetter.preset(dvPreset)
        let second = presetter.preset(dvPreset)
        #expect(first != nil && second != nil && first != second)
        #expect(presetter.release(first!) == false)
        #expect(display.writes == [dvPreset, dvPreset])
        #expect(presetter.release(second!))
        #expect(display.writes == [dvPreset, dvPreset, nil])
    }
}
