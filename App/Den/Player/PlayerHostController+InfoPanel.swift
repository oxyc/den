import AVKit
import Foundation

/// The native Info panel's metadata — split from `PlayerHostController` so that file stays about hosting the
/// transport.
extension PlayerHostController {
    /// Update metadata (called when the async episode / original-language fetch resolves) — and
    /// re-attempt the auto-pick, since the language target can arrive after tracks are enumerated.
    /// SwiftUI hands the same value over on every render, so an unchanged one does nothing: rebuilding
    /// the Info-panel items (a date formatter, KVO on the item) per render was the player's largest
    /// steady main-thread cost.
    func setMeta(_ meta: PlayerMeta) {
        guard meta != self.meta else { return }
        self.meta = meta
        refreshMetadata()
        autoPickAudioIfNeeded()
        autoPickSubtitleIfNeeded()
        scheduleForeignAudioCheck()
    }

    /// Title = the episode name; the description keeps the series name and air date on one short line.
    /// Episode summaries stay on Detail, while stream and track facts stay in their player menus.
    func refreshMetadata() {
        guard let item = player?.currentItem else { return }
        var items: [AVMetadataItem] = []
        // Title = episode name (movie/series title when there's no episode); the subheading right
        // below it = the series name — kept to just the name so AVKit renders it without fading.
        if let title = meta.episodeTitle ?? meta.title {
            items.append(Self.metadataItem(.commonIdentifierTitle, title))
        }
        // Subheading below the title: series name · air date — one short line so AVKit shows it
        // without fading (the long episode summary is on the Detail page).
        var sub: [String] = []
        if meta.episodeTitle != nil, let series = meta.title { sub.append(series) }
        if let airDate = meta.airDate { sub.append(Self.dateText(airDate)) }
        if !sub.isEmpty {
            items.append(Self.metadataItem(.commonIdentifierDescription, sub.joined(separator: " · ")))
        }
        item.externalMetadata = items
    }

    private static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        return formatter.string(from: date)
    }

    private static func metadataItem(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value as NSString
        item.extendedLanguageTag = "und"
        return item
    }
}
