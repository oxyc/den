import DenKit
import SwiftUI

/// iOS Settings › Activity sharing (`activity-events-v1`).
///
/// Off by default. Offers independent `player` and `library` toggles only for addons whose
/// current manifest declares the matching resource. Owner manages their own profile and persistent
/// Kid profiles; Visitor never accesses this screen or produces activity.
struct MobileAddonActivitySettingsView: View {
    let state: MobileAppState
    @Environment(\.locale) private var locale
    @State private var busyKeys: Set<String> = []
    @State private var errorMessage: String?

    private var activityAddons: [HearthReadAddon] {
        state.addonRead.addons
            .map(\.addon)
            .filter { !$0.declaredActivityScopes.isEmpty }
    }

    private var profiles: [MobileManageableActivityProfile] {
        state.manageableActivityProfiles()
    }

    var body: some View {
        List {
            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(MobileTheme.danger)
                        .accessibilityIdentifier("mobile_addon_activity_error")
                }
            }

            if state.addonActivity.updateRequired {
                Section {
                    Label("Update Den to manage activity sharing.", systemImage: "arrow.down.app.fill")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("mobile_addon_activity_update_required")
                }
            } else if profiles.isEmpty {
                Section {
                    Text("Activity sharing isn’t available for this profile.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("mobile_addon_activity_unavailable")
                }
            } else if activityAddons.isEmpty {
                Section {
                    Text("No installed plugins support activity sharing.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("mobile_addon_activity_empty")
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
                        Text(profiles.count > 1 ? profile.name : MobileLocalization.string("Plugins", locale: locale))
                    } footer: {
                        Text("Turning sharing on starts from now and doesn’t backfill earlier history.")
                    }
                }
            }
        }
        .navigationTitle("Activity sharing")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("mobile_addon_activity_settings")
        .task {
            await loadSettings()
        }
        .refreshable {
            await loadSettings()
        }
    }

    @ViewBuilder
    private func addonRows(for addon: HearthReadAddon, profile: MobileManageableActivityProfile) -> some View {
        let scopes = addon.declaredActivityScopes
        if scopes.contains(.player) {
            let key = "\(profile.id)|\(addon.authority)|player"
            Toggle(
                isOn: binding(profileID: profile.id, addon: addon.authority, scope: .player, key: key)
            ) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(addon.name)
                    Text("Playback activity")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(busyKeys.contains(key))
            .accessibilityIdentifier("mobile_addon_activity_player_\(profile.id)_\(addon.authority)")
        }
        if scopes.contains(.library) {
            let key = "\(profile.id)|\(addon.authority)|library"
            Toggle(
                isOn: binding(profileID: profile.id, addon: addon.authority, scope: .library, key: key)
            ) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(addon.name)
                    Text("Library activity")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(busyKeys.contains(key))
            .accessibilityIdentifier("mobile_addon_activity_library_\(profile.id)_\(addon.authority)")
        }
    }

    private func binding(
        profileID: String,
        addon: String,
        scope: AddonActivityScope,
        key: String
    ) -> Binding<Bool> {
        Binding(
            get: { state.addonActivity.consent(profileID: profileID, addon: addon).scope(scope).enabled },
            set: { newValue in
                Task { await updateConsent(profileID: profileID, addon: addon, scope: scope, enabled: newValue, key: key) }
            }
        )
    }

    private func loadSettings() async {
        errorMessage = nil
        if let library = state.library, state.addonRead.addons.isEmpty {
            await state.addonRead.refresh(
                state: state, library: library, http: state.addonReadHTTP, locale: locale.identifier
            )
        }
        for profile in profiles {
            _ = await state.addonActivity.refreshSettings(profileID: profile.id)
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
            _ = try await state.addonActivity.setConsent(
                profileID: profileID,
                addon: addon,
                scope: scope,
                enabled: enabled
            )
        } catch {
            errorMessage = MobileLocalization.string("Couldn’t update activity sharing right now.", locale: locale)
        }
    }
}
