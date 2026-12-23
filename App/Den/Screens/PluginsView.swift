import DenKit
import SwiftUI

/// Settings → Plugins (M5-04 / T2). Add stream/subtitle/catalog providers (the neutral
/// Den Addon Protocol — Stremio/Fusion-compatible). Two paths: phone/web pairing and
/// manual entry. Den bundles no addon; this list is empty until you add one.
struct PluginsView: View {
    @Environment(AppModel.self) private var app
    @State private var manifestURL = ""
    /// The plugin awaiting a delete confirmation (selecting a row is destructive, so guard it).
    @State private var pendingRemove: URL?
    /// The phone-offered plugin whose install/decline choice is open.
    @State private var reviewing: URL?
    /// Per-addon health, resolved from each installed manifest — drives the name + the status line
    /// (what it provides, or why it's failing). nil = still checking.
    @State private var health: [URL: AddonHealth] = [:]
    /// Per-addon runtime self-report from `/health` (ADDON-02) — a degraded addon (up, but its job is
    /// failing) shows a message here. Fetched on-demand when this screen appears.
    @State private var runtime: [URL: AddonHealthStatus] = [:]

    var body: some View {
        SettingsScreen("Plugins") {
            Form {
                if !app.addonStore.pending.isEmpty {
                    Section {
                        ForEach(app.addonStore.pending, id: \.self) { url in
                            Button { reviewing = url } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(url.host ?? url.absoluteString).lineLimit(1)
                                        Text("From another of your devices — not installed")
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                }
                            }
                            .accessibilityIdentifier("pending_plugin_\(url.host ?? url.absoluteString)")
                            .accessibilityHint("Install or decline this plugin")
                        }
                    } header: {
                        Text("Waiting for your approval")
                    } footer: {
                        Text("A plugin sees what you browse and supplies what you play, so one added on "
                             + "another device only runs once you approve it here.")
                    }
                }

                Section("Your plugins") {
                    if app.addonStore.manifestURLs.isEmpty {
                        // A plain status line, not a plated row (which reads as a tappable pill).
                        Text("No plugins yet. Add a manifest URL below, or in Den Web's Settings.")
                            .foregroundStyle(.secondary)
                            .listRowBackground(Color.clear)
                    } else {
                        ForEach(app.addonStore.manifestURLs, id: \.self) { url in
                            Button { pendingRemove = url } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(displayName(url)).lineLimit(1)
                                        Text(url.host ?? url.absoluteString)
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        statusLine(url)
                                    }
                                    Spacer()
                                    Image(systemName: "trash").foregroundStyle(.secondary).accessibilityHidden(true)
                                }
                            }
                            // Don't override the row's child labels (name + host + status) — VoiceOver should
                            // read them; a hint conveys the destructive action. Key the id per host so
                            // multiple installed plugins stay individually addressable (UI tests, VoiceOver).
                            .accessibilityIdentifier("remove_plugin_\(url.host ?? url.absoluteString)")
                            .accessibilityHint("Removes this plugin")
                        }
                    }
                }

                Section {
                    NavigationLink(value: SettingsRoute.addonActivity) {
                        Label("Activity sharing", systemImage: "arrow.up.forward.app")
                    }
                    .accessibilityIdentifier("plugins_addon_activity")
                } footer: {
                    Text("Choose which plugins receive playback and watchlist activity. Off by default.")
                }

                Section {
                    NavigationLink(value: SettingsRoute.datasetTrust) {
                        Label("Signing keys", systemImage: "checkmark.seal")
                    }
                    .accessibilityIdentifier("plugins_signing_keys")
                } footer: {
                    Text("A dataset plugin can sign what it publishes. Pin its key and Den will only accept "
                         + "an index that plugin signed.")
                }

                Section {
                    NavigationLink(value: SettingsRoute.linkPhone) {
                        Label("Link your phone", systemImage: "iphone")
                    }
                    .accessibilityIdentifier("plugins_link_phone")
                } header: {
                    Text("Add from your phone")
                } footer: {
                    Text("Link your phone to add plugins from it — plus add to your watchlist, "
                         + "play on this TV, and set your TMDB key.")
                }

                Section("Add manually") {
                    TextInputRow(prompt: "https://…/manifest.json (or http:// on your LAN)",
                                 text: $manifestURL)
                        .accessibilityIdentifier("manifest_url_field")
                    PrimaryActionButton(title: "Add plugin") {
                        if let url = URL(string: manifestURL) { app.addonStore.add(url) }
                        manifestURL = ""
                    }
                    .disabled(!(URL(string: manifestURL).map(AddonClient.acceptsAddonURL) ?? false))
                    .accessibilityIdentifier("add_plugin_button")
                }
            }
        }
        .accessibilityIdentifier("plugins_screen")
        .confirmDelete($pendingRemove, title: "Remove plugin?",
                       message: { "Remove \(displayName($0))? You can add it back by its URL." },
                       perform: { app.addonStore.remove($0) })
        .confirmationDialog("Install this plugin?", isPresented: reviewingBinding, titleVisibility: .visible,
                            presenting: reviewing) { url in
            Button("Install") { app.addonStore.approve(url) }
            Button("Decline", role: .destructive) { app.addonStore.decline(url) }
            Button("Cancel", role: .cancel) { reviewing = nil }
        } message: { url in
            Text(url.host ?? url.absoluteString)
        }
        .task(id: app.addonStore.manifestURLs) {
            // Resolve each installed addon's manifest health (name + what it provides / why it's failing)
            // and its /health runtime status, concurrently, so one slow addon doesn't stall the list.
            await withTaskGroup(of: (URL, AddonHealth, AddonHealthStatus).self) { group in
                for url in app.addonStore.manifestURLs {
                    group.addTask {
                        async let manifestHealth = app.addonRegistry.refresh(url)
                        async let runtimeStatus = app.addonRegistry.runtimeStatus(for: url)
                        return (url, await manifestHealth, await runtimeStatus)
                    }
                }
                for await (url, mh, rs) in group {
                    health[url] = mh
                    runtime[url] = rs
                }
            }
        }
    }

    private var reviewingBinding: Binding<Bool> {
        Binding(get: { reviewing != nil }, set: { if !$0 { reviewing = nil } })
    }

    /// The addon's name once resolved, else the host as a placeholder.
    private func displayName(_ url: URL) -> String {
        if case .ok(let manifest) = health[url] { return manifest.name }
        return url.host ?? url.absoluteString
    }

    /// A quiet line of what the addon provides, or a red reason it's unavailable / degraded (ADDON-02).
    /// This sits inside the focusable remove-row, which flips to a light plate on focus — so it uses
    /// focus-safe styling (`.secondary` resolves to dark-grey on the plate; a saturated green would wash
    /// out, the recurring UI-06 bug). Problems use red, which stays legible red-on-white when focused.
    @ViewBuilder private func statusLine(_ url: URL) -> some View {
        switch health[url] {
        case .ok(let manifest):
            Label(provided(manifest.resources), systemImage: "checkmark.circle.fill")
                .foregroundStyle(.secondary)
                .font(.caption).lineLimit(1)
                .accessibilityIdentifier("plugin_ok")
            if let installID = manifest.installID {
                // What revokes just this install (the addon's REVOKED_INSTALLS), if its link ever leaks.
                Text("Install ID \(installID)")
                    .foregroundStyle(.secondary)
                    .font(.caption).lineLimit(1)
                    .accessibilityIdentifier("plugin_install_id")
            }
            if let status = runtime[url], status.degraded {
                Label(status.detail ?? status.reason ?? "Degraded", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.caption).lineLimit(2)
                    .accessibilityIdentifier("plugin_degraded")
            }
        case .failed(let error):
            Label(Self.reason(error), systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.caption).lineLimit(2)
                .accessibilityIdentifier("plugin_error")
        case nil:
            HStack(spacing: 6) {
                ProgressView()
                    .accessibilityLabel("Loading")
                Text("Checking…").foregroundStyle(.secondary)
            }
            .font(.caption)
            .accessibilityIdentifier("plugin_checking")
        }
    }

    /// Stremio resource ids → human labels ("stream" → "Streams"). Unknown ids pass through capitalized.
    private func provided(_ resources: [String]) -> String {
        let labels = ["stream": "Streams", "catalog": "Catalog", "subtitles": "Subtitles",
                      "meta": "Trailers", "dataset": "Dataset"]
        let named = resources.map { labels[$0] ?? $0.capitalized }
        return named.isEmpty ? "No resources" : named.joined(separator: " · ")
    }

    /// A short, human reason an addon failed to resolve.
    static func reason(_ error: AddonError) -> String {
        switch error {
        case .retiredDenAddon: return "This Den add-on is no longer supported. Remove it and add Den Hearth."
        case .insecureScheme: return "Must be served over https"
        case .invalidManifest: return "Invalid manifest"
        case .responseTooLarge: return "Response too large"
        case .http(let code): return "Server error (HTTP \(code))"
        case .decoding(let detail): return "Unexpected data — \(detail)"
        case .transport: return "Can't reach host"
        // Distinct from `.transport`: it ANSWERED the connection, so "can't reach host" would
        // send someone to check a plugin that is demonstrably up.
        case .timedOut: return "Too slow to answer"
        }
    }

}
