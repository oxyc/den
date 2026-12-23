import DenKit
import SwiftUI

/// The source credits paragraph for About and Terms: `SourceCredits` over the installed addons' manifests, as plain
/// text (a statement is never rendered as markup). Surfaces showing availability keep their own `JustWatchCredit`.
struct CreditsText: View {
    @Environment(AppModel.self) private var app
    /// Manifests resolved so far. An installed addon missing here counts as not loaded, which `SourceCredits` covers
    /// with den-atlas's credits, so the paragraph never shows fewer required credits while this fills in.
    @State private var manifests: [URL: AddonManifest] = [:]

    var body: some View {
        let urls = app.addonStore.manifestURLs
        Text(SourceCredits.list(addons: urls.map { manifests[$0] })
            .map(\.displayText)
            .joined(separator: " "))
            .task(id: urls) {
                // The registry serves warmed or disk-cached manifests and logs any that fail to resolve.
                let registry = app.addonRegistry
                await withTaskGroup(of: (URL, AddonManifest?).self) { group in
                    for url in urls { group.addTask { (url, await registry.manifest(for: url)) } }
                    for await (url, manifest) in group { manifests[url] = manifest }
                }
            }
    }
}
