import DenKit
import SwiftUI

/// Settings › Plugins › Activity sharing (`activity-events-v1`).
///
/// Off by default. Offers independent `player` and `library` toggles only for installed addons whose
/// current manifest declares the matching resource. Owner manages their own profile and persistent Kid
/// profiles; Visitor never accesses this screen or produces activity.
struct AddonActivitySettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var busyKeys: Set<String> = []
    @State private var errorMessage: String?

    private var activityAddons: [HearthReadAddon] {
        app.addonReadCatalogs.addons
            .map(\.addon)
            .filter { !$0.declaredActivityScopes.isEmpty }
    }

    private var profiles: [AppModel.ManageableActivityProfile] {
        app.manageableActivityProfiles()
    }

    var body: some View {
        SettingsScreen("Activity sharing", scrollsHeader: true) {
            Form {
                Section {} header: {
                    SettingsScrollingHeader(
                        "Activity sharing",
                        description: "Choose which plugins receive playback and watchlist activity. Off by default."
                    )
                }

                if let errorMessage {
                    Section {
                        StatusRow.failure(errorMessage, id: "addon_activity_error")
                    }
                }

                if profiles.isEmpty {
                    Section {
                        Text("Activity sharing isn’t available for this profile.")
                            .foregroundStyle(.secondary)
                            .listRowBackground(Color.clear)
                            .accessibilityIdentifier("addon_activity_unavailable")
                    }
                } else if activityAddons.isEmpty {
                    Section {
                        Text("No installed plugins support activity sharing.")
                            .foregroundStyle(.secondary)
                            .listRowBackground(Color.clear)
                            .accessibilityIdentifier("addon_activity_empty")
                    } footer: {
                        Text("Plugins that declare playback or library activity appear here once Den Hearth loads them.")
                    }
                } else {
                    ForEach(profiles) { profile in
                        Section {
                            ForEach(activityAddons, id: \.authority) { addon in
                                addonRows(for: addon, profile: profile)
                            }
                        } header: {
                            if profiles.count > 1 {
                                Text(profile.name)
                            } else {
                                Text("Plugins")
                            }
                        } footer: {
                            Text("Turning sharing on starts from now and doesn’t backfill earlier history.")
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("addon_activity_settings_screen")
        .task {
            await loadSettings()
        }
    }

    @ViewBuilder
    private func addonRows(for addon: HearthReadAddon, profile: AppModel.ManageableActivityProfile) -> some View {
        let scopes = addon.declaredActivityScopes
        if scopes.contains(.player) {
            let toggleKey = "\(profile.id)|\(addon.authority)|player"
            Toggle(
                isOn: binding(profileID: profile.id, addon: addon.authority, scope: .player, key: toggleKey)
            ) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(addon.name).lineLimit(1)
                    Text("Playback activity")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .disabled(busyKeys.contains(toggleKey))
            .accessibilityIdentifier("addon_activity_player_\(profile.id)_\(addon.authority)")
        }
        if scopes.contains(.library) {
            let toggleKey = "\(profile.id)|\(addon.authority)|library"
            Toggle(
                isOn: binding(profileID: profile.id, addon: addon.authority, scope: .library, key: toggleKey)
            ) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(addon.name).lineLimit(1)
                    Text("Library activity")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .disabled(busyKeys.contains(toggleKey))
            .accessibilityIdentifier("addon_activity_library_\(profile.id)_\(addon.authority)")
        }
    }

    private func binding(
        profileID: String,
        addon: String,
        scope: AddonActivityScope,
        key: String
    ) -> Binding<Bool> {
        Binding(
            get: { app.addonActivity.consent(profileID: profileID, addon: addon).scope(scope).enabled },
            set: { newValue in
                Task { await updateConsent(profileID: profileID, addon: addon, scope: scope, enabled: newValue, key: key) }
            }
        )
    }

    private func loadSettings() async {
        errorMessage = nil
        if app.addonReadCatalogs.addons.isEmpty, !app.addonReadBases().isEmpty {
            await app.refreshAddonReadCatalogs()
        }
        for profile in profiles {
            _ = await app.addonActivity.refreshSettings(profileID: profile.id)
        }
    }

    private func updateConsent(
        profileID: String,
        addon: String,
        scope: AddonActivityScope,
        enabled: Bool,
        key: String
    ) async {
        guard !busyKeys.contains(key) else { return }
        busyKeys.insert(key)
        errorMessage = nil
        defer { busyKeys.remove(key) }
        do {
            _ = try await app.addonActivity.setConsent(
                profileID: profileID,
                addon: addon,
                scope: scope,
                enabled: enabled
            )
        } catch {
            errorMessage = String(localized: "Couldn’t update activity sharing right now.")
        }
    }
}
