import DenKit
import Foundation
import Testing
@testable import Den

/// ADDON-02 — the Plugins screen must surface a *degraded* addon's self-report as an orange line
/// (accessibility id `plugin_degraded`), distinct from manifest-reachability. `AddonClientTests`
/// already covers the `/health` decode; what was missing is coverage that the **app** layer turns a
/// degraded `/health` into the exact status line `PluginsView.statusLine(_:)` renders.
///
/// The repo has no view-inspection library (ViewInspector) and `PluginsView` builds its `runtime`
/// state on-screen from `AddonRegistry.runtimeStatus(for:)`, so this drives that real registry path
/// through a stub transport and asserts the exact `StatusRow` the view constructs. `degradedLine`
/// below mirrors `PluginsView.statusLine(_:)`'s branch verbatim (health `.ok` + `status.degraded` →
/// `StatusRow.failure(status.detail ?? status.reason ?? "Degraded", id: "plugin_degraded")`); it is
/// the mapping the view uses, not the rendered SwiftUI hierarchy.
@MainActor
@Suite("Plugins health line (ADDON-02)")
struct PluginsHealthTests {
    private let manifestURL = URL(string: "https://addon.example/manifest.json")!

    /// A minimal transport routed by path substring — enough to resolve a manifest (so the health
    /// row's precondition, `health[url] == .ok`, holds) and answer `/health` with a canned body.
    private struct RouteHTTP: HTTPClient {
        let manifest: String
        let healthBody: String
        let healthStatus: Int
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url?.absoluteString ?? ""
            let (body, status): (String, Int) = url.contains("/health")
                ? (healthBody, healthStatus)
                : (manifest, 200)
            let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                           httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    private static let validManifest =
        #"{"id":"org.test.addon","name":"Test Addon","resources":["stream"],"types":["movie"]}"#

    private func registry(health: String, status: Int = 200) -> AddonRegistry {
        AddonRegistry(http: RouteHTTP(manifest: Self.validManifest, healthBody: health, healthStatus: status))
    }

    /// Mirror of `PluginsView.statusLine(_:)`'s degraded branch: the row (if any) the view appends
    /// under the green "provides" line, for the given resolved manifest + runtime health.
    private func degradedLine(health: AddonHealth, runtime: AddonHealthStatus) -> StatusRow? {
        guard case .ok = health, runtime.degraded else { return nil }
        return StatusRow.failure(runtime.detail ?? runtime.reason ?? "Degraded", id: "plugin_degraded")
    }

