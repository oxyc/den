import DenKit
import SwiftUI

/// Settings → Hidden Genres. Hide genres you never want to see; hidden titles are filtered
/// out of Home, Movies/Series, and Explore. "Anime" sits inline in the list (Animation +
/// Japanese) so you can hide anime without hiding all animation.
struct HiddenGenresView: View {
    @Environment(AppModel.self) private var app

    private enum Entry: Identifiable {
        case genre(id: Int, name: String)
        case anime
        var id: String { if case .genre(let id, _) = self { return "g\(id)" } else { return "anime" } }
        var sortName: String { if case .genre(_, let name) = self { return name } else { return "Anime" } }
        var accessibilityID: String { if case .genre(let id, _) = self { return "hide_genre_\(id)" } else { return "hide_anime" } }
    }

    var body: some View {
        SettingsScreen("Hidden Genres", scrollsHeader: true) {
            Form {
                Section {} header: {
                    VStack(alignment: .leading, spacing: 12) {
                        SettingsScrollingHeader("Hidden Genres",
                            description: "Select a genre to hide every title in it. To hide by original "
                            + "language (e.g. Hindi), use Hidden Languages instead.")
                        SelectionSummaryHeader(names: hiddenNames, noun: "hidden", emptyText: "None hidden")
                    }
                }
                Section("Movies") { rows(GenreCatalog.movie) }
                Section("TV") { rows(GenreCatalog.tv) }
            }
        }
        .accessibilityIdentifier("hidden_genres_screen")
    }

    private var hiddenNames: [String] {
        var names = Set<String>()
        for (id, name) in GenreCatalog.movie where app.preferences.isExcluded(id) { names.insert(name) }
        for (id, name) in GenreCatalog.tv where app.preferences.isExcluded(id) { names.insert(name) }
        if app.preferences.hideAnime { names.insert("Anime") }
        return Array(names)
    }

    /// Real genres + a synthetic "Anime" row (only where Animation exists), alphabetical —
    /// so "Anime" naturally falls right after "Animation".
    private func entries(_ map: [Int: String]) -> [Entry] {
        var list = map.map { Entry.genre(id: $0.key, name: $0.value) }
        if map[UserPreferences.animationGenreID] != nil { list.append(.anime) }
        return list.sorted { $0.sortName < $1.sortName }
    }

    // A single top-level `HideRow` per element (a "unary" row) so `List` can template row ids from the
    // `Entry.id` without evaluating every row body — the branching moves into the helpers below.
    private func rows(_ map: [Int: String]) -> some View {
        ForEach(entries(map)) { entry in
            HideRow(title: entry.sortName, isHidden: isHidden(entry)) { toggle(entry) }
                .accessibilityIdentifier(entry.accessibilityID)
        }
    }

    private func isHidden(_ entry: Entry) -> Bool {
        switch entry {
        case .genre(let id, _): return app.preferences.isExcluded(id)
        case .anime: return app.preferences.hideAnime
        }
    }

    private func toggle(_ entry: Entry) {
        switch entry {
        case .genre(let id, _): app.preferences.toggleGenre(id)
        case .anime: app.preferences.setHideAnime(!app.preferences.hideAnime)
        }
    }
}
