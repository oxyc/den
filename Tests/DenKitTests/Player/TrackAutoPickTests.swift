@testable import DenKit
import Testing

/// The one automatic audio and subtitle choice the Apple TV and iPhone players make.
@Suite("Shared automatic track choice")
struct TrackAutoPickTests {
    private func viewer(audio: String? = nil, subtitle: String? = nil, explicit: Bool = false,
                        interface: String = "en", original: String? = nil) -> TrackAutoPick.Viewer {
        .init(preferredAudioLanguage: audio, subtitleLanguage: subtitle, subtitleIsExplicit: explicit,
              interfaceLanguage: interface, originalLanguage: original)
    }

    private func audio(_ language: String?, channels: Int = 6, isDefault: Bool = false,
                       isCommentary: Bool = false) -> TrackSelection.AudioCandidate {
        .init(language: language, isDefault: isDefault, isCommentary: isCommentary, channels: channels)
    }

    @Test("audio tries the language being heard before the preference, else the original")
    func keptFirstThenPreferenceElseOriginal() throws {
        let tracks = [audio("ita", isDefault: true), audio("eng")]
        let kept = try #require(TrackAutoPick.audio(tracks, kept: "en", viewer: viewer(original: "it")))
        #expect((kept.index, kept.reason) == (1, .kept))
        let original = try #require(TrackAutoPick.audio(tracks, kept: nil, viewer: viewer(original: "en")))
        #expect((original.index, original.reason) == (1, .wanted))
        let preferred = try #require(TrackAutoPick.audio(tracks, kept: nil, viewer: viewer(audio: "it", original: "en")))
        #expect((preferred.index, preferred.reason) == (0, .wanted), "a preference stands in for the original")
    }

    @Test("the best main track of the language: surround over its default stereo downmix, never the commentary")
    func bestMainTrack() throws {
        let tracks = [audio("eng", channels: 2, isDefault: true), audio("eng", channels: 8, isCommentary: true),
                      audio("eng"), audio("fre")]
        #expect(try #require(TrackAutoPick.audio(tracks, kept: nil, viewer: viewer(audio: "en"))).index == 2)
    }

    /// den-hearth#286: Italian tagged and flagged default, the English track untagged.
    @Test("an untagged track beats one tagged with an unwanted language, and does not settle the pick")
    func unlabelledBeatsUnwanted() throws {
        let tracks = [audio("ita", isDefault: true), audio(nil), audio("und")]
        let pick = try #require(TrackAutoPick.audio(tracks, kept: nil, viewer: viewer(audio: "en", original: "en")))
        #expect((pick.index, pick.reason) == (1, .unlabelled))
        #expect(!TrackAutoPick.settles(pick), "a tagged match enumerated later must still win")
    }

    @Test("a container default or first track is never switched to: the engine opened on it")
    func defaultAndFirstAreLeftToTheEngine() {
        let tracks = [audio("rus"), audio("ita", isDefault: true)]
        #expect(TrackAutoPick.audio(tracks, kept: nil, viewer: viewer(audio: "en")) == nil)
        #expect(TrackAutoPick.audio(tracks, kept: nil, viewer: viewer()) == nil)
    }

    @Test("the kept language is canonical, and an unlabelled track keeps nothing")
    func keptLanguage() {
        #expect(TrackAutoPick.keptLanguage("eng") == "en")
        #expect(TrackAutoPick.keptLanguage("und") == nil)
        #expect(TrackAutoPick.keptLanguage("") == nil)
        #expect(TrackAutoPick.keptLanguage(nil) == nil)
    }

    @Test("every load opens on the language being heard, then the preference order")
    func loadOrder() {
        #expect(TrackAutoPick.audioLanguagesForLoad(kept: nil, preferred: ["it", "en"]) == ["it", "en"])
        #expect(TrackAutoPick.audioLanguagesForLoad(kept: "en", preferred: ["it", "eng"]) == ["en", "it"])
    }

