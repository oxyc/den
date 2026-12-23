import DenKit
import SwiftUI

/// Diagnostics (CC-04) — version/build, each installed plugin's version and self-reported health, recent
/// **redacted** log events (from the `DenLog` ring buffer), and a bounded redacted report shown inline.
/// This on-screen report is not uploaded or correlated to a support id. Secrets never appear here (CC-01 redaction
/// runs before the buffer, and report assembly sanitizes plugin fields), and a plugin is named by its manifest name
/// and host only — the path of an addon URL can carry an install credential.
struct DiagnosticsView: View {
    @Environment(AppModel.self) private var app
    /// `LogEvent` has no stable id (it's a value type), so wrap each with a UUID assigned once at load —
    /// a stable `ForEach` identity instead of the positional `\.offset` anti-pattern.
    private struct IndexedEvent: Identifiable { let id = UUID(); let event: LogEvent }
    @State private var events: [IndexedEvent] = []
    @State private var bundle: String?
    /// Each installed plugin's manifest (name + version) and `/health` self-report, fetched when the screen
    /// appears — the same on-demand lookups Settings → Plugins makes, so nothing polls the box.
    @State private var addonHealth: [URL: AddonHealth] = [:]
    @State private var addonRuntime: [URL: AddonHealthStatus] = [:]

    /// `MARKETING_VERSION (CURRENT_PROJECT_VERSION)`, read from the bundle so this screen cannot disagree
    /// with the build that is installed.
    private static let appVersion: String = {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short) (\(build))"
    }()

    var body: some View {
        SettingsScreen("Diagnostics") {
        Form {
            Section("App") {
                LabeledContent("Version", value: Self.appVersion)
                LabeledContent("DenKit", value: DenKit.version)
                LabeledContent("Playback engine", value: PlayerEngines.universalEngineName)
            }

            Section("Plugins") {
                if app.addonStore.manifestURLs.isEmpty {
                    Text("No plugins.").foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(app.addonStore.manifestURLs, id: \.self) { url in
                        LabeledContent(addonName(url), value: addonStatus(url))
                    }
                }
            }

            Section("Recent log events (redacted)") {
                if events.isEmpty {
                    // A plain status line, not a plated row (which reads as a tappable pill).
                    Text("No recent events.").foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                } else {
                    // A focusable scroll region so the remote can actually scroll the 20-event buffer
                    // (bare Text rows in a Form aren't focusable → the list was unreadable).
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(events.suffix(20)) { indexed in
                                Text(DiagnosticsBundle.displayField(
                                    "[\(indexed.event.category.rawValue)] \(indexed.event.message)"
                                ))
                                    .font(.caption.monospaced())
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxHeight: 360)
                    .focusable()   // tvOS pans only focusable scroll regions — without this the tail clips
                    .accessibilityIdentifier("diagnostics_log")
                }
            }

            Section {
                Button {
                    bundle = DiagnosticsBundle.build(
                        appVersion: Self.appVersion, denKitVersion: DenKit.version,
                        engine: PlayerEngines.universalEngineName, addons: addonLines(),
                        events: events.map(\.event))
                } label: {
                    Label("Build diagnostics report", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("share_diagnostics")
            }

            if let bundle {
                // tvOS has no share sheet — show the bounded redacted report inline so the user can read it while
                // reporting an issue, without claiming an upload or a correlated support id.
                Section("Diagnostics report") {
                    ScrollView {
                        Text(bundle).font(.caption.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 420)
                    .focusable()
                    .accessibilityIdentifier("diagnostics_bundle")
                }
            }
        }
        }
        .accessibilityIdentifier("diagnostics_screen")
        .task {
            DenLog.shared.flush()
            events = DenLog.sharedRingBuffer.snapshot().map { IndexedEvent(event: $0) }
        }
        .task(id: app.addonStore.manifestURLs) {
            await withTaskGroup(of: (URL, AddonHealth, AddonHealthStatus).self) { group in
                for url in app.addonStore.manifestURLs {
                    group.addTask {
                        async let manifestHealth = app.addonRegistry.health(for: url)
                        async let runtimeStatus = app.addonRegistry.runtimeStatus(for: url)
                        return (url, await manifestHealth, await runtimeStatus)
                    }
                }
                for await (url, manifestHealth, runtimeStatus) in group {
                    addonHealth[url] = manifestHealth
                    addonRuntime[url] = runtimeStatus
                }
            }
        }
    }

    /// The plugin's manifest name once resolved, else its host.
    private func addonName(_ url: URL) -> String {
        let name = if case .ok(let manifest) = addonHealth[url] { manifest.name } else { url.host ?? "Plugin" }
        return DiagnosticsBundle.displayField(name)
    }

    /// `v0.7.0 · ok`, `v0.7.0 · degraded`, or why it could not be reached. Both runtime and transport failures
    /// are classified rather than printed: third-party detail/error text can quote a URL, credential and all.
    private func addonStatus(_ url: URL) -> String {
        switch addonHealth[url] {
        case .ok(let manifest):
            let status = if let runtime = addonRuntime[url], runtime.degraded { "degraded" } else { "ok" }
            return DiagnosticsBundle.displayField("v\(manifest.version) · \(status)")
        case .failed(.http(let code)): return "HTTP \(code)"
        case .failed(.timedOut): return "timed out"
        case .failed: return "unreachable"
        case nil: return "checking…"
        }
    }

    /// One report line per plugin: name, host, and the same status the screen shows.
    private func addonLines() -> [String] {
        app.addonStore.manifestURLs.map { "\(addonName($0)) @ \($0.host ?? "?"): \(addonStatus($0))" }
    }
}
