import SwiftUI

/// Owner-only profile management. Households are already profile-aware; there is no setup or migration action.
struct ProfilesSetupView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        SettingsScreen("Profiles", description: "Keep each person's activity and preferences separate.") {
            Form {
                if app.activeProfile.mode != .owner {
                    StatusRow.failure("Only Owner can manage profiles.", id: "profiles_owner_only")
                } else if app.makeProfilesSetupService() == nil {
                    StatusRow.failure("Profiles aren't available for this household.", id: "profiles_unavailable")
                } else {
                    Section {
                        NavigationLink("Add a Kid") {
                            AddKidProfileView()
                        }
                        .accessibilityIdentifier("profiles_add_kid")
                    } header: {
                        Text("Kids")
                    } footer: {
                        Text("Each Kid gets separate activity and preferences. Unknown ratings are always blocked.")
                    }
                    Section("More profile options") {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Rename, delete, and Adult profiles", systemImage: "info.circle")
                            Text("""
                                Renaming or deleting profiles and creating Adult profiles will be managed in Den on the web. \
                                These options aren’t available yet.
                                """)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                        .focusable()
                        .focusEffectDisabled()
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("profile_lifecycle_notice")
                    }
                }
            }
        }
        .accessibilityIdentifier("profiles_setup")
    }
}
