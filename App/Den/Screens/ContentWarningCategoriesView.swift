import DenKit
import SwiftUI

/// A doesthedogdie category multi-select (CW-01), grouped by super-category — which warnings to SHOW
/// on detail pages.
struct WarningCategoryPicker: View {
    let title: String
    let description: String
    let idPrefix: String
    let isOn: (String) -> Bool
    let set: (String, Bool) -> Void

    var body: some View {
        SettingsScreen(title, description: description) {
        Form {
            ForEach(ContentWarningCatalog.groups) { group in
                Section(group.name) {
                    ForEach(group.categories, id: \.self) { category in
                        Toggle(category, isOn: Binding(get: { isOn(category) }, set: { set(category, $0) }))
                            .accessibilityIdentifier("\(idPrefix)_\(category)")
                    }
                }
            }
        }
        }
        .accessibilityIdentifier("\(idPrefix)_screen")
    }
}

/// Settings → Content Warnings: which categories appear as warnings on detail pages (empty = all).
struct ContentWarningsShownView: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        WarningCategoryPicker(
            title: "Content Warnings",
            description: "Which warnings show on detail pages. Leave everything off to show every "
                + "confirmed warning; pick some to see only those.",
            idPrefix: "ddd_show",
            isOn: { app.preferences.isShownWarningCategory($0) },
            set: { app.preferences.setShownWarningCategory($0, on: $1) })
    }
}
