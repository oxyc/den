import DenKit
import SwiftUI

/// The country used for streaming-service availability (SVC-1).
///
/// Streaming catalogs are licensed per country, so this decides which services exist and what each carries.
/// Also forwarded to region-aware addon catalogs, so the addon rows and the TMDB service rows can't disagree.
///
/// Options come from the system's ISO region list — not a curated roster — alphabetical, with an
/// "Automatic" row pinned above them that follows the device region.
/// A region TMDB has no provider data for simply yields an empty directory, and the service surfaces hide.
struct WatchRegionView: View {
    @Environment(AppModel.self) private var app

    /// Region code → display name, alphabetical. Regions without a localized name are dropped (they'd render
    /// as a bare code the user can't act on).
    static let options: [(code: String, name: String)] = {
        Locale.Region.isoRegions
            .filter { $0.subRegions.isEmpty }   // countries, not continents/groupings
            .compactMap { region in
                guard let name = Locale.current.localizedString(forRegionCode: region.identifier) else { return nil }
                return (region.identifier, name)
            }
            .sorted { $0.name < $1.name }
    }()

    /// The compact summary shown on the parent Settings row.
    static func label(_ code: String?) -> String {
        guard let code else {
            let device = Locale.current.region?.identifier
            let name = device.flatMap { Locale.current.localizedString(forRegionCode: $0) }
            return name.map { "Automatic (\($0))" } ?? "Automatic"
        }
        return Locale.current.localizedString(forRegionCode: code) ?? code
    }

    var body: some View {
        SettingsScreen("Region", scrollsHeader: true) {
            Form {
                Section {
                    SelectRow(Self.label(nil), isSelected: app.preferences.watchRegion == nil) {
                        app.preferences.setWatchRegion(nil)
                    }
                    .accessibilityIdentifier("region_auto")
                    ForEach(Self.options, id: \.code) { option in
                        SelectRow(option.name, isSelected: app.preferences.watchRegion == option.code) {
                            app.preferences.setWatchRegion(option.code)
                        }
                        .accessibilityIdentifier("region_\(option.code)")
                    }
                } header: {
                    SettingsScrollingHeader("Region",
                        description: "Streaming catalogs differ by country. This sets which services are listed "
                        + "and what each one carries, and is also used for release dates and age ratings.")
                } footer: {
                    Text("Each country lists its own services, so some of your picks may not appear here. "
                         + "They're kept, and come back if you switch region again.")
                }
            }
        }
        .accessibilityIdentifier("watch_region_screen")
    }
}
