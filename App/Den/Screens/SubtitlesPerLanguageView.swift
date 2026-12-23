import DenKit
import SwiftUI

/// Picks how many subtitle tracks to keep per language (fewer means less clutter in the in-player
/// picker; "All" keeps every track). A pushed sub-screen so the root Settings shows only the current
/// value — consistent with Audio/Subtitle language, instead of listing every option inline.
struct SubtitlesPerLanguageView: View {
    @Environment(AppModel.self) private var app

    private let options = [1, 3, 5, 0]

    var body: some View {
        SettingsScreen("Subtitles per Language",
                       description: "How many subtitle tracks to keep for each language — fewer means a "
                       + "shorter list in the player. \"All\" keeps every track.") {
            Form {
                Section {
                    ForEach(options, id: \.self) { count in
                        SelectRow(label(count), isSelected: app.preferences.maxSubtitlesPerLanguage == count) {
                            app.preferences.setMaxSubtitlesPerLanguage(count)
                        }
                        .accessibilityIdentifier("subtitles_per_language_\(count)")
                    }
                }
            }
        }
        .accessibilityIdentifier("subtitles_per_language_screen")
    }

    private func label(_ count: Int) -> String { count == 0 ? "All" : "\(count)" }
}
