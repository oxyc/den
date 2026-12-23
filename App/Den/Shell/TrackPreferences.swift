import DenKit
import Foundation
import Observation

/// Season-wide audio/subtitle language preference (V2-20): pick a language once and it
/// auto-applies to the rest of a series. Stored per series id.
@MainActor
@Observable
final class TrackPreferences {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(_ series: MediaIdentifier, _ kind: String) -> String {
        "den.track.\(kind).\(series.mediaType.rawValue).\(series.id.rawValue)"
    }

    func rememberAudio(_ language: String?, for series: MediaIdentifier) {
        defaults.set(language, forKey: key(series, "audio"))
    }
    func rememberSubtitle(_ language: String?, for series: MediaIdentifier) {
        defaults.set(language, forKey: key(series, "subtitle"))
    }
    func audioLanguage(for series: MediaIdentifier) -> String? { defaults.string(forKey: key(series, "audio")) }
    func subtitleLanguage(for series: MediaIdentifier) -> String? { defaults.string(forKey: key(series, "subtitle")) }

    /// The audio track to auto-select for this series, given the available tracks.
    func preferredAudioTrack(_ tracks: [MediaTrack], for series: MediaIdentifier) -> MediaTrack? {
        TrackSelection.preferred(tracks, language: audioLanguage(for: series))
    }
}