    @Test("a degraded /health surfaces the orange plugin_degraded line with the addon's detail")
    func test_degradedSurfacesLine() async {
        let reg = registry(health:
            #"{"status":"degraded","reason":"indexers","detail":"Sources temporarily unavailable"}"#)
        let health = await reg.health(for: manifestURL)          // → .ok(manifest): the row's precondition
        let runtime = await reg.runtimeStatus(for: manifestURL)  // → the degraded self-report

        #expect(runtime.degraded)
        #expect(runtime.detail == "Sources temporarily unavailable")

        let row = degradedLine(health: health, runtime: runtime)
        #expect(row != nil)
        #expect(row?.kind == .failure)                                   // orange (StatusRow.failure)
        #expect(row?.id == "plugin_degraded")
        #expect(row?.text == "Sources temporarily unavailable")          // detail preferred
        #expect(row?.systemImage == "exclamationmark.triangle.fill")
    }

    @Test("the degraded line falls back detail → reason → \"Degraded\"")
    func test_degradedTextFallback() async {
        // detail missing → reason is shown.
        let onlyReason = registry(health: #"{"status":"degraded","reason":"indexers"}"#)
        let reasonRow = degradedLine(health: await onlyReason.health(for: manifestURL),
                                     runtime: await onlyReason.runtimeStatus(for: manifestURL))
        #expect(reasonRow?.text == "indexers")

        // neither detail nor reason → the generic label.
        let bare = registry(health: #"{"status":"degraded"}"#)
        let bareRow = degradedLine(health: await bare.health(for: manifestURL),
                                   runtime: await bare.runtimeStatus(for: manifestURL))
        #expect(bareRow?.text == "Degraded")
    }

    @Test("a healthy addon shows no plugin_degraded line")
    func test_healthyNoLine() async {
        let reg = registry(health: #"{"status":"ok"}"#)
        let runtime = await reg.runtimeStatus(for: manifestURL)
        #expect(runtime.degraded == false)
        #expect(degradedLine(health: await reg.health(for: manifestURL), runtime: runtime) == nil)
    }

    @Test("a failed manifest is negatively cached — not re-probed within the TTL, re-probed after")
    func test_registry_failureNegativeCache() async {
        let counter = Counter()
        let clock = Clock()
        let reg = AddonRegistry(http: FailingHTTP(counter: counter), now: { clock.date })
        let url = URL(string: "https://addon.example/manifest.json")!

        _ = await reg.manifest(for: url)   // probe 1 → fails, negatively cached
        _ = await reg.manifest(for: url)   // within the 60s TTL → fast-fail, does NOT re-probe
        #expect(counter.count == 1)

        clock.date = Date(timeIntervalSince1970: 120)   // past the TTL
        _ = await reg.manifest(for: url)   // re-probes (a recovered addon can heal)
        #expect(counter.count == 2)
    }

    @Test("a resolved manifest is trusted for an hour, then resolved again")
    func test_registry_manifestMemoExpires() async {
        let counter = Counter()
        let clock = Clock()
        let reg = AddonRegistry(http: CountingManifestHTTP(counter: counter, manifest: Self.validManifest),
                                now: { clock.date })
        _ = await reg.manifest(for: manifestURL)
        clock.date = Date(timeIntervalSince1970: 3000)
        _ = await reg.manifest(for: manifestURL)
        #expect(counter.count == 1)

        clock.date = Date(timeIntervalSince1970: 3700)
        #expect(await reg.manifest(for: manifestURL) != nil)
        #expect(counter.count == 2)
    }

    @Test("a leftover separate Den add-on shows the Hearth message in Plugins and is never asked for anything")
    func test_retiredDenAddon() async {
        let scout = URL(string: "https://scout.example/CFG/manifest.json")!
        let hearth = URL(string: "https://hearth.example/den/CFG/manifest.json")!
        let reg = AddonRegistry(http: ManifestByHost(manifests: [
            "scout.example": #"{"id":"com.den.scout","name":"Den Scout","resources":["stream"]}"#,
            "hearth.example": #"{"id":"com.den.hearth","name":"Den Hearth","resources":["stream","subtitles","meta"]}"#,
        ]))

        guard case .failed(let error) = await reg.refresh(scout) else {
            Issue.record("a retired Den add-on must not resolve as healthy")
            return
        }
        #expect(PluginsView.reason(error) == "This Den add-on is no longer supported. Remove it and add Den Hearth.")
        guard case .failed(let cachedError) = await reg.health(for: scout) else {
            Issue.record("the negative cache must retain the exact retired reason")
            return
        }
        #expect(cachedError == .retiredDenAddon)
        #expect(await reg.urls([scout, hearth], providing: "stream") == [hearth])
    }

    @Test("manifest validation and diagnostics never expose a credential path")
    func test_manifestCredentialPrivacy() async throws {
        let hostless = try #require(URL(string: "https:/install/hostless-secret/manifest.json"))
        #expect(!AddonClient.acceptsAddonURL(hostless))
        #expect(AddonClient(httpClient: LeakingTransport(), baseURL: hostless).address == "unknown host")

        let sentinel = "registry-private-config-987"
        let url = try #require(URL(string: "https://addon.example/install/\(sentinel)/manifest.json"))
        let registry = AddonRegistry(http: LeakingTransport())
        _ = await registry.health(for: url)
        DenLog.shared.flush()

        #expect(!DenLog.sharedRingBuffer.snapshot().map(\.message).joined(separator: "\n").contains(sentinel))
    }

    private struct ManifestByHost: HTTPClient {
        let manifests: [String: String]
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let body = manifests[request.url?.host ?? ""] ?? ""
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private struct CountingManifestHTTP: HTTPClient {
        let counter: Counter
        let manifest: String
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            counter.count += 1
            return (Data(manifest.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private struct LeakingTransport: HTTPClient {
        struct Failure: Error, CustomStringConvertible {
            let url: URL
            var description: String {
                "transport refused credential \(url.deletingLastPathComponent().lastPathComponent) at "
                    + url.absoluteString
            }
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            throw Failure(url: request.url!)
        }
    }

    private final class Counter: @unchecked Sendable { var count = 0 }
    private final class Clock: @unchecked Sendable { var date = Date(timeIntervalSince1970: 0) }
    private struct FailingHTTP: HTTPClient {
        let counter: Counter
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            counter.count += 1
            throw URLError(.cannotConnectToHost)
        }
    }
}
