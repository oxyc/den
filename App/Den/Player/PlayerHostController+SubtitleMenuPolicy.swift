import AetherEngine
import DenKit
import Foundation

extension PlayerHostController {
    func subtitleMenuTracks(preferredLanguage: String?) -> [TrackInfo] {
        let selectedID: Int? = if case .embedded(let id) = subtitleChoice { id } else { nil }
        let tracks = engine.subtitleTracks
        let visible = TrackMenuPresentation.visibleSubtitles(
            tracks.map { Self.menuTrack($0, kind: .subtitle) }, shownLanguages: Array(allowedSubtitleLanguages),
            maximumPerLanguage: maxSubtitlesPerLanguage, preferredLanguage: preferredLanguage, selectedID: selectedID
        )
        return visible.compactMap { row in tracks.first { $0.id == row.id } }
    }

    /// Apply the viewer's menu filter while retaining the active sidecar. Automatic selection considers
    /// the full addon inventory, so the selected track may intentionally sit outside the shown-language
    /// list; it still needs a visible row and, crucially, the surrounding menu's Off action.
    func externalSubtitleMenuTracks(preferredLanguage: String?) -> [PlayerHost.ExternalSub] {
        let selectedID: String? = if case .external(let id) = subtitleChoice { id } else { nil }
        return TrackMenuPresentation.visibleExternalIndices(
            languages: externalSubtitles.map(\.language), shownLanguages: Array(allowedSubtitleLanguages),
            maximumPerLanguage: maxSubtitlesPerLanguage, preferredLanguage: preferredLanguage,
            selectedIndex: selectedID.flatMap { id in externalSubtitles.firstIndex { $0.id == id } }
        ).map { externalSubtitles[$0] }
    }

}
