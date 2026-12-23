import Foundation
import Testing
@testable import DenKit

/// Decode capability is a fact about the Apple TV, not about the addon — so the addon's ranking is
/// re-ordered on-device to put releases this hardware can actually decode first.
@Suite("Hardware-decode capability")
struct HardwareDecodeOrderTests {
    @Test("codecs with no VideoToolbox decoder are the software path; everything else is not")
    func test_needsSoftwareDecode() {
        #expect(VideoCodec.av1.needsSoftwareDecode)
        #expect(VideoCodec.vp9.needsSoftwareDecode)
        #expect(VideoCodec.mpeg4.needsSoftwareDecode)
        #expect(VideoCodec.mpeg2.needsSoftwareDecode)
        #expect(VideoCodec.vc1.needsSoftwareDecode)
        #expect(VideoCodec.h264.needsSoftwareDecode == false)
        #expect(VideoCodec.hevc.needsSoftwareDecode == false)
        #expect(VideoCodec.unknown.needsSoftwareDecode == false)
        #expect(StreamMetadata().needsSoftwareDecode == false)
    }
}

/// Codec tags arrive in whatever case the addon feels like. A case-sensitive match dropped the tag, which
/// reads as "no codec", which counts as decodable — so a software-path release ranked as if it were fine.
@Suite("Codec tags parse regardless of case or encoder name")
struct CodecTagParsingTests {
    private func codec(_ raw: String) -> VideoCodec? {
        StreamMetadata.videoCodec(fromTag: raw)
    }

    @Test("case is irrelevant")
    func test_caseInsensitive() {
        #expect(codec("HEVC") == .hevc)
        #expect(codec("H265") == .hevc)
        #expect(codec("X264") == .h264)
        #expect(codec("AV1") == .av1)
    }

    @Test("encoder names map to their family, including MPEG-4 Part 2")
    func test_encoderAliases() {
        #expect(codec("divx") == .mpeg4)
        #expect(codec("XviD") == .mpeg4)
        #expect(codec("mpeg4") == .mpeg4)
    }

    @Test("MPEG-2 and VC-1 tags parse, so their remuxes are demoted rather than read as untagged")
    func test_mpeg2AndVC1Aliases() {
        for tag in ["mpeg2", "MPEG-2", "mpeg2video", "H262"] { #expect(codec(tag) == .mpeg2, "\(tag)") }
        for tag in ["vc1", "VC-1", "WVC1"] { #expect(codec(tag) == .vc1, "\(tag)") }
    }

    @Test("an unrecognised tag stays nil rather than guessing")
    func test_unknownStaysNil() {
        #expect(codec("prores") == nil)
    }
}
