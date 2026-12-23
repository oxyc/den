import DenKit
import SwiftUI

/// Settings → Ratings: which sources appear on detail pages. IMDb / Rotten Tomatoes / Metacritic come from OMDb
/// through den-edge, which shows the ones it keeps with or without a key. Cards show the source their row supplied.
struct RatingSourcesView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        SettingsScreen("Ratings",
                       description: "Choose which ratings show on detail pages. Cards show TMDB or an Atlas IMDb "
                           + "score when that source is enabled.") {
        Form {
            Section {
                ForEach(RatingSource.byPriority, id: \.self) { source in
                    Toggle(source.displayName, isOn: binding(source))
                        .accessibilityIdentifier("rating_source_\(source.rawValue)")
                }
            }
        }
        }
        .accessibilityIdentifier("rating_sources_screen")
    }

    private func binding(_ source: RatingSource) -> Binding<Bool> {
        Binding(get: { app.preferences.isRatingSourceEnabled(source) },
                set: { app.preferences.setRatingSource(source, enabled: $0) })
    }
}
