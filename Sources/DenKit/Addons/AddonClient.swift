import Foundation

public enum AddonError: Error, Equatable, Sendable {
    case insecureScheme          // CC-16: manifest must be https
    case invalidManifest
    case responseTooLarge
    case http(Int)
    case decoding(String)
    case transport(String)
    /// The addon accepted the connection and then didn't answer in time. Distinct from `transport`,
    /// because it is the one failure where the addon is demonstrably RUNNING — telling someone to check
    /// it is running sends them to look at the one thing that is fine.
    case timedOut
    /// One of the separate first-party Den add-ons (Scout, Subtitles, Reel) that Den Hearth replaced. Its
    /// manifest may still load, but Den no longer uses it: the install has to be replaced with Den Hearth.
    case retiredDenAddon
}

/// An addon's runtime self-report from its `/health` endpoint (the ADDON-02 convention): whether it's
/// currently `degraded`, with an optional machine `reason` and human `detail`. Distinct from
/// manifest-reachability — an addon can be reachable (manifest 200) yet report itself degraded.
public struct AddonHealthStatus: Sendable, Equatable {
    public let degraded: Bool
    public let reason: String?
    public let detail: String?
    public init(degraded: Bool, reason: String?, detail: String?) {
        self.degraded = degraded
        self.reason = reason
        self.detail = detail
    }
    public static let ok = AddonHealthStatus(degraded: false, reason: nil, detail: nil)
}

/// Stremio Addon Protocol client (M3-01) — a **neutral** generic client; Den bundles
/// no addon (PLAN). `manifest.json` → validate; `/stream/{type}/{id}.json`;
/// `/subtitles/…`. Untrusted input is treated as hostile (CC-16): **https-only**,
/// a response **size cap**, and all addon strings are parsed defensively.
public final class AddonClient: Sendable {
    private let http: any HTTPClient
    /// The addon's own address, so a failure can name WHICH addon failed rather than "addon(s)".
    public var address: String { baseURL.host.map { $0 + (baseURL.port.map { ":\($0)" } ?? "") } ?? "unknown host" }
    // Not `private`: the corpus questions live in `AddonClient+Index.swift`, and they go through the same
    // address, transport and byte caps as every other call rather than reaching for URLSession themselves.
    let baseURL: URL
    /// Set only by a caller that validated this exact configured manifest as combined Hearth authority.
    private let hearthManifestURL: URL?
    /// Exact BCP-47 interface locale for source-presentation v1, asked only of Den's own managed service. nil keeps
    /// stock Stremio requests.
    private let sourcePresentationLocale: String?
    var requestsSourcePresentation: Bool { sourcePresentationLocale != nil }
    /// Whether this client talks to Den's own managed stream service (the validated combined Hearth install). Den's
    /// request extensions (presentation locale, `fresh`, `allowCinema`, the early-answer header) go only there: a
    /// third-party addon is sent a stock Stremio request, so it learns nothing about the viewer's language or the
    /// app's state from the URL or headers.
    private var isDenManaged: Bool { hearthManifestURL != nil }
    private let maxResponseBytes: Int
    /// The active profile's content policy, for a client that talks to den-atlas. nil asks unrestricted: every
    /// non-atlas addon is built without one, since none of them can honour it (and so none may serve a restricted
    /// profile's discovery).
    let policyScope: AtlasPolicyScope?
    private let diagnostics: DenLog

    public init(httpClient: any HTTPClient, baseURL: URL, maxResponseBytes: Int = 2 * 1024 * 1024,
                policy: AtlasPolicyScope? = nil, hearthManifestURL: URL? = nil,
                sourcePresentationLocale: String? = nil, diagnostics: DenLog = .shared) {
        self.diagnostics = diagnostics
        self.http = httpClient
        self.baseURL = baseURL
        self.maxResponseBytes = maxResponseBytes
        self.policyScope = policy
        self.hearthManifestURL = hearthManifestURL
        self.sourcePresentationLocale = hearthManifestURL == nil ? nil : sourcePresentationLocale
    }

    /// The policy as of this request. Read where the URL is built, never held across a suspension.
    var policy: AtlasAccessPolicy { policyScope?.current ?? .unrestricted }

