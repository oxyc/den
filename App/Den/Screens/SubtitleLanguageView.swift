import DenKit
import SwiftUI

/// Picks the preferred subtitle language — auto-applied in the player whenever an addon
/// (e.g. OpenSubtitles) offers a matching track.
struct SubtitleLanguageView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        SettingsScreen("Subtitle Language", scrollsHeader: true) {
            Form {
                Section {
                    SelectRow("Automatic", isSelected: !app.preferences.hasExplicitSubtitlePreference) {
                        app.preferences.resetPreferredSubtitleLanguage()
                    }
                    .accessibilityIdentifier("sublang_auto")
                    row("Off", code: nil)
                } header: {
                    SettingsScrollingHeader("Subtitle Language",
                        description: "Automatic uses your interface language for foreign audio, falling back "
                        + "to English. A language or Off is remembered and never overridden.")
                }
                Section("Language") {
                    ForEach(LanguageCatalog.common, id: \.code) { language in
                        row(language.name, code: language.code)
                    }
                }
            }
        }
        .accessibilityIdentifier("subtitle_language_screen")
    }

    private func row(_ title: String, code: String?) -> some View {
        SelectRow(title, isSelected: app.preferences.hasExplicitSubtitlePreference
            && app.preferences.preferredSubtitleLanguage == code) {
            app.preferences.setPreferredSubtitleLanguage(code)
        }
        .accessibilityIdentifier("sublang_\(code ?? "off")")
    }
}
