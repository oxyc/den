import DenKit
import SwiftUI

/// Picks the preferred audio language — auto-selected in the player whenever the file has a
/// matching audio track. "Original language" follows each title's own original language.
struct AudioLanguageView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        SettingsScreen("Audio Language", scrollsHeader: true) {
            Form {
                Section {
                    row("Original language", code: nil)
                } header: {
                    SettingsScrollingHeader("Audio Language",
                        description: "Your preferred spoken language. It's auto-selected in the player when the "
                        + "file has a matching audio track. \"Original language\" follows each title's own language.")
                }
                Section("Language") {
                    ForEach(LanguageCatalog.common, id: \.code) { language in
                        row(language.name, code: language.code)
                    }
                }
            }
        }
        .accessibilityIdentifier("audio_language_screen")
    }

    private func row(_ title: String, code: String?) -> some View {
        SelectRow(title, isSelected: app.preferences.preferredAudioLanguage == code) {
            app.preferences.setPreferredAudioLanguage(code)
        }
        .accessibilityIdentifier("audiolang_\(code ?? "original")")
    }
}
