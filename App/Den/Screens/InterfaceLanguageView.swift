import DenKit
import SwiftUI

struct InterfaceLanguageView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        SettingsScreen("Interface Language", scrollsHeader: true) {
            Form {
                Section {
                    ForEach(InterfaceLanguage.allCases, id: \.self) { language in
                        SelectRow(language.selfName, isSelected: app.preferences.interfaceLanguage == language) {
                            app.preferences.setInterfaceLanguage(language)
                        }
                        .accessibilityIdentifier("interface_language_\(language.rawValue)")
                    }
                } header: {
                    SettingsScrollingHeader(
                        "Interface Language",
                        description: "Changes Den and TMDB titles. Automatic subtitles follow this language; audio stays Original."
                    )
                }
            }
        }
        .accessibilityIdentifier("interface_language_screen")
    }
}
