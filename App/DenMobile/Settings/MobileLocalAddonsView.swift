import DenKit
import DenLibraryClient
import SwiftUI

struct MobileLocalAddonsView: View {
    let state: MobileAppState
    @State private var addons: [MobileLocalAddonStore.DisplayManifest] = []
    @State private var manifestURL = ""
    @State private var status = Status.idle
    @State private var pendingRemoval: MobileLocalAddonStore.DisplayManifest?

    private enum Status: Equatable {
        case idle
        case saving
        case invalidAddress
        case duplicate
        case retired
        case invalidManifest
        case unreachable
        case unavailable
        case removalFailed
        case rollbackFailed
    }

    var body: some View {
        Form {
            Section {
                if addons.isEmpty {
                    ContentUnavailableView(
                        "No local add-ons", systemImage: "puzzlepiece.extension",
                        description: Text("Add a manifest to find sources in your separate local-only library.")
                    )
                } else {
                    ForEach(addons) { addon in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Label(addon.host, systemImage: "puzzlepiece.extension")
                                Spacer()
                                Button("Remove", systemImage: "trash", role: .destructive) {
                                    pendingRemoval = addon
                                }
                                .labelStyle(.iconOnly)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                                .accessibilityIdentifier("mobile_remove_local_addon_\(addon.id)")
                            }
                            Label(healthLabel(addon.health), systemImage: healthIcon(addon.health))
                                .font(.footnote)
                                .foregroundStyle(addon.health == .ready ? Color.secondary : MobileTheme.accent)
                            if addon.health == .retired, let handoff = LocalAddonManagementHandoff.url {
                                Link(destination: handoff) {
                                    Label("Open add-on settings on the web", systemImage: "safari")
                                }
                                .accessibilityIdentifier("mobile_retired_addon_handoff_\(addon.id)")
                            }
                        }
                    }
                    if addons.contains(where: { $0.health == .invalid || $0.health == .unavailable }) {
                        Button("Try again", systemImage: "arrow.clockwise") { Task { await reload(refresh: true) } }
                            .disabled(status == .saving)
                            .accessibilityIdentifier("mobile_retry_local_addon_health")
                    }
                }
            } header: {
                Text("Saved add-ons")
            } footer: {
                if addons.contains(where: { $0.health == .retired }), LocalAddonManagementHandoff.url != nil {
                    Text(
                        "Den Web can help you add a current Den Hearth manifest. This phone keeps each saved "
                            + "address until you remove it."
                    )
                }
            }
            Section {
                SecureField("https://provider.example/manifest.json", text: $manifestURL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .privacySensitive()
                    .accessibilityIdentifier("mobile_local_addon_url")
                Button("Install") { Task { await install() } }
                    .disabled(manifestURL.isEmpty || status == .saving)
                    .accessibilityIdentifier("mobile_install_local_addon")
            } header: {
                Text("Add a manifest")
            } footer: {
                Text(
                    "The full manifest address is protected in this device’s Keychain and is never shown again. "
                        + "Local-only add-ons do not join a linked household."
                )
            }
            if let notice = statusNotice {
                Section {
                    Label(notice, systemImage: "exclamationmark.triangle.fill")
                    if status == .retired, let handoff = LocalAddonManagementHandoff.url {
                        Link(destination: handoff) {
                            Label("Open add-on settings on the web", systemImage: "safari")
                        }
                        .accessibilityIdentifier("mobile_retired_addon_install_handoff")
                    }
                }
            }
        }
        .navigationTitle("Local Add-ons")
        .task { await reload() }
        .confirmationDialog("Remove this add-on?", isPresented: removalPresented, titleVisibility: .visible) {
            Button("Remove Add-on", role: .destructive) {
                guard let addon = pendingRemoval else { return }
                Task {
                    let result = await state.removeLocalAddonResult(addon.id)
                    pendingRemoval = nil
                    if result == .removed {
                        status = .idle
                        await reload()
                    } else if result == .rollbackFailed {
                        status = .rollbackFailed
                    } else {
                        status = .removalFailed
                    }
                }
            }
        }
    }

    private var removalPresented: Binding<Bool> {
        Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
    }

    private func reload(refresh: Bool = false) async {
        guard let displayed = await state.localAddonManifests(refresh: refresh) else {
            addons = []
            status = .unavailable
            return
        }
        addons = displayed
        if status == .unavailable { status = .idle }
    }

    private func install() async {
        status = .saving
        switch await state.installLocalAddonResult(manifestURL) {
        case .installed:
            manifestURL = ""
            status = .idle
            await reload()
        case .invalidAddress: status = .invalidAddress
        case .duplicate: status = .duplicate
        case .retired: status = .retired
        case .invalidManifest: status = .invalidManifest
        case .unavailable: status = .unreachable
        case .superseded: status = .unavailable
        case .rollbackFailed: status = .rollbackFailed
        }
    }

    private var statusNotice: LocalizedStringKey? {
        switch status {
        case .idle, .saving: nil
        case .invalidAddress: "That manifest address is invalid."
        case .duplicate: "That manifest address is already saved."
        case .retired: "This Den add-on is no longer supported. Add a current Den Hearth manifest instead."
        case .invalidManifest: "That address did not return a valid add-on manifest."
        case .unreachable: "Den couldn’t check that manifest. Check the connection and try again."
        case .unavailable: "Add-ons are unavailable because the library or Keychain authority changed."
        case .removalFailed: "Den couldn’t remove that saved add-on. Try again."
        case .rollbackFailed:
            "The library changed before Den could finish. Return to the local library and review saved add-ons."
        }
    }

    private func healthLabel(_ health: MobileLocalAddonStore.ManifestHealth) -> LocalizedStringKey {
        switch health {
        case .ready: "Ready"
        case .retired: "This Den add-on is no longer supported."
        case .invalid: "This saved address did not return a valid add-on manifest."
        case .unavailable: "Den couldn’t check this saved manifest."
        }
    }

    private func healthIcon(_ health: MobileLocalAddonStore.ManifestHealth) -> String {
        switch health {
        case .ready: "checkmark.circle.fill"
        case .retired: "arrow.triangle.2.circlepath.circle.fill"
        case .invalid: "xmark.octagon.fill"
        case .unavailable: "wifi.exclamationmark"
        }
    }
}
