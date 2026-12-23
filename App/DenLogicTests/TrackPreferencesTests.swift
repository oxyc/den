import DenKit
import Foundation
import Testing
@testable import Den

/// V2-20 — proves a season-wide audio preference auto-selects the matching track on the next
/// episode (the engine's track pickers were empty + there was no season pref).
@MainActor
@Suite("TrackPreferences (V2-20 season-wide)")
struct TrackPreferencesTests {
    @Test("a remembered audio language auto-selects the matching track (AC2)")
    func test_player_seasonTrackPref() {
        let series = MediaIdentifier(101, .tv)
        let prefs = TrackPreferences(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        prefs.rememberAudio("fr", for: series)
        let tracks = [
            MediaTrack(id: 0, kind: .audio, label: "EN", languageCode: "en"),
            MediaTrack(id: 1, kind: .audio, label: "FR", languageCode: "fr"),
        ]
        #expect(prefs.preferredAudioTrack(tracks, for: series)?.id == 1)
    }

    @Test("no preference → no auto-selection")
    func test_player_noSeasonPref() {
        let series = MediaIdentifier(101, .tv)
        let prefs = TrackPreferences(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let tracks = [MediaTrack(id: 0, kind: .audio, label: "EN", languageCode: "en")]
        #expect(prefs.preferredAudioTrack(tracks, for: series) == nil)
    }
}
