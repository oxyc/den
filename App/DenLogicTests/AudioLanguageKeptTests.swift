import AetherEngine
import DenKit
import Foundation
import Testing
@testable import Den

/// A reload of the source — "Start from the beginning", a stall reload, a fallback — is a fresh engine load.
/// On a release with Italian and English audio whose default track is Italian, the restart came back in
/// Italian while the menu still ticked English: the auto-pick stayed latched from the first load and the
/// menu's selection named a track that had stopped playing.
@MainActor
@Suite("The audio language survives a reload")
struct AudioLanguageKeptTests {
    private func audio(_ id: Int, _ language: String?, channels: Int = 6, isDefault: Bool = false,
                       isCommentary: Bool = false) -> TrackInfo {
        TrackInfo(id: id, name: "", codec: "eac3", language: language, channels: channels, bitrate: 0,
                  isDefault: isDefault, isForced: false, isHearingImpaired: false, isCommentary: isCommentary)
    }

    @Test("the viewer's own pick ends the load's auto-pick")
    func test_manualPickLatches() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        host.pickAudioTrack(audio(1, nil))
        #expect(host.didAutoPickAudio, "an unlabelled auto-pick, left open, must not replace it")
    }

    @Test("after a reload the menu follows the engine and the auto-pick runs again")
    func test_reportClearsStaleSelectionAndLatch() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(originalLanguage: "en"),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        // The state the first load left: English picked and latched.
        host.keepAudioLanguage("eng")
        host.selectedAudioID = 2
        host.didAutoPickAudio = true

        // The restart's fresh load reports the track it opened on.
        host.audioTrackReported(1)

        #expect(host.selectedAudioID == nil, "the menu must show what the engine plays, not the old pick")
        #expect(!host.didAutoPickAudio, "the auto-pick must be free to restore English")
        #expect(host.keptAudioLanguage == "en")
    }

    @Test("a stopped engine's nil report changes nothing")
    func test_nilReportIgnored() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        host.selectedAudioID = 2
        host.didAutoPickAudio = true
        host.audioTrackReported(nil)
        #expect(host.selectedAudioID == 2)
        #expect(host.didAutoPickAudio)
    }

    @Test("the kept language reaches the model once per change")
    func test_keptLanguageReported() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        var reported: [String?] = []
        host.onAudioLanguageChange = { reported.append($0) }
        host.keepAudioLanguage("eng")
        host.keepAudioLanguage("en")
        host.keepAudioLanguage("ita")
        #expect(reported == ["en", "it"])
    }

    @Test("every load opens on the language being heard, then the session's preference")
    func test_modelHandsKeptLanguageToEachLoad() {
        let model = PlayerModel(
            candidates: [], preferredAudioLanguages: ["it", "en"], preferredSubtitleLanguages: ["sv"]
        )
        #expect(model.audioLanguagesForLoad == ["it", "en"])
        #expect(model.subtitleLanguagesForLoad == ["sv"])
        model.keptAudioLanguage = "en"
        model.keptSubtitleLanguages = ["es"]
        #expect(model.audioLanguagesForLoad == ["en", "it"])
        #expect(model.subtitleLanguagesForLoad == ["es"],
                "a manual non-first language belongs only to this session's following loads")
        model.keptSubtitleLanguages = []
        #expect(model.subtitleLanguagesForLoad.isEmpty, "an explicit Off cannot fall back to the old preference")
    }
}
