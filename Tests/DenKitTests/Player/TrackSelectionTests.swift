import Foundation
import Testing
@testable import DenKit

/// V2-20 — proves track selection by preferred language (drives the season-wide pref).
@Suite("TrackSelection (V2-20)")
struct TrackSelectionTests {
    private let tracks = [
        MediaTrack(id: 0, kind: .audio, label: "English", languageCode: "en"),
        MediaTrack(id: 1, kind: .audio, label: "French", languageCode: "fr"),
    ]

    @Test("picks the track matching the preferred language")
    func test_trackSelection_matchesLanguage() {
        #expect(TrackSelection.preferred(tracks, language: "fr")?.id == 1)
        #expect(TrackSelection.preferred(tracks, language: "FR")?.id == 1)   // case-insensitive
        #expect(TrackSelection.preferred(tracks, language: "de") == nil)
        #expect(TrackSelection.preferred(tracks, language: nil) == nil)
    }

    @Test("falls back from a base language to a regional media track")
    func regionalFallback() {
        let tracks = [
            MediaTrack(id: 0, kind: .audio, label: "English", languageCode: "en-US"),
            MediaTrack(id: 1, kind: .audio, label: "Spanish", languageCode: "es_419"),
        ]
        #expect(TrackSelection.preferred(tracks, language: "es")?.id == 1)
        #expect(TrackSelection.preferred(tracks, language: " en ")?.id == 0)
        #expect(TrackSelection.preferred(tracks, language: "eng")?.id == 0)
    }

    @Test("role-aware ranking prefers a full subtitle over forced and commentary matches")
    func subtitleRoleRanking() {
        let tracks = [
            MediaTrack(id: 0, kind: .subtitle, label: "Forced", languageCode: "en", isForced: true),
            MediaTrack(id: 1, kind: .subtitle, label: "Full", languageCode: "en"),
            MediaTrack(id: 2, kind: .subtitle, label: "Commentary", languageCode: "en", isCommentary: true),
        ]
        #expect(TrackSelection.preferred(tracks, language: "en")?.id == 1)
        #expect(TrackSelection.externalSubtitleRank(isPartial: false, hashMatch: true)
                > TrackSelection.externalSubtitleRank(isPartial: false, hashMatch: false))
        #expect(TrackSelection.externalSubtitleRank(isPartial: false, hashMatch: false)
                > TrackSelection.externalSubtitleRank(isPartial: true, hashMatch: true))
    }

    @Test("same-language audio ranks Atmos, channels, default, and commentary consistently")
    func audioCapabilityRanking() {
        let tracks = [
            MediaTrack(id: 1, kind: .audio, label: "English stereo", languageCode: "en", channels: 2),
            MediaTrack(id: 2, kind: .audio, label: "English Atmos", languageCode: "en",
                       isAtmos: true, channels: 8),
            MediaTrack(id: 3, kind: .audio, label: "English commentary", languageCode: "en",
                       isCommentary: true, isAtmos: true, channels: 8),
        ]
        #expect(TrackSelection.preferred(tracks, language: "en")?.id == 2)
    }

    @Test("den-core's audio pick: kept, then wanted, else unlabelled over an unwanted language")
    func sharedAudioPick() {
        let tracks = [
            TrackSelection.AudioCandidate(language: "ita", isDefault: true, channels: 6),
            TrackSelection.AudioCandidate(language: nil, channels: 6),
            TrackSelection.AudioCandidate(language: "fre", channels: 6),
        ]
        #expect(TrackSelection.audioPick(tracks, kept: "fr", wanted: ["it"]) == .init(index: 2, reason: .kept))
        #expect(TrackSelection.audioPick(tracks, kept: nil, wanted: ["it"]) == .init(index: 0, reason: .wanted))
        #expect(TrackSelection.audioPick(tracks, kept: nil, wanted: ["en"]) == .init(index: 1, reason: .unlabelled))
        #expect(TrackSelection.audioPick([], kept: nil, wanted: ["en"]) == nil)
    }
}
