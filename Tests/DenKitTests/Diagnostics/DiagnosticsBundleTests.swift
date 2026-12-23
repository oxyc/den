import Foundation
import Testing
@testable import DenKit

/// M5-10 — proves the inline diagnostics action assembles a real bounded redacted report.
@Suite("DiagnosticsBundle (M5-10)")
struct DiagnosticsBundleTests {
    @Test("the report includes versions and the redacted events without inventing correlation")
    func test_diagnostics_exportRedacted() {
        let events = [
            LogEvent(time: Date(timeIntervalSince1970: 0), level: .info, category: .player, message: "loaded source 0"),
            LogEvent(time: Date(timeIntervalSince1970: 1), level: .warning, category: .addon, message: "stream 1 failed"),
        ]
        let bundle = DiagnosticsBundle.build(appVersion: "0.1.0", denKitVersion: "1.2.3",
                                             engine: "AetherEngine", events: events)
        #expect(!bundle.contains("Support ID:"))
        #expect(bundle.contains("App: 0.1.0"))
        #expect(bundle.contains("[player] loaded source 0"))
        #expect(bundle.contains("[addon] stream 1 failed"))
    }

    @Test("installed plugins are listed with their status, and omitted when there are none")
    func test_diagnostics_listsPlugins() {
        let withAddons = DiagnosticsBundle.build(appVersion: "0.1.0 (1)", denKitVersion: "1", engine: "AVPlayer",
                                                 addons: ["Den Scout @ 192.168.1.10: v0.8.0 · ok"],
                                                 events: [])
        #expect(withAddons.contains("Plugins:\nDen Scout @ 192.168.1.10: v0.8.0 · ok"))
        let without = DiagnosticsBundle.build(appVersion: "0.1.0 (1)", denKitVersion: "1", engine: "AVPlayer",
                                              events: [])
        #expect(!without.contains("Plugins:"))
    }

    @Test("no events still produces a valid local report")
    func test_diagnostics_emptyEvents() {
        let bundle = DiagnosticsBundle.build(appVersion: "0.1.0", denKitVersion: "1", engine: "AVPlayer",
                                             events: [])
        #expect(bundle.contains("Recent events (redacted):"))
        #expect(!bundle.contains("Support ID:"))
    }

    @Test("third-party plugin and event text is redacted, flattened, counted and byte bounded")
    func test_diagnostics_boundsHostileText() {
        let hostile = "Bearer abc.secret\nInjected: https://addon.example/private/token?api_key=hunter2 "
            + String(repeating: "🧪", count: 5_000)
        let addons = (0..<30).map { $0 == 0 ? "plugin-0 \(hostile)" : "plugin-\($0)" }
        let events = (0..<50).map {
            LogEvent(time: Date(), level: .warning, category: .addon,
                     message: "event-\($0) password=visible \(hostile)")
        }

        let bundle = DiagnosticsBundle.build(
            appVersion: hostile, denKitVersion: "1", engine: "AVPlayer", addons: addons, events: events
        )

        #expect(bundle.utf8.count <= DiagnosticsBundle.maxReportBytes)
        #expect(!bundle.contains("abc.secret"))
        #expect(!bundle.contains("hunter2"))
        #expect(!bundle.contains("password=visible"))
        #expect(!bundle.contains("/private/token"))
        #expect(!bundle.contains("\nInjected:"), "untrusted newlines cannot add report fields")
        #expect(bundle.contains("Bearer <redacted>"))
        #expect(bundle.contains("https://addon.example/…"))
        #expect(!bundle.contains("plugin-20"), "only the first 20 plugin records are retained")
    }

    @Test("visible plugin and log fields share the bounded hostile-text boundary")
    func test_diagnostics_displayFieldBoundsHostileText() {
        let hostile = "Plugin\nBearer abc.secret https://addon.example/private/token?api_key=hunter2 "
            + String(repeating: "🧪", count: 5_000)

        let field = DiagnosticsBundle.displayField(hostile)

        #expect(field.unicodeScalars.count <= 256)
        #expect(!field.contains("\n"))
        #expect(!field.contains("abc.secret"))
        #expect(!field.contains("hunter2"))
        #expect(!field.contains("/private/token"))
        #expect(field.contains("Bearer <redacted>"))
        #expect(field.contains("https://addon.example/…"))
    }
}
