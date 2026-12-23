@testable import DenKit
import Foundation
import Testing

@Suite("HearthTrackMatching")
struct HearthTrackMatchingTests {
    @Test("matches undetermined tracks by label, position, and ordinal")
    func matchesUndeterminedTracks() {
        let ru = HearthPlaybackTrack(
            handle: "sub_ru", kind: .subtitle, label: "Russian (in file)", language: "ru", delivery: .embedded
        )
        let uk = HearthPlaybackTrack(
            handle: "sub_uk", kind: .subtitle, label: "Ukrainian (in file)", language: "uk", delivery: .embedded
        )
        let und = HearthPlaybackTrack(
            handle: "sub_und", kind: .subtitle, label: "Unknown (in file)", language: "und", delivery: .embedded
        )
        let hearth = [ru, uk, und]

        // Exact label match (e.g. AVPlayer surfaces HLS NAME verbatim).
        let exactAvailable = [
            MediaTrack(id: 0, kind: .subtitle, label: "Russian (in file)", languageCode: "ru"),
            MediaTrack(id: 1, kind: .subtitle, label: "Ukrainian (in file)", languageCode: "uk"),
            MediaTrack(id: 2, kind: .subtitle, label: "Unknown (in file)", languageCode: "und"),
        ]
        #expect(HearthTrackMatching.matchingTrack(for: und, in: hearth, available: exactAvailable)?.id == 2)

        // Localized / missing label fallback (AVPlayer reports nil language or "Unknown").
        let localizedAvailable = [
            MediaTrack(id: 10, kind: .subtitle, label: "Russian", languageCode: "ru"),
            MediaTrack(id: 11, kind: .subtitle, label: "Ukrainian", languageCode: "uk"),
            MediaTrack(id: 12, kind: .subtitle, label: "Unknown", languageCode: nil),
        ]
        #expect(HearthTrackMatching.matchingTrack(for: und, in: hearth, available: localizedAvailable)?.id == 12)

        // Distinguishes embedded vs OpenSubtitles in the same language by label and ordinal.
        let enFile = HearthPlaybackTrack(
            handle: "sub_en_file", kind: .subtitle, label: "English (in file)", language: "en", delivery: .embedded
        )
        let enOS = HearthPlaybackTrack(
            handle: "sub_en_os", kind: .subtitle, label: "English · OpenSubtitles", language: "en", delivery: .embedded
        )
        let twoEn = [
            MediaTrack(id: 20, kind: .subtitle, label: "English", languageCode: "en"),
            MediaTrack(id: 21, kind: .subtitle, label: "English", languageCode: "en"),
        ]
        #expect(HearthTrackMatching.matchingTrack(for: enOS, in: [enFile, enOS], available: twoEn)?.id == 21)
    }

    @Test("auto-picks preferred subtitle on first load and respects explicit Off")
    func autoPicksNeutralSubtitle() {
        let tracks = HearthPlaybackTracks(
            audio: [
                HearthPlaybackTrack(handle: "aud_0", kind: .audio, label: "English", language: "en", delivery: nil),
            ],
            subtitles: [
                HearthPlaybackTrack(
                    handle: "sub_en_os", kind: .subtitle, label: "English · OpenSubtitles",
                    language: "en", delivery: .embedded
                ),
                HearthPlaybackTrack(
                    handle: "sub_ru", kind: .subtitle, label: "Russian (in file)",
                    language: "ru", delivery: .embedded
                ),
            ],
            audioSelection: HearthPlaybackTrackChoice(requested: "automatic", active: "aud_0", fallback: false),
            subtitleSelection: HearthPlaybackTrackChoice(requested: "off", active: nil, fallback: false)
        )

        let explicitEnglish = TrackAutoPick.Viewer(
            preferredAudioLanguage: "en", subtitleLanguage: "en", subtitleIsExplicit: true,
            interfaceLanguage: "en", originalLanguage: "en"
        )
        #expect(HearthTrackMatching.autoPickSubtitle(tracks: tracks, viewer: explicitEnglish)?.handle == "sub_en_os")

        let explicitOff = TrackAutoPick.Viewer(
            preferredAudioLanguage: "en", subtitleLanguage: nil, subtitleIsExplicit: true,
            interfaceLanguage: "en", originalLanguage: "en"
        )
        #expect(HearthTrackMatching.autoPickSubtitle(tracks: tracks, viewer: explicitOff) == nil)
    }

