import DenKit
import SwiftUI

/// A recency floor for discovery: Home, Movies/Series, and browse rows hide titles released before the chosen
/// year (decade rows entirely below it are dropped). An explicit title search still finds an older film by
/// name, and the user's own lists (Watchlist / Continue Watching) are never floored.
struct MinReleaseYearView: View {
    @Environment(AppModel.self) private var app

    /// (floor year, label) — newest floor first; nil = no floor.
    static let options: [(year: Int?, label: String)] = [
        (nil, "Any year"),
        (2020, "2020s & newer"),
        (2010, "2010s & newer"),
        (2000, "2000s & newer"),
        (1990, "1990s & newer"),
        (1980, "1980s & newer"),
    ]

    /// The compact summary shown on the Settings row.
    static func label(_ year: Int?) -> String {
        options.first { $0.year == year }?.label ?? "Any year"
    }

    var body: some View {
        SettingsScreen("Minimum Year", scrollsHeader: true) {
            Form {
                Section {
                    ForEach(Self.options, id: \.year) { option in
                        SelectRow(option.label, isSelected: app.preferences.minReleaseYear == option.year) {
                            app.preferences.setMinReleaseYear(option.year)
                        }
                        .accessibilityIdentifier("minyear_\(option.year.map(String.init) ?? "any")")
                    }
                } header: {
                    SettingsScrollingHeader("Minimum Year",
                        description: "Hide older titles from Home, Movies/Series, and browse rows — handy if you "
                        + "only watch recent releases. An explicit search by name still finds an older film, and "
                        + "your Watchlist is never filtered.")
                }
            }
        }
        .accessibilityIdentifier("min_year_screen")
    }
}
