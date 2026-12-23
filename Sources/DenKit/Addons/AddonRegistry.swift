import Foundation

/// Resolves + caches each installed addon's **manifest** once, so Den routes requests by the addon's
/// declared `resources` (the Stremio model) instead of blindly querying every addon for everything. A
/// `catalog`-only addon is never asked for streams; a `stream`-only addon is never asked for catalogs.
///
/// This in-memory cache keeps capability lookups cheap after the first resolve. A newly-added addon resolves
/// lazily on first use (cache miss); a removed one simply drops out of `AddonStore.manifestURLs`, so no explicit
/// invalidation is needed. A resolved manifest is trusted for an hour, then resolved again through the disk-cached
/// client beneath, whose own headers decide whether that's a disk read, a 304 or a new manifest.
/// The resolve outcome for an installed addon — the manifest, or why it couldn't be resolved. Lets
/// Settings → Plugins surface *why* an addon isn't working (unreachable / invalid / HTTP error) instead
/// of a silently-absent row.
public enum AddonHealth: Sendable {
    case ok(AddonManifest)
    case failed(AddonError)
}

public actor AddonRegistry {
    public struct StreamInstallation: Sendable, Equatable {
        public let manifestURL: URL
        public let isHearthAuthority: Bool
    }
    /// Manifests and `/health` go over its `manifest` transport.
    private let clients: AddonClientFactory
    private let routes: OriginRoutes
    private var cache: [URL: (manifest: AddonManifest, resolvedAt: Date)] = [:]
    /// How long a resolved manifest answers without being resolved again: bounded, so an addon updated mid-session
    /// (new resources or catalogs) is seen without a relaunch.
    private static let manifestTTL: TimeInterval = 3600
    /// Recent manifest failures (URL → when it failed). A dead/unreachable addon isn't re-probed — paying
    /// its full transport timeout — on every capability lookup; it fails fast until the TTL, then re-probes,
    /// so a recovered addon heals without a restart. Short so recovery is quick. Fixes the "one down addon
    /// re-times-out on every Sources/Browse open" stall.
    private var failures: [URL: (error: AddonError, resolvedAt: Date)] = [:]
    private let now: @Sendable () -> Date
    private static let failureTTL: TimeInterval = 60

    public init(clients: AddonClientFactory, routes: OriginRoutes = .shared,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.clients = clients
        self.routes = routes
        self.now = now
    }

    public init(http: any HTTPClient, routes: OriginRoutes = .shared,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(clients: AddonClientFactory(http: http), routes: routes, now: now)
    }

    /// The addon's manifest — resolved once, then served from cache. nil if unreachable/invalid.
    public func manifest(for manifestURL: URL) async -> AddonManifest? {
        if case .ok(let manifest) = await health(for: manifestURL) { return manifest }
        return nil
    }

    /// Resolve (or serve cached) the manifest, keeping the failure reason. Successes are cached; a failure
    /// is negatively cached for a short TTL so a down addon fails fast instead of re-probing every call.
    public func health(for manifestURL: URL) async -> AddonHealth {
        if let cached = cache[manifestURL], now().timeIntervalSince(cached.resolvedAt) < Self.manifestTTL {
            return .ok(cached.manifest)
        }
        if let cached = failures[manifestURL], now().timeIntervalSince(cached.resolvedAt) < Self.failureTTL {
            // Preserve the semantic reason as well as the negative-cache work. In particular, a retired
            // first-party manifest must not turn into a generic transport failure when Settings asks again.
            return .failed(cached.error)
        }
        return await resolve(clients.manifest(manifestURL), manifestURL: manifestURL)
    }

    /// The manifest as the addon serves it now, past both caches, which it then replaces. For Settings › Plugins:
    /// an addon updated since its manifest was cached (a day on disk) shows what it is today.
    public func refresh(_ manifestURL: URL) async -> AddonHealth {
        var reloading = clients
        reloading.transports.manifest = Reloading(inner: clients.transports.manifest)
        return await resolve(reloading.manifest(manifestURL), manifestURL: manifestURL)
    }

    private func resolve(_ client: AddonClient, manifestURL: URL) async -> AddonHealth {
        do {
            let manifest = try await client.manifest()
            cache[manifestURL] = (manifest, now())
            failures[manifestURL] = nil
            DenLog.shared.info(.addon, "resolved \(manifest.id) [\(manifest.resources.joined(separator: ","))] @ \(Self.safeAddress(manifestURL))")
            return .ok(manifest)
        } catch is CancellationError {
            // A retired Settings task is not provider evidence. Do not poison the next open's negative cache.
            return .failed(.transport("cancelled"))
        } catch let error as AddonError {
            failures[manifestURL] = (error, now())
            DenLog.shared.warning(.addon, "manifest FAILED @ \(Self.safeAddress(manifestURL)) — \(Self.safeReason(error))")
            return .failed(error)
        } catch {
            let failure = AddonError.transport("\(DenLog.errorClass(error))")
            failures[manifestURL] = (failure, now())
            DenLog.shared.warning(.addon, "manifest FAILED @ \(Self.safeAddress(manifestURL)) — transport")
            return .failed(failure)
        }
    }

    /// Manifest paths can contain install credentials. Diagnostics may name only the public host/port.
    private nonisolated static func safeAddress(_ url: URL) -> String {
        guard let host = url.host else { return "unknown host" }
        return host + (url.port.map { ":\($0)" } ?? "")
    }

    private nonisolated static func safeReason(_ error: AddonError) -> String {
        switch error {
        case .insecureScheme: "insecure scheme"
        case .invalidManifest: "invalid manifest"
        case .responseTooLarge: "response too large"
        case .http(let status): "HTTP \(status)"
        case .decoding: "decoding"
        case .transport: "transport"
        case .timedOut: "timed out"
        case .retiredDenAddon: "retired Den add-on"
        }
    }

    /// The addon's runtime self-report from `/health` (ADDON-02) — degraded/reason/detail. Tolerant of
    /// old/unreachable addons (→ `.ok`). Not cached: it's fetched on demand (the Plugins screen), so the
    /// status is fresh when the user looks, with no background polling.
    public func runtimeStatus(for manifestURL: URL) async -> AddonHealthStatus {
        await clients.manifest(manifestURL).health()
    }

    /// Web admits only an installed combined Hearth base (`/den/<config>`), never the shared `/den/~<gid>`
    /// projection. Native additionally requires the installed manifest's minted id, so a third-party manifest
    /// that merely copies `com.den.hearth` cannot become household authority.
    static func isCombinedHearthInstall(_ manifestURL: URL, manifest: AddonManifest,
                                        routes: OriginRoutes) -> Bool {
        let parts = manifestURL.pathComponents.filter { $0 != "/" }
        guard parts.count == 3, parts[0] == "den", parts[2] == "manifest.json",
              !parts[1].isEmpty, !parts[1].hasPrefix("~"),
              let installID = manifest.installID, !installID.isEmpty,
              routes.isManagedHearthInstallRoute(manifestURL) else { return false }
        return true
    }

    /// The subset of `urls` whose addon declares `resource` ("stream", "subtitles", "catalog", …). Probes
    /// concurrently (a cache miss suspends the actor across its `await`, so the fetches overlap) — one
    /// slow/dead addon no longer serially blocks resolving the rest.
    public func urls(_ urls: [URL], providing resource: String) async -> [URL] {
        let flags = await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, url) in urls.enumerated() {
                group.addTask { (index, await self.manifest(for: url)?.provides(resource) == true) }
            }
            var result = [Bool](repeating: false, count: urls.count)
            for await (index, provides) in group { result[index] = provides }
            return result
        }
        return zip(urls, flags).filter { $0.1 }.map { $0.0 }
    }

    /// Stream installations in configured order, tagging the validated combined Hearth authority.
    /// A copied Hearth id, shared `~` projection, missing install id, or ordinary add-on remains a normal producer.
    public func streamInstallations(_ urls: [URL]) async -> [StreamInstallation] {
        let values = await withTaskGroup(of: (Int, StreamInstallation?).self) { group in
            for (index, url) in urls.enumerated() {
                group.addTask {
                    guard let manifest = await self.manifest(for: url), manifest.provides("stream") else {
                        return (index, nil)
                    }
                    let isHearth = manifest.supports(.playbackSessions)
                        && Self.isCombinedHearthInstall(url, manifest: manifest, routes: self.routes)
                    return (index, StreamInstallation(manifestURL: url, isHearthAuthority: isHearth))
                }
            }
            var resolved = [StreamInstallation?](repeating: nil, count: urls.count)
            for await (index, value) in group {
                resolved[index] = value
            }
            return resolved
        }
        return values.compactMap { $0 }
    }

    /// Trailer endpoints: every addon serving `meta`, except den-atlas. Hearth exposes Reel under the origin's
    /// unconfigured `/reel` mount (there is deliberately no separate Reel manifest); its combined install URL
    /// is still the authority proving that this is the user's approved first-party service. Other addons keep
    /// their ordinary configured manifest base.
    ///
    /// den-atlas serves `meta` for stock Stremio clients (oxyc/den-atlas#252) but never a trailer — its metas come
    /// from the dataset, which has none. A manifest declaring `denCapabilities` (den-spec capabilities-v1 §3) is
    /// asked only when it supports `.trailers`, at `/reel`; one without the field keeps the id rule: atlas left out,
    /// Hearth at `/reel`. Asking atlas would cost every detail page a request that cannot answer.
    public func trailerBaseURLs(_ urls: [URL]) async -> [URL] {
        let resolved = await withTaskGroup(of: (Int, URL?).self) { group in
            for (index, manifestURL) in urls.enumerated() {
                group.addTask {
                    guard let manifest = await self.manifest(for: manifestURL), manifest.provides("meta") else {
                        return (index, nil)
                    }
                    let asked = manifest.capabilities == nil ? !manifest.supports(.dataset)
                                                             : manifest.supports(.trailers)
                    guard asked else { return (index, nil) }
                    if manifest.supports(.trailers),
                       var origin = URLComponents(url: manifestURL, resolvingAgainstBaseURL: false) {
                        origin.path = "/reel"
                        origin.query = nil
                        origin.fragment = nil
                        return (index, origin.url)
                    }
                    return (index, manifestURL.deletingLastPathComponent())
                }
            }
            var result = [(Int, URL)]()
            for await (index, url) in group {
                if let url { result.append((index, url)) }
            }
            return result.sorted { $0.0 < $1.0 }.map(\.1)
        }
        var seen = Set<URL>()
        return resolved.filter { seen.insert($0).inserted }
    }

    /// Pre-resolve manifests (e.g. at launch) so the first playback/browse doesn't pay the fetches. Concurrent.
    public func warm(_ urls: [URL]) async {
        await withTaskGroup(of: Void.self) { group in
            for url in urls { group.addTask { _ = await self.manifest(for: url) } }
        }
    }
}

/// Sends every request with `.reloadIgnoringLocalCacheData`, which `CachingHTTPClient` answers live.
private struct Reloading: HTTPClient {
    let inner: any HTTPClient

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await inner.data(for: reloading(request))
    }

    func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        try await inner.boundedData(for: reloading(request), maxBytes: maxBytes)
    }

    private func reloading(_ request: URLRequest) -> URLRequest {
        var request = request
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }
}