    @Test("an untagged in-file track is English unless the release's file name names another language")
    func autoPicksUntaggedNeutralSubtitle() {
        let tracks = HearthPlaybackTracks(
            audio: [
                HearthPlaybackTrack(handle: "aud_0", kind: .audio, label: "English", language: "en", delivery: nil),
            ],
            subtitles: [
                HearthPlaybackTrack(
                    handle: "sub_en_os", kind: .subtitle, label: "English · OpenSubtitles",
                    language: "en", delivery: nil
                ),
                HearthPlaybackTrack(
                    handle: "sub_und", kind: .subtitle, label: "Subtitle (in file)",
                    language: "und", delivery: .embedded
                ),
            ],
            audioSelection: HearthPlaybackTrackChoice(requested: "automatic", active: "aud_0", fallback: false),
            subtitleSelection: HearthPlaybackTrackChoice(requested: "off", active: nil, fallback: false)
        )
        let explicitEnglish = TrackAutoPick.Viewer(
            preferredAudioLanguage: "en", subtitleLanguage: "en", subtitleIsExplicit: true,
            interfaceLanguage: "en", originalLanguage: "en"
        )
        #expect(HearthTrackMatching.autoPickSubtitle(
            tracks: tracks, viewer: explicitEnglish,
            filename: "Brothers.S01E08.On.the.Road.Again.Again.2160p.Apple.TV+.WEB-DL.DDP.5.1.Atmos.DV.H.265-BlackTV.mkv"
        )?.handle == "sub_und")
        #expect(HearthTrackMatching.autoPickSubtitle(
            tracks: tracks, viewer: explicitEnglish, filename: "Dark.S01E01.GERMAN.1080p.WEB.x264.mkv"
        )?.handle == "sub_en_os")
    }

    @Test("requestedSubtitleLanguages deduplicates, preserves order, and includes English")
    func requestedSubtitleLanguages() {
        let langs = HearthTrackMatching.requestedSubtitleLanguages(
            preferred: ["sv-SE"], shown: ["fi", "en"], interfaceLanguage: "sv"
        )
        #expect(langs == ["sv", "en", "fi"])
    }

    @Test("open forwards language preferences and heartbeat reports alive and expired sessions")
    func openForwardsLanguagesAndHeartbeatMapsStatus() async throws {
        let base = try #require(URL(string: "http://192.168.1.40:8080"))
        let source = try #require(HearthPlaybackSource(
            baseURL: base, contentRef: "tmdb:series:250203:1:7", sourceOptionID: "option-a"
        ))
        let ready = #"""
        {"allowedActions":["renew","select_tracks","close"],"availability":"ready",
        "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"/remux/s/abc/sig/master.m3u8"},
        "sessionId":"session-hb","v":1}
        """#
        let mock = MockHTTPClient()
            .on("/playback/capabilities", .json(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#))
            .on("/playback/sessions/session-hb/heartbeat", .json(#"{"alive":true,"v":1}"#))
            .on("/playback/sessions", .json(ready))
        let controller = HearthPlaybackSessionController(
            http: mock, product: .appleTV, interfaceLocale: "sv-SE", delivery: .lan
        )
        let languages = HearthPlaybackLanguages(
            audio: ["en"], subtitleLanguages: ["sv", "en"], originalLanguage: "en"
        )
        _ = try await controller.open(
            source, strategy: .explicit(sourceOptionID: source.sourceOptionID), languages: languages
        )
        let startRequest = try #require(mock.allRequests.first { $0.url?.path.hasSuffix("/sessions") == true })
        let startBody = try #require(startRequest.httpBody)
        let startJSON = try #require(try JSONSerialization.jsonObject(with: startBody) as? [String: Any])
        #expect(startJSON["audio"] as? [String] == ["en"])
        #expect(startJSON["subtitleLanguages"] as? [String] == ["sv", "en"])
        #expect(startJSON["originalLanguage"] as? String == "en")

        #expect(await controller.heartbeat() == .alive)

        let expiredMock = MockHTTPClient()
            .on("/playback/sessions/session-hb/heartbeat",
                .json(#"{"error":"session_expired","v":1}"#, status: 410))
        let expiredClient = HearthPlaybackClient(
            http: expiredMock, baseURL: base, product: .appleTV, interfaceLocale: "sv-SE"
        )
        #expect(await expiredClient.heartbeat(sessionID: "session-hb") == .expired)

        let olderHearthMock = MockHTTPClient()
            .on("/playback/sessions/session-hb/heartbeat", .init(status: 404, body: Data("Not Found".utf8)))
        let olderHearthClient = HearthPlaybackClient(
            http: olderHearthMock, baseURL: base, product: .appleTV, interfaceLocale: "sv-SE"
        )
        #expect(await olderHearthClient.heartbeat(sessionID: "session-hb") == .unavailable)
    }

    @Test("matchingTrack distinguishes duplicate exact labels by ordinal")
    func matchesDuplicateLabelsByOrdinal() {
        let hearth = [
            HearthPlaybackTrack(handle: "a0", kind: .audio, label: "English", language: "en", delivery: .embedded),
            HearthPlaybackTrack(handle: "a1", kind: .audio, label: "English", language: "en", delivery: .embedded),
        ]
        let available = [
            MediaTrack(id: 10, kind: .audio, label: "English", languageCode: "en"),
            MediaTrack(id: 11, kind: .audio, label: "English", languageCode: "en"),
        ]
        #expect(HearthTrackMatching.matchingTrack(for: hearth[0], in: hearth, available: available)?.id == 10)
        #expect(HearthTrackMatching.matchingTrack(for: hearth[1], in: hearth, available: available)?.id == 11)
    }

    @Test("renewing a vanished neutral session (404 not_found) falls back to starting a fresh session")
    func renewFallbackStartsFreshSessionWhenGone() async throws {
        let base = try #require(URL(string: "http://192.168.1.40:8080"))
        let source = try #require(HearthPlaybackSource(
            baseURL: base, contentRef: "tmdb:series:250203:1:7", sourceOptionID: "option-a"
        ))
        let ready = #"""
        {"allowedActions":["renew","select_tracks","close"],"availability":"ready",
        "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"/remux/s/fresh/sig/master.m3u8"},
        "sessionId":"session-fresh","v":1}
        """#
        let mock = MockHTTPClient()
            .on("/playback/capabilities", .json(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#))
            .on("/playback/sessions/session-fresh/renew", .json(#"{"error":"not_found","v":1}"#, status: 404))
            .on("/playback/sessions", .json(ready))
        let controller = HearthPlaybackSessionController(
            http: mock, product: .appleTV, interfaceLocale: "sv-SE", delivery: .lan
        )
        let languages = HearthPlaybackLanguages(audio: ["en"], subtitleLanguages: ["sv", "en"], originalLanguage: "en")
        _ = try await controller.open(
            source, strategy: .explicit(sourceOptionID: source.sourceOptionID), languages: languages
        )
        let renewed = try await controller.open(
            source, strategy: .explicit(sourceOptionID: source.sourceOptionID), languages: languages, renewing: true
        )
        guard case .delivery(let delivery) = renewed else {
            Issue.record("expected fresh delivery after 404 not_found renew")
            return
        }
        #expect(delivery.url.absoluteString.contains("/remux/s/fresh/sig/master.m3u8"))
        let starts = mock.allRequests.filter { $0.url?.path.hasSuffix("/sessions") == true }
        #expect(starts.count == 2)
    }
}
