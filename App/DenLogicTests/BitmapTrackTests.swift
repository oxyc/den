import AetherEngine
import Foundation
import Testing
@testable import Den

/// Bitmap subtitle tracks are now drawn, but they are not interchangeable with text ones: they can't take
/// the viewer's caption styling or size. So the menu says which kind a row is, and the auto-pick prefers
/// text when both exist in the wanted language.
@MainActor
@Suite("Bitmap subtitle tracks")
struct BitmapTrackTests {
    private func track(codec: String, language: String? = "eng") -> TrackInfo {
        TrackInfo(id: 1, name: "", codec: codec, language: language, channels: 0, bitrate: 0,
                  isDefault: false, isForced: false, isHearingImpaired: false, isCommentary: false)
    }

    @Test("bitmap codecs are recognised by codec, not by extension")
    func test_detection() {
        for codec in ["hdmv_pgs_subtitle", "PGS", "dvd_subtitle", "dvb_subtitle", "xsub", "dvbsub"] {
            #expect(PlayerHostController.isBitmapSubtitle(track(codec: codec)), "\(codec) is a bitmap")
        }
        for codec in ["subrip", "ass", "ssa", "webvtt", "mov_text", ""] {
            #expect(!PlayerHostController.isBitmapSubtitle(track(codec: codec)), "\(codec) is text")
        }
    }

    /// `sup` and `idx` name a CONTAINER, and appear in the menu's unknown-language list already. Matching
    /// on them here would mislabel a text track that happened to arrive in one.
    @Test("a container name alone does not make a track a bitmap")
    func test_containerNamesAreNotCodecs() {
        #expect(!PlayerHostController.isBitmapSubtitle(track(codec: "sup")))
        #expect(!PlayerHostController.isBitmapSubtitle(track(codec: "idx")))
    }
}
