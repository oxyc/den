import AetherEngine
import DenKit
import Foundation
import Testing
@testable import Den

/// Which of several same-language subtitle tracks the viewer gets, chosen for them.
///
/// File order is not a preference. A Blu-ray remux conventionally lists `English (Forced)` first, so
/// taking the first match auto-selected a signs-only track: foreign dialogue captioned and every other
/// line silent — reported from the sofa as subtitles that appear only sometimes.
@MainActor
@Suite("Subtitle auto-pick ranking")
struct SubtitleTrackPickTests {
    private func track(_ id: Int, codec: String = "subrip", forced: Bool = false, sdh: Bool = false,
                       commentary: Bool = false, isDefault: Bool = false,
                       language: String = "eng") -> TrackInfo {
        TrackInfo(id: id, name: "", codec: codec, language: language, channels: 0, bitrate: 0,
                  isDefault: isDefault, isForced: forced, isHearingImpaired: sdh, isCommentary: commentary)
    }

    private func best(_ tracks: [TrackInfo]) -> TrackInfo? {
        tracks.max { PlayerHostController.subtitleRank($0) < PlayerHostController.subtitleRank($1) }
    }

    /// The remux layout that produced the bug: forced first, in file order.
    @Test("a full track beats the forced one listed before it")
    func test_forcedNeverWins() {
        let picked = best([track(1, forced: true), track(2), track(3, sdh: true)])
        #expect(picked?.id == 2, "picked \(picked?.id ?? -1) — forced captions only the foreign lines")
    }

    /// SDH is a full transcript plus sound descriptions: a good fallback, a poor default.
    @Test("SDH is preferred over nothing, and to forced, but not over a plain full track")
    func test_sdhRanking() {
        #expect(best([track(1, sdh: true), track(2)])?.id == 2)
        #expect(best([track(1, forced: true), track(2, sdh: true)])?.id == 2)
        #expect(best([track(1, sdh: true)])?.id == 1, "SDH alone is still better than no subtitles")
    }

    /// A commentary subtitle track transcribes the commentary, not the film.
    @Test("commentary is never the automatic pick")
    func test_commentaryLast() {
        #expect(best([track(1, commentary: true), track(2)])?.id == 2)
    }

    /// The preference the old first-non-bitmap filter was reaching for, kept.
    @Test("text is preferred to bitmap at equal standing")
    func test_textBeatsBitmap() {
        #expect(best([track(1, codec: "hdmv_pgs_subtitle"), track(2, codec: "subrip")])?.id == 2)
        // …but a full bitmap track still beats a forced text one: partial is the worse failure.
        #expect(best([track(1, codec: "subrip", forced: true),
                      track(2, codec: "hdmv_pgs_subtitle")])?.id == 2)
    }

    /// With nothing else to separate them, the container's own default is a real signal.
    @Test("the default flag breaks a tie")
    func test_defaultBreaksTies() {
        #expect(best([track(1), track(2, isDefault: true)])?.id == 2)
    }

    @Test("a forced track wins only for audio dubbed into its language")
    func test_forcedWinsForDub() {
        let tracks = [track(1, forced: true), track(2), track(3, sdh: true)]
        let picked = tracks.max {
            PlayerHostController.subtitleRank($0, dub: true)
                < PlayerHostController.subtitleRank($1, dub: true)
        }
        #expect(picked?.id == 1)
        #expect(PlayerHostController.isDub(audioLanguage: "eng", originalLanguage: "heb",
                                           subtitleLanguage: "en"))
        #expect(!PlayerHostController.isDub(audioLanguage: "heb", originalLanguage: "heb",
                                            subtitleLanguage: "en"))
    }

    @Test("Fauda S1E3: the English dub's partial captions beat full ones, which win over Hebrew audio")
    func test_faudaAudioContexts() {
        let full = PlayerHost.ExternalSub(id: "full", language: "en",
                                          url: URL(string: "https://subs.example/full.srt")!)
        let partial = PlayerHost.ExternalSub(id: "partial", language: "en",
                                             url: URL(string: "https://subs.example/partial.srt")!,
                                             foreignPartsOnly: true)
        // S1E3's English DUBBED release leaves some Hebrew dialogue untranslated: its partial track
        // is the right one there, while it must lose to a full track over Hebrew audio.
        #expect(PlayerHostController.externalSubtitleTier(partial, dub: true)
            < PlayerHostController.externalSubtitleTier(full, dub: true))
        #expect(PlayerHostController.externalSubtitleTier(full, dub: false)
            < PlayerHostController.externalSubtitleTier(partial, dub: false))
    }

    @Test("sparse retry preserves existing query items and replaces an old sparse flag")
    func test_sparseFallbackURL() throws {
        let original = try #require(URL(string: "https://subs.example/subtitle/7.srt?token=x&sparse=0"))
        let retried = PlayerHostController.sparseFallbackURL(original)
        let items = try #require(URLComponents(url: retried, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.filter { $0.name == "sparse" }.map(\.value) == ["1"])
        #expect(items.contains(URLQueryItem(name: "token", value: "x")))
    }

    @Test("subtitle results ranked for the previous source are not offered after a fallback")
    func test_externalResultsBelongToTheirSource() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        let old = PlayerHost.ExternalSub(id: "old", language: "en",
                                         url: URL(string: "https://subs.example/old.srt")!, downloads: 12)
        let fresh = PlayerHost.ExternalSub(id: "fresh", language: "en",
                                           url: URL(string: "https://subs.example/fresh.srt")!, downloads: 900)

        host.setSubtitleOptions(external: [old], sourceStream: 0, currentStream: 0,
                                allowedLanguages: [], maxPerLanguage: 3)
        #expect(host.externalSubtitles.map(\.id) == ["old"])

        host.setSubtitleOptions(external: [old], sourceStream: 0, currentStream: 2,
                                allowedLanguages: [], maxPerLanguage: 3)
        #expect(host.externalSubtitles.isEmpty, "the previous file's ranked winner must disappear immediately")

        host.setSubtitleOptions(external: [fresh], sourceStream: 2, currentStream: 2,
                                allowedLanguages: [], maxPerLanguage: 3)
        #expect(host.externalSubtitles.map(\.id) == ["fresh"])
    }
}