    /// `items` plus the policy parameters atlas filters on. Callers may omit audience only for an Atlas route whose
    /// contract explicitly evaluates numeric age alone; exact-title maturity must retain the complete Kid policy.
    func withPolicy(_ items: [URLQueryItem], audience: Bool = true) -> [URLQueryItem] {
        items + (audience ? policy : policy.withoutAudienceGate()).queryItems
    }

    /// http is allowed ONLY for local/LAN addons (a self-hosted dev trailer/catalog service); a public
    /// addon must be https (CC-16, SSRF). localhost, `*.local`, and the RFC-1918 private ranges count.
    static func isLocalHost(_ url: URL) -> Bool {
        guard let host = url.host else { return false }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") { return true }
        // Exactly four labels, every one an octet. Dropping the non-numeric labels first let a public name
        // like `10.0.0.1.attacker.tld` read as 10.0.0.1 and pass as LAN — allowed over plain http.
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = labels.compactMap { UInt8($0) }
        guard labels.count == 4, octets.count == 4 else { return false }
        if octets[0] == 10 { return true }                                  // 10.0.0.0/8
        if octets[0] == 192 && octets[1] == 168 { return true }             // 192.168.0.0/16
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true } // 172.16.0.0/12
        return false
    }

    /// Whether a manifest URL may be added: an authority-bearing https URL, or http only to a LAN/local host. The
    /// manual-add UI shares this so it can never offer a URL the client would reject at runtime.
    public static func acceptsAddonURL(_ url: URL) -> Bool {
        guard let host = url.host, !host.isEmpty else { return false }
        return url.scheme == "https" || isLocalHost(url)
    }

    /// The manifest ids of the separate first-party add-ons Den Hearth replaced, and `com.den.addon`, the id
    /// Hearth's first builds served before it became `com.den.hearth`.
    public static let retiredDenAddonIDs: Set<String> = ["com.den.scout", "com.den.subtitles", "com.den.reel",
                                                         "com.den.addon"]

    public func manifest() async throws -> AddonManifest {
        guard baseURL.scheme == "https" || Self.isLocalHost(baseURL) else { throw AddonError.insecureScheme }
        let data = try await get(baseURL.appendingPathComponent("manifest.json"))
        let wire = try decode(Wire.Manifest.self, data)
        guard !wire.id.isEmpty, !wire.resources.isEmpty else { throw AddonError.invalidManifest }
        guard !Self.retiredDenAddonIDs.contains(wire.id) else { throw AddonError.retiredDenAddon }
        let catalogs = (wire.catalogs ?? []).map {
            AddonCatalog(type: $0.type == "series" ? .tv : .movie, catalogID: $0.id, name: $0.name ?? $0.id,
                         heading: $0.heading,
                         supportsCountry: $0.supportsCountry, supportsSearch: $0.supportsSearch,
                         supportsSkip: $0.supportsSkip, genreOptions: $0.genreOptions,
                         requiredExtras: $0.requiredExtras, serviceIDs: $0.serviceIDs)
        }
        return AddonManifest(id: wire.id, name: wire.name ?? wire.id, version: wire.version ?? "0",
                             resources: wire.resources, types: wire.types ?? [], catalogs: catalogs,
                             installID: wire.denInstallId, attributions: wire.denAttribution,
                             capabilities: wire.denCapabilities)
    }

    /// `catalog/{type}/{id}.json` (ADDON-01) — a browse row of titles from a `catalog` addon. Items are
    /// IMDb-keyed but carry `moviedb_id` (the TMDB bridge). Order is the addon's own (e.g. JustWatch charts),
    /// preserved as returned. The catalog's declared `type` fills in items that omit their own.
    /// `skip` is an **item offset**, not a page number (Stremio's convention), and the page size is whatever the
    /// addon returns — so callers must pass the count of items already held, never `page × pageSize`. A response
    /// shorter than the previous page means the catalog is exhausted (the protocol's own termination rule).
    /// `genre` is Stremio's single generic facet slot; forward it only when the catalog declared the extra.
    public func catalog(type: MediaType, id: String, country: String? = nil,
                        skip: Int? = nil, genre: String? = nil) async throws -> [AddonCatalogItem] {
        // Stremio delivers extras as a PATH segment (like subtitles): /catalog/<type>/<id>/country=SE&skip=100.json
        var extras: [(name: String, value: String)] = []
        if let country { extras.append((name: "country", value: country)) }
        if let genre { extras.append((name: "genre", value: genre)) }
        // Omit skip=0 so page 1 is byte-identical to the un-paged request — keeps the response cacheable and
        // keeps older addons that don't parse extras working exactly as before.
        if let skip, skip > 0 { extras.append((name: "skip", value: String(skip))) }
        let url = resourceURL("catalog/\(stremioType(type))/\(id)", extras: extras, query: withPolicy([]))
        let data = try await get(url)
        return try decode(Wire.CatalogResponse.self, data).metas.map { $0.toItem(defaultType: type) }
    }

    /// Search a catalog that declared the Stremio `search` extra (ADDON-03):
    /// `GET /catalog/{type}/{id}/search={query}.json` → ranked metas. The query is the same PATH-segment
    /// extra convention as `country=`, URL-encoded so spaces/punctuation don't corrupt the path.
    public func searchCatalog(type: MediaType, id: String, query: String) async throws -> [AddonCatalogItem] {
        let url = resourceURL("catalog/\(stremioType(type))/\(id)", extras: [(name: "search", value: query)],
                              query: withPolicy([]))
        let data = try await get(url)
        return try decode(Wire.CatalogResponse.self, data).metas.map { $0.toItem(defaultType: type) }
    }

    /// The addon's `/health` self-report (ADDON-02). Fully tolerant: a transport error, a non-2xx, or a
    /// non-JSON body (an older addon returning plain `"ok"`) all report NOT degraded — never throws.
    public func health() async -> AddonHealthStatus {
        await health(at: healthURL)
    }

    /// Read a service's explicitly routed health endpoint. Most Stremio addons use `healthURL`; combined
    /// Hearth is the exception: its authorized install lives at `/den/<config>`, while its aggregate health
    /// endpoint lives at `/den/health`, matching the browser and Hearth contracts.
    func health(at url: URL) async -> AddonHealthStatus {
        guard let data = try? await get(url),
              let dto = try? decode(Wire.HealthDTO.self, data) else {
            return .ok
        }
        return AddonHealthStatus(degraded: dto.status == "degraded", reason: dto.reason, detail: dto.detail)
    }

    /// Where `/health` lives. A configured install's base carries its config segment
    /// (`origin/<config>/manifest.json`), and the addon answers `/health` at its root, not under the
    /// config — so asking `<config>/health` got a 404 on every configured install and the degraded line
    /// never showed. An install at the root keeps asking its own base.
    var healthURL: URL {
        guard baseURL.path.count > 1,
              var root = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return baseURL.appendingPathComponent("health")
        }
        root.path = "/health"
        root.query = nil
        root.fragment = nil
        return root.url ?? baseURL.appendingPathComponent("health")
    }

    /// Stremio addon type path segment — **`series` for TV** (not TMDB's `tv`).
    func stremioType(_ type: MediaType) -> String {
        type == .movie ? "movie" : "series"
    }

    /// One opaque Stremio identifier as a URL path segment. Episode ids contain `:` separators; Den Web uses
    /// `encodeURIComponent` for this segment and the Edge install router matches that canonical form. Building the
    /// whole tail with `appendingPathComponent` left the colons literal, which made the native clients ask a valid
    /// Hearth install for a different (404) route while the browser worked.
    private func endpointURL(resource: String, type: MediaType, id: String) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let encodedID = id.addingPercentEncoding(withAllowedCharacters: Self.pathSegmentCharacters) else {
            throw AddonError.transport("invalid addon endpoint URL")
        }
        let basePath = components.percentEncodedPath.hasSuffix("/")
            ? String(components.percentEncodedPath.dropLast()) : components.percentEncodedPath
        components.percentEncodedPath = "\(basePath)/\(resource)/\(stremioType(type))/\(encodedID).json"
        guard let url = components.url else { throw AddonError.transport("invalid addon endpoint URL") }
        return url
    }

    private static let pathSegmentCharacters = CharacterSet.alphanumerics
        .union(CharacterSet(charactersIn: "-._~"))

    /// Builds a resource URL whose last segment carries Stremio `extra` args (`/…/search=x&genre=y.json`).
    ///
    /// The extras segment must be assigned through `percentEncodedPath`: `URL.appending(path:)` and
    /// `appendingPathComponent` both re-encode what they are given, so a pre-encoded value goes out
    /// double-escaped (`%20` → `%2520`) and the addon sees the literal escape sequence. Values are
    /// encoded here so `&`, `=`, `/` and spaces inside a value can't corrupt the path.
    private func resourceURL(_ segments: String, extras: [(name: String, value: String)] = [],
                             query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        let base = components?.path ?? ""
        let separator = base.hasSuffix("/") ? "" : "/"
        let args = extras
            .map { "\($0.name)=\($0.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0.value)" }
            .joined(separator: "&")
        let tail = args.isEmpty ? "\(segments).json" : "\(segments)/\(args).json"
        components?.percentEncodedPath = base + separator + tail
        if !query.isEmpty { components?.queryItems = query }
        return components?.url ?? baseURL
    }

    /// `dataset.json` — the Feature Provider descriptor (the Den superset `dataset` resource). Same
    /// https-only + size-cap guards as `manifest()`; the descriptor is tiny, so the default 2 MiB cap is ample.
    ///
    /// What the app reads from it is which corpus questions this addon answers. The blob fields it still
    /// carries name artifacts nobody downloads — see `DatasetDescriptor`.
    public func dataset() async throws -> DatasetDescriptor {
        guard baseURL.scheme == "https" || Self.isLocalHost(baseURL) else { throw AddonError.insecureScheme }
        let data = try await get(baseURL.appendingPathComponent("dataset.json"))
        return try decode(DatasetDescriptor.self, data)
    }

    /// Embed a search query through this addon's `/embed` route (den-atlas → den-embed) into the int8 vector
    /// for on-device ANN. The query MUST embed through the same service that built the corpus (the alignment
    /// rule) — this route guarantees it. Response is a single small vector, so the byte cap is tight.
    public func queryEmbed(_ text: String) async throws -> [Int8] {
        let url = baseURL.appendingPathComponent("embed")
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["text": text])
        let (data, _) = try await send(request, maxBytes: 256 * 1024)
        return try decode(Wire.EmbedResponse.self, data).vector.map { Int8(clamping: $0) }
    }

    /// `id` is `tt…` (movie) or `tt…:S:E` (series episode). Drops infoHash-only +
    /// non-http streams.
    public func streams(type: MediaType, id: String) async throws -> [AddonStream] {
        try await streamsResult(type: type, id: id).streams
    }

    /// Streams plus whatever the addon said about its own health.
    ///
    /// den-scout answers a healthy-but-empty list and a broken-upstream list identically — `200` with
    /// `{"streams":[]}` — and distinguishes them in an `X-Den-Degraded` header, precisely so the app can
    /// say which. Ignoring it is how "your source provider is down" reached a viewer as "check your plugins are
    /// running", naming the one component that was fine.
    ///
    /// `fresh` skips the device's cached copy, and asks Den's managed service to look again past its own caches
    /// (`?fresh=1`). An admitted answer offers a plain-address cache warm to the caller; it is not awaited here, and
    /// must be started by the caller's profile/capability owner. A limited answer offers no warm because Hearth did
    /// not build a new generation.
    ///
    /// `earlyAnswer` says a viewer is waiting on this list (`X-Den-Early-Answer: 1`): Hearth may then answer a
    /// second after its first indexer instead of on its slowest, reporting what it went without as `late`. Only a
    /// list a viewer looks at asks; one that a decision rests on (a download's search, race or fallback) waits for
    /// every indexer.
    ///
    /// The query items and the header are Den extensions and go only to Den's managed service (`isDenManaged`); a
    /// third-party addon gets the stock Stremio request.
    public func streamsResult(type: MediaType, id: String, fresh: Bool = false,
                              earlyAnswer: Bool = false,
                              allowCinemaRecordings: Bool = false) async throws -> AddonStreamsResult {
        var plain = try endpointURL(resource: "stream", type: type, id: id)
        if let sourcePresentationLocale {
            plain.append(queryItems: [
                URLQueryItem(name: "denInterfaceLocale", value: sourcePresentationLocale),
                URLQueryItem(name: "denSourcePresentationClient", value: "1"),
            ])
        }
        var url = plain
        if fresh, isDenManaged { url.append(queryItems: [URLQueryItem(name: "fresh", value: "1")]) }
        if allowCinemaRecordings, isDenManaged {
            url.append(queryItems: [URLQueryItem(name: "allowCinema", value: "1")])
        }
        let (data, response) = try await getWithResponse(
            url, cachePolicy: fresh ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy,
            headers: earlyAnswer && isDenManaged ? [Self.earlyAnswerHeader: "1"] : [:])
        let wire = try decode(Wire.StreamResponse.self, data)
        let advertised = try wire.sourcePresentationMode(requestedLocale: sourcePresentationLocale)
        let streams = wire.streams.enumerated().compactMap { index, stream in
            stream.toStream(index: index, sourcePresentation: advertised)
        }
        let degraded = response.value(forHTTPHeaderField: "X-Den-Degraded")
        let refreshAdmission: StreamRefreshAdmission = if !fresh {
            .notRequested
        } else if response.value(forHTTPHeaderField: "X-Den-Fresh")?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "limited" {
            .limited
        } else {
            .admitted
        }
        let plainRequestURL = plain
        // The app resolvers deliberately build short-lived clients from their current authorized manifest
        // snapshot. Keep this client alive until its offered, ten-second-bounded warm either runs or is discarded;
        // otherwise the owner can accept the warm after the resolver returns and silently do no plain request.
        // A request that carried no Den extension already was the plain request, and stored its answer there.
        let cacheWarm = refreshAdmission == .admitted && url != plain ? AddonStreamCacheWarm { [self] in
            guard !Task.isCancelled else { return }
            _ = try? await self.getWithResponse(
                plainRequestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10
            )
        } : nil
        return AddonStreamsResult(streams: streams, address: address,
                                  answer: wire.den?.toAnswer(), refreshAdmission: refreshAdmission,
                                  cacheWarm: cacheWarm,
                                  degradedReason: degraded.flatMap { $0.isEmpty ? nil : $0 },
                                  unavailabilityReason: wire.den?.unavailabilityReason
                                    .flatMap(StreamUnavailabilityReason.init(rawValue:)),
                                  hearthManifestURL: hearthManifestURL)
    }

    public func subtitles(type: MediaType, id: String, videoHash: String? = nil,
                          videoSize: Int? = nil, filename: String? = nil) async throws -> [AddonSubtitle] {
        // Stremio delivers request extras as a PATH segment, NOT a query string:
        //   /subtitles/<type>/<id>/videoHash=X&videoSize=Y&filename=Z.json
        // videoHash + videoSize drive OpenSubtitles hash matching (an exact-encode match is in sync);
        // filename lets a ranking addon judge release fit when there's no hash match.
        var extras: [String] = []
        if let videoHash { extras.append("videoHash=\(videoHash)") }
        if let videoSize { extras.append("videoSize=\(videoSize)") }
        if let filename {
            // Keep the value one clean segment/field: '/', '&', '=' would split the path or the
            // extra key=value pairs. Blanking them is harmless — the addon's ranker tokenizes on
            // non-alphanumerics anyway.
            let safe = filename.components(separatedBy: CharacterSet(charactersIn: "/&=")).joined(separator: " ")
            extras.append("filename=\(safe)")
        }
        let type = stremioType(type)
        let path = extras.isEmpty
            ? "subtitles/\(type)/\(id).json"
            : "subtitles/\(type)/\(id)/\(extras.joined(separator: "&")).json"
        let url = baseURL.appending(path: path)
        let data = try await get(url)
        return try decode(Wire.SubtitleResponse.self, data).subtitles.compactMap { $0.toSubtitle() }
    }

    // MARK: - Transport

    func get(_ url: URL) async throws -> Data { try await getWithResponse(url).0 }

    /// The body plus its response, for the one caller that needs a header off it.
    private func getWithResponse(_ url: URL, cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
                                 headers: [String: String] = [:], timeoutInterval: TimeInterval? = nil)
        async throws -> (Data, HTTPURLResponse) {
        // Enforce https-only (except RFC-1918/localhost LAN) uniformly for EVERY resource, not just
        // manifest/dataset — a direct use of streams()/meta()/subtitles()/catalog() that bypassed the
        // registry's manifest gate must not downgrade to plaintext or SSRF an arbitrary host.
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url, cachePolicy: cachePolicy)
        if let timeoutInterval { request.timeoutInterval = timeoutInterval }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return try await send(request, maxBytes: maxResponseBytes)
    }

    /// The request header that asks den-scout for an early stream list (`streamsResult(earlyAnswer:)`).
    public static let earlyAnswerHeader = "X-Den-Early-Answer"

    /// Every addon request goes through here, and is logged exactly once: resource kind, status or failure
    /// class, time taken, the addon's `Server-Timing` breakdown (where its time went — scrape, upstream, TMDB,
    /// yt-dlp, OpenSubtitles…), and a fresh `X-Request-Id`. Every den addon writes that id into its own
    /// request log line, so one grep joins the device's view of a request to the server's. An
    /// `X-Den-Degraded` reason gets a warning of its own. Every field is from a closed set or a validated
    /// number: no host (a configured provider), no path past the resource (it can carry an install
    /// segment, which is a credential), no error or header text.
    /// `accepting` names failure statuses that carry an answer of their own (atlas's 404 for an unknown series):
    /// they come back with their body and headers instead of throwing.
    func send(_ request: URLRequest, maxBytes: Int, accepting: Set<Int> = []) async throws -> (Data, HTTPURLResponse) {
        var request = request
        let rid = Self.newRequestID()
        request.setValue(rid, forHTTPHeaderField: "X-Request-Id")
        let kind = resourceKind(request.url ?? baseURL)
        let started = Date()
        let took = { "\(Int(Date().timeIntervalSince(started) * 1000))ms rid=\(rid)" }
        // `address` (the addon's host and port) names a configured provider, so it never reaches a log line; the
        // rid is what joins this line to the addon's own.
        let data: Data
        let response: HTTPURLResponse
        do {
            // boundedData caps the body DURING download — an untrusted addon can't OOM us
            // by declaring or dripping a huge response (the old post-buffer check was too late).
            (data, response) = try await VisitMeter.shared.track(.init(addonResource: kind)) {
                try await http.boundedData(for: request, maxBytes: maxBytes)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch HTTPClientError.responseTooLarge {
            diagnostics.warning(.addon, "\(kind) too large \(took())")
            throw AddonError.responseTooLarge
        } catch let error as URLError where error.code == .timedOut {
            // A timeout is its own answer: the addon is running and slow, not unreachable. Without this
            // case every stream lookup collapsed into `.transport`, so `AddonDegradation.timedOut` — and
            // the copy that says "It's running — it may be searching a slow source" — could never be
            // reached, and a scrape that merely outran its budget read as "couldn't reach your source
            // plugins".
            diagnostics.warning(.addon, "\(kind) timed out \(took())")
            throw AddonError.timedOut
        } catch {
            // The error's own text can carry the request URL (and with it the install segment) or a server
            // body, so only its class is logged — and thrown, since callers log the thrown error too.
            let failure = DenLog.errorClass(error)
            diagnostics.warning(.addon, "\(kind) failed: \(failure) \(took())")
            throw AddonError.transport(failure)
        }
        let timing = Self.timingSummary(response.value(forHTTPHeaderField: "Server-Timing")).map { " · \($0)" } ?? ""
        guard (200...299).contains(response.statusCode) || accepting.contains(response.statusCode) else {
            diagnostics.warning(.addon, "\(kind) \(response.statusCode) \(took())\(timing)")
            throw AddonError.http(response.statusCode)
        }
        diagnostics.debug(.addon, "\(kind) \(response.statusCode) \(took())\(timing)")
        if let reason = response.value(forHTTPHeaderField: "X-Den-Degraded") {
            diagnostics.warning(.addon, "\(kind): degraded (\(Self.degradedClass(reason))) rid=\(rid)")
        }
        return (data, response)
    }

    /// The resource a URL asks for — `stream`, `meta`, `subtitles`, `catalog`, `manifest.json` — i.e. the
    /// first path component past the addon's base (which itself may end in the install segment).
    /// Only a name from the addon protocol's own resources is logged; any other first component is `other`.
    private func resourceKind(_ url: URL) -> String {
        let known: Set<String> = ["stream", "meta", "subtitles", "catalog", "manifest.json", "account", "health",
                                  "dataset.json", "embed", "index", "prepare"]
        let rest = url.path.dropFirst(baseURL.path.count).split(separator: "/")
        guard let first = rest.first.map(String.init) else { return "other" }
        return known.contains(first) ? first : "other"
    }

    func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try decodeJSON(type, from: data) { AddonError.decoding($0) }
    }
}
