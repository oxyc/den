import DenKit
import SwiftUI

/// Settings → Plugins → Signing keys (FP-3). Pin an Ed25519 public key to a dataset provider so Den only
/// accepts an index that provider actually signed.
///
/// Pinning is **opt-in**: with no key, Den syncs exactly as it always has, because a self-hosted addon you
/// run yourself is a first-class case and refusing unsigned providers would break it. Once a key is pinned,
/// an unsigned or wrongly-signed descriptor is refused outright and Den keeps the index it already had —
/// otherwise an attacker would just omit the signature.
struct DatasetTrustView: View {
    @Environment(AppModel.self) private var app
    @State private var entry: [URL: String] = [:]
    /// The provider awaiting an unpin confirmation.
    @State private var pendingUnpin: URL?
    /// Set when a paste isn't a usable key, so the row can say why instead of silently doing nothing.
    @State private var rejected: URL?

    private var store: TrustedKeyStore { TrustedKeyStore(defaults: AppEnvironment.current.defaultsSuite) }

    var body: some View {
        SettingsScreen("Signing keys",
                       description: "A dataset plugin can sign what it publishes. Pin its public key and Den "
                                  + "will only accept an index that plugin signed. Leave a plugin unpinned to "
                                  + "keep using it as before.") {
            Form {
                if app.addonStore.manifestURLs.isEmpty {
                    Section {} footer: {
                        Text("No plugins installed yet.").foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(app.addonStore.manifestURLs, id: \.self) { url in
                        Section {
                            if store.isPinned(url) {
                                DestructiveActionButton(title: "Stop verifying") { pendingUnpin = url }
                                    .accessibilityIdentifier("unpin_key_\(url.host ?? url.absoluteString)")
                            } else {
                                TextInputRow(prompt: "ed25519:…", text: binding(for: url))
                                    .accessibilityIdentifier("key_field_\(url.host ?? url.absoluteString)")
                                PrimaryActionButton(title: "Pin key") { pin(url) }
                                    .accessibilityIdentifier("pin_key_\(url.host ?? url.absoluteString)")
                            }
                        } header: {
                            Text(url.host ?? url.absoluteString)
                        } footer: {
                            footer(for: url)
                        }
                    }
                }
            }
        }
        .retainsFocus()
        .confirmDelete($pendingUnpin, title: "Stop verifying this plugin?",
                       confirmLabel: "Stop verifying",
                       message: { _ in "Den will accept its index without checking a signature, as before." },
                       perform: { url in store.unpin(url) })
    }

    private func binding(for url: URL) -> Binding<String> {
        Binding(get: { entry[url] ?? "" }, set: { entry[url] = $0 })
    }

    private func pin(_ url: URL) {
        // A key that can't parse is refused rather than stored: an unusable pin would fail every future sync
        // with nothing on screen explaining why.
        if store.pin(entry[url] ?? "", for: url) {
            entry[url] = ""
            rejected = nil
        } else {
            rejected = url
        }
    }

    @ViewBuilder
    private func footer(for url: URL) -> some View {
        if store.isPinned(url) {
            Text("Verified — Den checks this plugin's signature before using its data.")
        } else if rejected == url {
            Text("That isn't a valid key. Paste the `ed25519:…` public key the plugin publishes.")
                .foregroundStyle(.red)
        } else {
            Text("Not verified — Den uses this plugin's data without checking a signature.")
        }
    }
}
