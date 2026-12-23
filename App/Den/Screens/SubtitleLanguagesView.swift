import DenKit
import SwiftUI

/// Settings → Subtitle Languages. Limit which subtitle languages appear in the player's
/// menu (a file can embed 20+ tracks). An empty selection shows every language; selecting
/// some narrows the menu to just those.
struct SubtitleLanguagesView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        SettingsScreen("Subtitle Languages", scrollsHeader: true) {
            Form {
                Section {
                    ForEach(LanguageCatalog.common, id: \.code) { language in
                        SelectRow(language.name,
                                  isSelected: app.preferences.isShownSubtitleLanguage(language.code)) {
                            app.preferences.toggleShownSubtitleLanguage(language.code)
                        }
                        .accessibilityIdentifier("subtitle_lang_\(language.code)")
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 12) {
                        SettingsScrollingHeader("Subtitle Languages",
                            description: "Show only the selected subtitle languages in the player. "
                            + "Select none to show every language a title offers.")
                        SelectionSummaryHeader(names: shownNames, noun: "shown", emptyText: "Showing all languages")
                    }
                }
            }
        }
        .accessibilityIdentifier("subtitle_languages_screen")
    }

    private var shownNames: [String] {
        LanguageCatalog.common.filter { app.preferences.isShownSubtitleLanguage($0.code) }.map(\.name)
    }
}
