@testable import DenKit
import Foundation
import Testing

/// The audio and subtitle menu Apple TV and iPhone both show, and the bitmap fact the automatic pick shares with it.
@Suite("Track menu presentation")
struct TrackMenuPresentationTests {
    private func sub(_ id: Int, _ language: String? = "eng", codec: String = "subrip", name: String = "",
                     forced: Bool = false, sdh: Bool = false, commentary: Bool = false,
                     isDefault: Bool = false) -> MediaTrack {
        MediaTrack(id: id, kind: .subtitle, label: name, languageCode: language, codec: codec,
                   isForced: forced, isHearingImpaired: sdh, isCommentary: commentary, isDefault: isDefault,
                   isBitmapSubtitle: TrackMenuPresentation.isBitmapSubtitle(codec: codec))
    }

    private func audio(_ id: Int, _ language: String?, codec: String = "eac3", channels: Int = 6,
                       atmos: Bool = false, commentary: Bool = false, name: String = "") -> MediaTrack {
        MediaTrack(id: id, kind: .audio, label: name, languageCode: language, codec: codec,
                   isCommentary: commentary, isAtmos: atmos, channels: channels)
    }

    /// Since Hearth sessions came to the Apple TV, their menu was one flat list of den-remux's names with the raw
    /// language code under each ("English (in file)" / "en"), where direct play shows Built-in and OpenSubtitles
    /// sections of language names with the track's roles.
    @Test("a Hearth session's rows split into the file's own and downloads, read like the direct menu")
    func hearthSessionRows() {
        let track = { (handle: String, label: String, language: String) in
            HearthPlaybackTrack(handle: handle, kind: .subtitle, label: label, language: language, delivery: .embedded)
        }
        let tracks = HearthPlaybackTracks(
            audio: [],
            subtitles: [track("s0", "Chinese (in file)", "zh"), track("s1", "English (in file)", "en"),
                        track("s2", "English (in file)", "en"), track("s3", "Unknown (in file)", "und"),
                        track("s4", "Swedish · OpenSubtitles", "sv"), track("s5", "English · OpenSubtitles", "en")],
            audioSelection: HearthPlaybackTrackChoice(requested: "automatic", active: nil, fallback: false),
            subtitleSelection: HearthPlaybackTrackChoice(requested: "en", active: "s2", fallback: false))
        let engine = [sub(10, "chi"), sub(11, "eng", forced: true), sub(12, "eng"), sub(13, nil),
                      sub(14, "swe"), sub(15, "eng")]
        let rows = TrackMenuPresentation.hearthSubtitleRows(
            tracks, engineTracks: engine, shownLanguages: [], maximumPerLanguage: 0, preferredLanguage: "en")
        #expect(rows.builtIn.map(\.track.handle) == ["s2", "s1", "s0", "s3"], "English first, the active row leading")
        #expect(rows.builtIn.map(\.row) == [
            .init(title: "English", detail: nil), .init(title: "English", detail: "Forced"),
            .init(title: "Chinese", detail: nil), .init(title: "Unknown", detail: nil),
        ])
        #expect(rows.downloads.map(\.track.handle) == ["s5", "s4"])
        #expect(rows.downloads.map(\.row) == [.init(title: "English", detail: nil),
                                              .init(title: "Swedish", detail: nil)])
    }

    @Test("bitmap codecs are recognised by codec substring, not by container name")
    func bitmapDetection() {
        for codec in ["hdmv_pgs_subtitle", "PGS", "dvd_subtitle", "dvb_subtitle", "xsub", "dvbsub"] {
            #expect(TrackMenuPresentation.isBitmapSubtitle(codec: codec), "\(codec) is a bitmap")
        }
        for codec in ["subrip", "ass", "ssa", "webvtt", "mov_text", "", "sup", "idx"] {
            #expect(!TrackMenuPresentation.isBitmapSubtitle(codec: codec), "\(codec) is text")
        }
    }

    /// The iPhone matched three exact names, so `xsub` and `dvbsub` reached the automatic pick as text.
    @Test("the automatic pick reads the same bitmap fact the menu shows")
    func pickSharesBitmapFact() {
        let tracks = [sub(1, codec: "dvbsub", isDefault: true), sub(2)]
        #expect(TrackMenuPresentation.subtitleRows(tracks).map(\.detail) == ["Image", nil])
        let outcome = TrackAutoPick.subtitle(
            viewer: .init(preferredAudioLanguage: nil, subtitleLanguage: "en", subtitleIsExplicit: true,
                          interfaceLanguage: "en", originalLanguage: "fr"),
            activeAudioLanguage: "fr",
            embedded: tracks.map {
                .init(language: $0.languageCode, isForced: $0.isForced, isHearingImpaired: $0.isHearingImpaired,
                      isCommentary: $0.isCommentary, isBitmap: $0.isBitmapSubtitle, isDefault: $0.isDefault)
            },
            external: [], externalInventorySettled: true)
        #expect(outcome == .pick(.embedded(1)), "text is preferred over a picture of the same subtitles")
    }

    @Test("the preferred language and English lead, the rest A→Z, for both inventories")
    func languageOrder() {
        let embedded = TrackMenuPresentation.visibleSubtitles(
            [sub(1, "deu"), sub(2), sub(3, "swe"), sub(4, "fra")], shownLanguages: [], maximumPerLanguage: 0,
            preferredLanguage: "sv-SE", selectedID: nil)
        #expect(embedded.map(\.id) == [3, 2, 4, 1])
        let external = TrackMenuPresentation.visibleExternalIndices(
            languages: ["de", "en", "sv", "fr"], shownLanguages: [], maximumPerLanguage: 3,
            preferredLanguage: "sv-SE", selectedIndex: nil)
        #expect(external == [2, 1, 3, 0])
    }

    /// A Blu-ray remux lists `English (Forced)` first; the iPhone capped in file order, so with one slot per language
    /// the signs-only track was the only English row.
    @Test("the embedded cap applies after ranking and never hides the selected track")
    func cappedAfterRanking() {
        let tracks = [sub(1, forced: true), sub(2, isDefault: true), sub(3, commentary: true)]
        let best = TrackMenuPresentation.visibleSubtitles(
            tracks, shownLanguages: [], maximumPerLanguage: 1, preferredLanguage: "en", selectedID: nil)
        #expect(best.map(\.id) == [2])
        let selected = TrackMenuPresentation.visibleSubtitles(
            tracks, shownLanguages: [], maximumPerLanguage: 1, preferredLanguage: "en", selectedID: 1)
        #expect(selected.map(\.id) == [1], "the active track must remain reachable in the picker")
    }

    @Test("a selected track outside the shown languages keeps its row; untagged tracks always show")
    func filterKeepsSelectedAndUntagged() {
        let tracks = [sub(1, "spa"), sub(2), sub(3, nil)]
        let plain = TrackMenuPresentation.visibleSubtitles(
            tracks, shownLanguages: ["en"], maximumPerLanguage: 0, preferredLanguage: "en", selectedID: nil)
        #expect(plain.map(\.id) == [2, 3])
        let selected = TrackMenuPresentation.visibleSubtitles(
            tracks, shownLanguages: ["en"], maximumPerLanguage: 0, preferredLanguage: "en", selectedID: 1)
        #expect(Set(selected.map(\.id)) == [1, 2, 3])
        let external = TrackMenuPresentation.visibleExternalIndices(
            languages: ["en", "en", "en", "es"], shownLanguages: ["en"], maximumPerLanguage: 2,
            preferredLanguage: "en", selectedIndex: 3)
        #expect(external == [0, 1, 3])
        let promoted = TrackMenuPresentation.visibleExternalIndices(
            languages: ["en", "en", "en"], shownLanguages: [], maximumPerLanguage: 2,
            preferredLanguage: "en", selectedIndex: 2)
        #expect(promoted == [2, 0], "the selected add-on result leads its language and keeps its row")
    }

    @Test("subtitle rows: language, Unknown for untagged, role details, numbering only for identical rows")
    func subtitleRows() {
        let rows = TrackMenuPresentation.subtitleRows([
            sub(1, forced: true), sub(2, sdh: true), sub(3, codec: "hdmv_pgs_subtitle"), sub(4), sub(5),
            sub(6, "und"), sub(7, "spa", name: "Latin American"), sub(8, "eng", name: "ENG (subrip)"),
        ])
        #expect(rows.map(\.title) == ["English", "English", "English", "English 1", "English 2",
                                      "Unknown", "Spanish", "English 3"])
        #expect(rows.map(\.detail) == ["Forced", "SDH", "Image", nil, nil, nil, "Latin American", nil])
    }

    @Test("audio rows: language, then layout, codec and role; a container title only where it adds something")
    func audioRows() {
        let rows = TrackMenuPresentation.audioRows([
            audio(1, "eng", codec: "truehd", channels: 8, atmos: true),
            audio(2, "eng", codec: "ac3", channels: 6),
            audio(3, "eng", codec: "aac", channels: 2, commentary: true, name: "Director's Commentary"),
            audio(7, "eng", codec: "eac3", channels: 6, name: "Swedish dub"),
            audio(4, nil, codec: "dts"),
            audio(5, "eng", codec: "aac", channels: 2, name: "English"),
            audio(6, "eng", codec: "aac", channels: 2),
        ])
        #expect(rows.map(\.title) == ["English", "English", "English", "English", "dts", "English 1", "English 2"])
        #expect(rows.map(\.detail) == ["Atmos · TrueHD", "5.1 · Dolby Digital", "Stereo · AAC · Commentary",
                                       "5.1 · Dolby Digital+ · Swedish dub", "5.1 · DTS",
                                       "Stereo · AAC", "Stereo · AAC"])
    }

    @Test("add-on rows read the language, numbered where it repeats")
    func externalTitles() {
        #expect(TrackMenuPresentation.externalTitles(languages: ["en", "eng", "pob", "srt"])
                == ["English 1", "English 2", "Portuguese (Brazil)", "Unknown"])
    }

    /// The menu words were English-only on both apps. Read through the shared app catalog, as each app does.
    @Test("the menu's own words follow the interface language through the app catalog")
    func localizedWords() throws {
        let bundle = try Self.appCatalogBundle()
        let subtitles = [sub(1, forced: true), sub(2, sdh: true), sub(3, codec: "hdmv_pgs_subtitle"), sub(4, "und"),
                         sub(5, name: "Director's Commentary", commentary: true)]
        let audioTracks = [audio(1, "eng", codec: "aac", channels: 2, commentary: true),
                           audio(2, nil, codec: "", channels: 1)]
        struct Expected {
            let language: String
            let subtitleDetails: [String?]
            let unknown: String
            let audioDetails: [String?]
        }
        let expected = [
            Expected(language: "es", subtitleDetails: ["Forzado", "Para sordos", "Imagen", nil, "Comentarios"],
                     unknown: "Desconocido", audioDetails: ["Estéreo · AAC · Comentarios", "Mono"]),
            Expected(language: "sv", subtitleDetails: ["Tvingad", "För hörselskadade", "Bild", nil, "Kommentarer"],
                     unknown: "Okänt", audioDetails: ["Stereo · AAC · Kommentarer", "Mono"]),
            Expected(language: "en", subtitleDetails: ["Forced", "SDH", "Image", nil, "Commentary"],
                     unknown: "Unknown", audioDetails: ["Stereo · AAC · Commentary", "Mono"]),
        ]
        for row in expected {
            let language = row.language
            let locale = Locale(identifier: language)
            let rows = TrackMenuPresentation.subtitleRows(subtitles, locale: locale, bundle: bundle)
            #expect(rows.map(\.detail) == row.subtitleDetails, "\(language) subtitle details")
            #expect(rows[3].title == row.unknown, "\(language) untagged subtitle")
            let audioRows = TrackMenuPresentation.audioRows(audioTracks, locale: locale, bundle: bundle)
            #expect(audioRows.map(\.detail) == row.audioDetails, "\(language) audio details")
            #expect(audioRows[1].title == row.unknown, "\(language) untagged audio")
            #expect(TrackMenuPresentation.externalTitles(languages: ["srt"], locale: locale, bundle: bundle)
                    == [row.unknown], "\(language) add-on row")
        }
    }

    /// A bundle holding `App/Shared/Localizable.xcstrings`' es and sv strings as the apps' compiled `.lproj` tables.
    private static func appCatalogBundle() throws -> Bundle {
        let catalogURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../App/Shared/Localizable.xcstrings").standardized
        let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any]
        let strings = try #require(catalog?["strings"] as? [String: [String: Any]])
        let root = FileManager.default.temporaryDirectory.appending(path: "track-menu-\(UUID().uuidString)")
        for language in ["es", "sv"] {
            var table: [String: String] = [:]
            for (key, entry) in strings {
                let localizations = entry["localizations"] as? [String: [String: Any]]
                let unit = localizations?[language]?["stringUnit"] as? [String: Any]
                if let value = unit?["value"] as? String { table[key] = value }
            }
            let directory = root.appending(path: "\(language).lproj")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: table, format: .xml, options: 0)
                .write(to: directory.appending(path: "Localizable.strings"))
        }
        return try #require(Bundle(url: root))
    }
}
