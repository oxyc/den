import DenKit
import SwiftUI

/// Settings → Hidden Languages. Hide titles by their **original language** (e.g. Hindi);
/// hidden titles are filtered out of Home, Movies/Series, and Explore.
struct HiddenLanguagesView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        SettingsScreen("Hidden Languages", scrollsHeader: true) {
            Form {
                Section {
                    ForEach(LanguageCatalog.common, id: \.code) { language in
                        HideRow(title: language.name,
                                isHidden: app.preferences.isExcludedLanguage(language.code)) {
                            app.preferences.toggleLanguage(language.code)
                        }
                        .accessibilityIdentifier("hide_lang_\(language.code)")
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 12) {
                        SettingsScrollingHeader("Hidden Languages",
                            description: "Select a language to hide every title in it. Hidden titles are filtered "
                            + "out of Home, Movies, Series, and Explore.")
                        SelectionSummaryHeader(names: hiddenNames, noun: "hidden", emptyText: "None hidden")
                    }
                }
            }
        }
        .accessibilityIdentifier("hidden_languages_screen")
    }

    private var hiddenNames: [String] {
        LanguageCatalog.common.filter { app.preferences.isExcludedLanguage($0.code) }.map(\.name)
    }
}