    @Test("a report in another language than the kept one asks for the auto-pick again")
    func reloadOnAnotherLanguageRepicks() {
        #expect(TrackAutoPick.audioReportNeedsRepick(reportedLanguage: "ita", kept: "en"))
        #expect(!TrackAutoPick.audioReportNeedsRepick(reportedLanguage: "eng", kept: "en"))
        #expect(!TrackAutoPick.audioReportNeedsRepick(reportedLanguage: "ita", kept: nil),
                "nothing was decided yet, so the engine's own pick stands")
    }

    /// The iPhone used to pass the unlabelled track's nil language straight through, so a foreign film with
    /// untagged audio got no automatic subtitles there while the Apple TV showed them.
    @Test("unlabelled audio is heard as the title's original language")
    func unlabelledAudioIsTheOriginal() {
        let embedded: [SubtitleSelectionPolicy.Embedded] = [.init(language: "eng"), .init(language: "swe")]
        let hebrew = viewer(interface: "sv", original: "he")
        for active in [nil, "", "und"] as [String?] {
            #expect(TrackAutoPick.subtitle(viewer: hebrew, activeAudioLanguage: active, embedded: embedded,
                                           external: [], externalInventorySettled: true) == .pick(.embedded(1)))
        }
        #expect(TrackAutoPick.subtitle(viewer: hebrew, activeAudioLanguage: "swe", embedded: embedded,
                                       external: [], externalInventorySettled: true) == .pending,
                "audio in the viewer's own language needs no subtitles")
    }

    @Test("a dub with unlabelled audio is not a dub: the full track over the forced one")
    func unlabelledAudioIsNotADub() {
        let embedded: [SubtitleSelectionPolicy.Embedded] = [.init(language: "en", isForced: true),
                                                            .init(language: "en")]
        #expect(TrackAutoPick.subtitle(viewer: viewer(subtitle: "en", explicit: true, original: "he"),
                                       activeAudioLanguage: nil, embedded: embedded, external: [],
                                       externalInventorySettled: true) == .pick(.embedded(1)))
        #expect(TrackAutoPick.subtitle(viewer: viewer(subtitle: "en", explicit: true, original: "he"),
                                       activeAudioLanguage: "eng", embedded: embedded, external: [],
                                       externalInventorySettled: true) == .pick(.embedded(0)),
                "English audio on a Hebrew title is a dub, so the forced track")
    }

    /// Brothers S01E08: the first open enumerated no own tracks, the automatic pick chose an OpenSubtitles download,
    /// and the reload that followed found the file's English track, which the download kept covering.
    @Test("own tracks enumerated after an automatic download pick replace it when the rule names one")
    func ownTrackOverAutomaticDownload() {
        let english = viewer(subtitle: "en", explicit: true, original: "en")
        let download: [SubtitleSelectionPolicy.External] = [.init(language: "en", hashMatch: true)]
        #expect(TrackAutoPick.subtitle(viewer: english, activeAudioLanguage: "eng", embedded: [], external: download,
                                       externalInventorySettled: true) == .pick(.external(0)))
        let late: [SubtitleSelectionPolicy.Embedded] = [.init(language: "eng", isForced: true), .init(language: "eng"),
                                                        .init(language: "chi", isDefault: true)]
        #expect(TrackAutoPick.ownTrackOverAutomaticDownload(
            viewer: english, activeAudioLanguage: "eng", embedded: late, external: download,
            externalInventorySettled: true, filename: "Brothers.S01E08.2160p.HDR.Master5.mkv") == 1)
        #expect(TrackAutoPick.ownTrackOverAutomaticDownload(
            viewer: english, activeAudioLanguage: "eng", embedded: [.init(language: "und")], external: download,
            externalInventorySettled: true, filename: "Brothers.S01E08.2160p.HDR.Master5.mkv") == 0,
                "an untagged own track is English")
        #expect(TrackAutoPick.ownTrackOverAutomaticDownload(
            viewer: english, activeAudioLanguage: "eng", embedded: [.init(language: "chi")], external: download,
            externalInventorySettled: true, filename: nil) == nil, "no own English track: the download stays")
        #expect(TrackAutoPick.ownTrackOverAutomaticDownload(
            viewer: english, activeAudioLanguage: "eng", embedded: [], external: download,
            externalInventorySettled: true, filename: nil) == nil)
    }

    @Test("an explicit language waits for the add-on lookup; Off settles at once")
    func explicitWaitsForLookup() {
        let english = viewer(subtitle: "en", explicit: true, original: "he")
        #expect(TrackAutoPick.subtitle(viewer: english, activeAudioLanguage: "heb", embedded: [], external: [],
                                       externalInventorySettled: false) == .pending)
        #expect(TrackAutoPick.subtitle(viewer: english, activeAudioLanguage: "heb", embedded: [], external: [],
                                       externalInventorySettled: true) == .settled)
        #expect(TrackAutoPick.subtitle(viewer: viewer(explicit: true), activeAudioLanguage: "heb",
                                       embedded: [.init(language: "en")], external: [],
                                       externalInventorySettled: false) == .settled)
    }
}
