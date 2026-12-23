import Foundation
import Testing
@testable import DenKit

@Suite("Display criteria preset at Play")
struct DisplayCriteriaPresetTests {
    /// Den Scout's description of a probed release.
    private func metadata(dv: Bool = false, hdr: Bool = false, hdrFormat: String? = nil,
                          frameRate: Double? = 23.976, container: String? = "mp4",
                          wasProbed: Bool? = nil) -> StreamMetadata {
        var meta = StreamMetadata()
        meta.isDolbyVision = dv
        meta.isHDR = hdr || dv
        meta.hdrFormat = hdrFormat
        meta.frameRate = frameRate
        meta.container = container
        meta.wasProbed = wasProbed ?? (frameRate != nil)
        return meta
    }

    private func decide(_ meta: StreamMetadata?, cached: Bool = true,
                        matching: Bool = true) -> DisplayCriteriaPreset.Decision {
        DisplayCriteriaPreset.decide(metadata: meta, cached: cached, matchingEnabled: matching)
    }

    /// The device run this was made for: The Morning Show S01E01, a Dolby Vision Profile 5 WEB-DL in MP4,
    /// which the engine programmed as `dvh1` at 23.976.
    @Test("a Dolby Vision release presets dvh1 at its probed rate")
    func test_dolbyVision() {
        let decision = decide(metadata(dv: true, hdrFormat: "HDR10"))
        #expect(decision == .preset(DisplayCriteriaPreset(range: .dolbyVision, frameRate: 23.976)))
        if case .preset(let preset) = decision {
            #expect(preset.codec == "dvh1")
            #expect(preset.summary == "dolbyVision dvh1 23.976 Hz")
        }
    }

    @Test("HDR10 and HDR10+ preset hvc1 with PQ; HLG presets its own transfer")
    func test_hdrFamilies() {
        #expect(decide(metadata(hdr: true, hdrFormat: "HDR10+", frameRate: 24))
                == .preset(DisplayCriteriaPreset(range: .hdr10, frameRate: 24)))
        #expect(decide(metadata(hdr: true, hdrFormat: nil, frameRate: 25))
                == .preset(DisplayCriteriaPreset(range: .hdr10, frameRate: 25)))
        #expect(decide(metadata(hdr: true, hdrFormat: "HLG", frameRate: 50))
                == .preset(DisplayCriteriaPreset(range: .hlg, frameRate: 50)))
        #expect(DisplayCriteriaPreset(range: .hlg, frameRate: 50).codec == "hvc1")
    }

    @Test("no criteria when Match Content is off, whatever the release")
    func test_matchingOff() {
        #expect(decide(metadata(dv: true), matching: false) == .skip(.matchingOff))
        #expect(decide(nil, matching: false) == .skip(.matchingOff))
    }

    @Test("SDR, an unprobed rate, a playlist, an uncached release or no description leave it to the engine")
    func test_skips() {
        #expect(decide(metadata()) == .skip(.notHDR))
        #expect(decide(metadata(dv: true, frameRate: nil)) == .skip(.frameRateUnknown))
        #expect(decide(metadata(dv: true, frameRate: 23.976, wasProbed: false))
                == .skip(.frameRateUnknown))
        #expect(decide(metadata(dv: true, frameRate: 7)) == .skip(.frameRateUnknown)) // nothing to snap to
        #expect(decide(metadata(dv: true, container: "m3u8")) == .skip(.playlist))
        #expect(decide(metadata(dv: true), cached: false) == .skip(.uncached))
        #expect(decide(nil) == .skip(.noMetadata))
    }

    /// The preset must name the rate the engine will, or the engine's write asks for a second switch.
    @Test("rates snap as AetherEngine's FrameRateSnap does")
    func test_snap() {
        #expect(DisplayCriteriaPreset.snap(23.976) == 23.976)
        #expect(DisplayCriteriaPreset.snap(23.98) == 23.976)
        #expect(DisplayCriteriaPreset.snap(24.0) == 24)
        #expect(DisplayCriteriaPreset.snap(24.004) == 24)
        #expect(DisplayCriteriaPreset.snap(24.01) == 23.976)
        #expect(DisplayCriteriaPreset.snap(25.0) == 25)
        #expect(DisplayCriteriaPreset.snap(29.97) == 29.97)
        #expect(DisplayCriteriaPreset.snap(59.94) == 59.94)
        #expect(DisplayCriteriaPreset.snap(60.1) == 60)
        #expect(DisplayCriteriaPreset.snap(12) == nil)
        #expect(DisplayCriteriaPreset.snap(0) == nil)
        #expect(DisplayCriteriaPreset.snap(.nan) == nil)
    }
}
