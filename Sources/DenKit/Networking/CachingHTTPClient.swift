import Foundation
import Synchronization

/// Wraps **any** `HTTPClient` with a persistent disk cache for cacheable GETs, honouring the origin's
/// HTTP caching semantics so a plugin owns its own freshness via headers:
/// - **`Cache-Control: max-age`** (less any `Age`) sets the TTL; the per-URL `ttl` closure is only a fallback
///   for a response that declares none.
/// - **`stale-while-revalidate=N`**: for N seconds past expiry the stale copy is returned instantly and
///   refreshed in the background. Past that window the entry is a miss: the caller waits for the origin.
/// - **`stale-if-error=N`**: for N seconds past expiry a stale copy stands in for an origin that fails
///   (throws, 5xx, 429), and further fetches back off for a short window.
/// - **`must-revalidate`** / **`no-cache`**: the stored copy is never served stale; `no-cache` is stored with
///   no freshness at all, so every use is a conditional request.
/// - **`no-store`** opts the response out of storage entirely.
/// - Revalidation is a **conditional GET** — `If-None-Match` (ETag) and/or `If-Modified-Since` (Last-Modified)
///   — so an unchanged resource returns **`304`** and the cached body is reused.
/// - An origin answering 401/403/404/410 (or any other 4xx, or a now-`no-store` 200) to a revalidation drops
///   the stored copy; only 5xx, 429 and transport failures keep it.
///
/// A hit replays the stored status and headers (`Content-Type`, `Cache-Control`, `ETag`, `Last-Modified`,
/// `X-Den-Degraded`). A request whose `cachePolicy` is `.reloadIgnoringLocalCacheData` skips the stored copy:
/// it's fetched live, and the answer replaces it. Cache key = the full request URL (hashed by the store). Only
/// GETs are cached, and only a 200 (or a 404 with an explicit `max-age`); do NOT wrap dynamic or user-specific
/// APIs (stream URLs, tracker watchlists) — those must stay live.
public final class CachingHTTPClient: HTTPClient {
    private let wrapped: any HTTPClient
    private let store: DiskCacheStore
    /// Fallback TTL, used only when a response carries no `Cache-Control: max-age`.
    private let ttl: @Sendable (URL) -> TimeInterval
    private let time: any TimeSource
    /// When true, only origin directives create freshness/stale windows. A response without max-age is stored
    /// for validator-based revalidation but is immediately stale.
    private let trustsOriginOnly: Bool
    /// After a failed fetch, serve the stale copy for at most this long before asking the origin again —
    /// so a down origin isn't re-hit on every request.
    private static let errorBackoff: TimeInterval = 60
    /// The shortest stale-if-error window a response that names none gets; see `staleness`.
    static let errorWindowFloor: TimeInterval = .days(7)
    /// The response headers a cache hit replays.
    static let replayedHeaders = ["Content-Type", "Cache-Control", "ETag", "Last-Modified", "X-Den-Degraded"]

    private typealias Flight = Task<(Data, HTTPURLResponse), any Error>
    private typealias Fetch = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    /// Foreground fetches still in progress, by `flightKey` — see `sharedFetch`.
    private let inFlight = Mutex<[String: Flight]>([:])

    public convenience init(wrapping wrapped: any HTTPClient, store: DiskCacheStore, ttl: TimeInterval,
                            trustsOriginOnly: Bool = false, time: any TimeSource = SystemTimeSource()) {
        self.init(wrapping: wrapped, store: store, ttl: { _ in ttl },
                  trustsOriginOnly: trustsOriginOnly, time: time)
    }

    public init(wrapping wrapped: any HTTPClient, store: DiskCacheStore,
                ttl: @escaping @Sendable (URL) -> TimeInterval, trustsOriginOnly: Bool = false,
                time: any TimeSource = SystemTimeSource()) {
        self.wrapped = wrapped
        self.store = store
        self.ttl = ttl
        self.trustsOriginOnly = trustsOriginOnly
        self.time = time
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await serve(request, maxBytes: nil) { try await self.wrapped.data(for: $0) }
    }

    /// Cache the **bounded** fetch too: a miss / revalidation delegates to the wrapped client's
    /// `boundedData`, so an untrusted addon body stays capped mid-download (routing it through the naive
    /// `data(for:)` default would buffer it unbounded — an OOM vector).
    public func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        try await serve(request, maxBytes: maxBytes) { try await self.wrapped.boundedData(for: $0, maxBytes: maxBytes) }
    }

    /// What a cached answer is kept under: the request without its API key.
    ///
    /// A key is a credential, not part of the question. Keying on the whole URL meant rotating the TMDB key
    /// silently orphaned every answer already cached — the same questions, asked again, because the string
    /// they were filed under had changed. den-edge keys its shared cache the same way (`cache_key`, tmdb.rs)
    /// and so does the web app (`keyOf`, tmdbCache.ts); this was the one place that did not.
    ///
    /// Only `api_key` is dropped, and only where it is present, so every non-TMDB URL keys exactly as before.
    static func cacheKey(for url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = parts.queryItems,
              items.contains(where: { $0.name == "api_key" })
        else { return url.absoluteString }
        let kept = items.filter { $0.name != "api_key" }
        parts.queryItems = kept.isEmpty ? nil : kept
        return parts.url?.absoluteString ?? url.absoluteString
    }

    /// Shared cache path: a fresh copy is served as is; a stale one inside its stale-while-revalidate window is
    /// served and revalidated in the background; anything else waits on `sharedFetch`. `fetch` is the wrapped
    /// client's `data`/`boundedData`, so every fetch inherits the same byte cap (`maxBytes`, nil for an uncapped
    /// `data(for:)`).
    private func serve(_ request: URLRequest, maxBytes: Int?, _ fetch: @escaping Fetch) async throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        guard method == "GET", let url = request.url else {
            return try await fetch(request)   // only GETs are cacheable
        }
        let key = Self.cacheKey(for: url)
        // `.reloadIgnoringLocalCacheData` asks for the origin's answer now: it's fetched live, and stored.
        let reload = request.cachePolicy == .reloadIgnoringLocalCacheData
        let cached = reload ? nil : await store.entry(for: key)
        if let cached, cached.isFresh || cached.canServeStale {
            if cached.isFresh {
                Perf.signposter.emitEvent("http cache: fresh")
            } else {
                Perf.signposter.emitEvent("http cache: stale")
                revalidate(key: key, request: request, url: url, cached: cached, fetch: fetch)
            }
            return Self.replay(cached, url: url)
        }
        if cached == nil {
            Perf.signposter.emitEvent("http cache: miss")
        } else {
            Perf.signposter.emitEvent("http cache: revalidate")
        }
        return try await sharedFetch(request, key: key, url: url, maxBytes: maxBytes, cached: cached, reload: reload, fetch)
    }

    /// A foreground fetch, sent once however many callers ask at the same moment: a screen whose rows all want
    /// the same list, or a view that re-fires its load, would otherwise send N identical requests for one
    /// body (and N chances to trip a rate limit). Every concurrent GET for the same URL waits on one
    /// in-flight fetch; the entry is dropped when it settles, success or failure, so a failure is never
    /// replayed to the next caller. Like the cache itself, it keys on the URL, so the first caller's
    /// request is the one that goes out.
    ///
    /// The byte cap is part of the key: a capped fetch must never hand its body to an uncapped caller, nor
    /// an uncapped one hand an unbounded body to a caller that asked for a cap. So is a reload, which must not
    /// be answered with the stale copy a failing conditional fetch may fall back to.
    ///
    /// The fetch runs in its own unstructured `Task`, so a caller that gives up (a view scrolled away)
    /// can't cancel it for the others still waiting. That caller still gets its `CancellationError` once
    /// the fetch settles, rather than a late result it would paint over whatever replaced it.
    private func sharedFetch(_ request: URLRequest, key: String, url: URL, maxBytes: Int?, // swiftlint:disable:this function_parameter_count
                             cached: DiskCacheStore.Cached?, reload: Bool,
                             _ fetch: @escaping Fetch) async throws -> (Data, HTTPURLResponse) {
        let flightKey = key + (maxBytes.map { " maxBytes=\($0)" } ?? "") + (reload ? " reload" : "")
        let flight = inFlight.withLock { flights -> Flight in
            if let existing = flights[flightKey] { return existing }
            let flight = Flight { [self] in
                // Dropped only after the store below, so a caller arriving next finds the cached copy.
                defer { inFlight.withLock { _ = $0.removeValue(forKey: flightKey) } }
                return try await fetchInForeground(request, key: key, url: url, cached: cached, fetch)
            }
            flights[flightKey] = flight
            return flight
        }
        let result = await flight.result
        try Task.checkCancellation()
        return try result.get()
    }

    /// Ask the origin — conditionally when there's a copy — and apply its answer. A failure falls back to the
    /// copy while its stale-if-error window lasts, and otherwise reaches the caller as it came.
    private func fetchInForeground(_ request: URLRequest, key: String, url: URL, cached: DiskCacheStore.Cached?,
                                   _ fetch: Fetch) async throws -> (Data, HTTPURLResponse) {
        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await fetch(cached.map { Self.conditional(request, for: $0) } ?? request)
        } catch {
            if let cached, cached.canServeOnError, !(error is CancellationError) {
                return await serveOnError(
                    cached, key: key, url: url, reason: "\(DenLog.errorClass(error))", window: Self.errorBackoff
                )
            }
            throw error
        }
        switch Self.verdict(response, hasCopy: cached != nil) {
        case .notModified:
            guard let cached else { return (data, response) }
            Perf.signposter.emitEvent("http cache: 304")
            let refreshed = await refresh(cached, with: response, key: key, url: url)
            return (cached.data, refreshed)
        case .replace:
            Perf.signposter.emitEvent("http cache: stored")
            await persist(data, response, key: key, url: url)
        case .drop:
            if cached != nil { await store.remove(key) }
        case .failing:
            if let cached, cached.canServeOnError {
                return await serveOnError(
                    cached, key: key, url: url, reason: "HTTP \(response.statusCode)",
                    window: backoff(for: response)
                )
            }
        case .unusable:
            break
        }
        return (data, response)
    }

    private func serveOnError(_ cached: DiskCacheStore.Cached, key: String, url: URL,
                              reason: String, window: TimeInterval)
        async -> (Data, HTTPURLResponse) {
        DenLog.shared.warning(.http, "cache: \(url.host ?? "?")\(url.path) failed (\(reason)); serving the stale copy")
        await store.hold(cached, for: key, window: window, notPast: cached.errorUntil)
        return Self.replay(cached, url: url)
    }

    /// Respect the origin's explicit pacing window (delta seconds, HTTP date and supported rate-limit reset
    /// headers), falling back only when it did not name one. The stale deadline remains the hard upper bound.
    private func backoff(for response: HTTPURLResponse) -> TimeInterval {
        RetryPolicy.retryAfter(for: response, now: time.now) ?? Self.errorBackoff
    }

    /// What an origin's answer does to the stored copy.
    enum Verdict: Equatable {
        /// A 304 for the copy we asked about: keep its body, take the new headers.
        case notModified
        /// A storable answer: it replaces the copy.
        case replace
        /// The origin no longer serves this (401/403/404/410, any other 4xx) or no longer lets it be kept.
        case drop
        /// A 5xx or 429: the origin is struggling, which says nothing about the copy.
        case failing
        /// Anything else (a 304 nobody asked for, a 206, a 1xx/3xx): pass it on and leave the copy alone.
        case unusable
    }

    static func verdict(_ response: HTTPURLResponse, hasCopy: Bool) -> Verdict {
        let status = response.statusCode
        if status == 304 { return hasCopy ? .notModified : .unusable }
        if isStorable(response) { return .replace }
        if status >= 500 || status == 429 { return .failing }
        if (400..<500).contains(status) || (status == 200 && storageForbidden(response)) { return .drop }
        return .unusable
    }

    /// The request, carrying `cached`'s validators and bypassing any intermediate cache, so OUR validators
    /// drive the 304.
    private static func conditional(_ request: URLRequest, for cached: DiskCacheStore.Cached) -> URLRequest {
        var conditional = request
        conditional.cachePolicy = .reloadIgnoringLocalCacheData
        if let etag = cached.etag { conditional.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let lastModified = cached.lastModified {
            conditional.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }
        return conditional
    }

    private static func replay(_ cached: DiskCacheStore.Cached, url: URL) -> (Data, HTTPURLResponse) {
        (cached.data, HTTPURLResponse(url: url, statusCode: cached.status, httpVersion: nil, headerFields: headers(of: cached))!)
    }

    /// The stored headers, keyed by the `replayedHeaders` spellings, with the validators an entry written without
    /// headers still carries.
    private static func headers(of cached: DiskCacheStore.Cached) -> [String: String] {
        var headers = cached.headers
        if headers["ETag"] == nil, let etag = cached.etag { headers["ETag"] = etag }
        if headers["Last-Modified"] == nil, let lastModified = cached.lastModified { headers["Last-Modified"] = lastModified }
        return headers
    }

    /// Store a response under the freshness and stale windows its headers give it.
    private func persist(_ data: Data, _ response: HTTPURLResponse, key: String, url: URL) async {
        let directives = CacheDirectives(response)
        let headers = Self.replayedHeaders.reduce(into: [String: String]()) { kept, name in
            kept[name] = response.value(forHTTPHeaderField: name)
        }
        await store.store(data, for: key, ttl: freshness(directives, response, url: url),
                          etag: response.value(forHTTPHeaderField: "ETag"),
                          lastModified: response.value(forHTTPHeaderField: "Last-Modified"),
                          status: response.statusCode, headers: headers, stale: staleness(directives, url: url))
    }

    /// A 304 refreshes the copy: its headers update the stored ones (a rotated ETag, a new max-age), and the
    /// merged set decides the new freshness. Returns the response a caller should see.
    private func refresh(_ cached: DiskCacheStore.Cached, with notModified: HTTPURLResponse,
                         key: String, url: URL) async -> HTTPURLResponse {
        var headers = Self.headers(of: cached)
        for name in Self.replayedHeaders + ["Age"] {
            if let value = notModified.value(forHTTPHeaderField: name) { headers[name] = value }
        }
        let merged = HTTPURLResponse(url: url, statusCode: cached.status, httpVersion: nil, headerFields: headers)!
        // A revalidation may revoke permission to retain the entity. It can satisfy this caller from the copy that
        // was already read, but no later request may observe it.
        if Self.storageForbidden(merged) {
            await store.remove(key)
            return merged
        }
        let directives = CacheDirectives(merged)
        let keptHeaders = Self.replayedHeaders.reduce(into: [String: String]()) { kept, name in
            kept[name] = merged.value(forHTTPHeaderField: name)
        }
        await store.refreshMetadata(
            of: cached, for: key, ttl: freshness(directives, merged, url: url),
            etag: merged.value(forHTTPHeaderField: "ETag"),
            lastModified: merged.value(forHTTPHeaderField: "Last-Modified"),
            status: merged.statusCode, headers: keptHeaders, stale: staleness(directives, url: url)
        )
        return merged
    }

    /// Seconds the response stays fresh: the origin's `max-age` less the `Age` it has already spent in an
    /// upstream cache, else the caller's per-URL fallback. `no-cache` gives none, so every use revalidates.
    private func freshness(_ directives: CacheDirectives, _ response: HTTPURLResponse, url: URL) -> TimeInterval {
        if directives.noCache { return 0 }
        guard let maxAge = directives.maxAge else { return trustsOriginOnly ? 0 : ttl(url) }
        let age = response.value(forHTTPHeaderField: "Age").flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) } ?? 0
        return max(0, maxAge - max(0, age))
    }

    /// The stale windows: the origin's own when it names them, none under `must-revalidate` / `no-cache`.
    ///
    /// A response that names none gets bounded defaults (serving stale used to have no limit at all): it may be
    /// served while revalidating for as long again as this store's own TTL for the URL — the staleness the
    /// store's owner already chose to accept — and in place of a failing origin for that long or a week,
    /// whichever is longer, so a TV offline for a few days still shows what it showed before rather than an error.
    private func staleness(_ directives: CacheDirectives, url: URL) -> DiskCacheStore.Staleness {
        if directives.noCache || directives.mustRevalidate { return .none }
        let fallback = trustsOriginOnly ? 0 : ttl(url)
        return .init(whileRevalidating: directives.staleWhileRevalidate ?? fallback,
                     ifError: directives.staleIfError
                        ?? (trustsOriginOnly ? 0 : max(fallback, Self.errorWindowFloor)))
    }

    /// Parse `Cache-Control: max-age=<seconds>`. nil when absent/unparseable so the caller falls back to its own TTL.
    static func maxAge(_ response: HTTPURLResponse) -> TimeInterval? { CacheDirectives(response).maxAge }

    /// Whether a fetched response may be persisted: a `200`, or a `404` whose origin gave it an explicit
    /// `max-age` (a title known to be absent, which would otherwise be asked about on every view), unless marked
    /// `no-store`. A `404` without one is not kept: absence that isn't declared stable may be filled any moment.
    /// Never a `206 Partial Content`: this cache keys on the URL and ignores `Range`, so a partial would replay as
    /// a synthesized whole for a later full/differently-ranged read — the bug that disabled OSHash range reads.
    static func isStorable(_ response: HTTPURLResponse) -> Bool {
        let directives = CacheDirectives(response)
        guard !directives.noStore else { return false }
        return response.statusCode == 200 || (response.statusCode == 404 && directives.maxAge != nil)
    }

    /// The origin explicitly forbids storing this response (`no-store`). Matched only against the `Cache-Control`
    /// header value, never the URL/ETag.
    static func storageForbidden(_ response: HTTPURLResponse) -> Bool { CacheDirectives(response).noStore }

    /// Background conditional revalidation of an entry inside its stale-while-revalidate window (deduped in the
    /// store; the stale copy is already served). A `304` refreshes it, a storable answer replaces it, a
    /// 4xx drops it; a 5xx, 429 or transport failure backs off, never past the window.
    private func revalidate(key: String, request: URLRequest, url: URL, cached: DiskCacheStore.Cached,
                            fetch: @escaping Fetch) {
        Task { [self] in
            guard await store.beginRevalidation(key) else { return }
            do {
                let (data, response) = try await fetch(Self.conditional(request, for: cached))
                switch Self.verdict(response, hasCopy: true) {
                case .notModified: _ = await refresh(cached, with: response, key: key, url: url)
                case .replace: await persist(data, response, key: key, url: url)
                case .drop: await store.remove(key)
                case .failing, .unusable:
                    DenLog.shared.notice(.http, "cache: revalidating \(url.host ?? "?")\(url.path) got HTTP \(response.statusCode)")
                    await store.hold(
                        cached, for: key, window: backoff(for: response), notPast: cached.staleUntil
                    )
                }
            } catch {
                DenLog.shared.notice(.http, "cache: revalidating \(url.host ?? "?")\(url.path) failed: \(DenLog.errorClass(error))")
                await store.hold(cached, for: key, window: Self.errorBackoff, notPast: cached.staleUntil)
            }
            await store.endRevalidation(key)
        }
    }
}

/// The `Cache-Control` directives this cache acts on — a comma-separated list, case-insensitive, tolerating
/// optional whitespace around `=` and surrounding quotes on a value (RFC 9111 BWS).
struct CacheDirectives {
    var maxAge: TimeInterval?
    var staleWhileRevalidate: TimeInterval?
    var staleIfError: TimeInterval?
    var noStore = false
    var noCache = false
    var mustRevalidate = false

    init(_ response: HTTPURLResponse) {
        guard let header = response.value(forHTTPHeaderField: "Cache-Control")?.lowercased() else { return }
        for directive in header.split(separator: ",") {
            let parts = directive.split(separator: "=", maxSplits: 1)
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            let seconds = parts.count == 2
                ? TimeInterval(parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))).map { max(0, $0) }
                : nil
            switch name {
            case "max-age": maxAge = maxAge ?? seconds
            case "stale-while-revalidate": staleWhileRevalidate = staleWhileRevalidate ?? seconds
            case "stale-if-error": staleIfError = staleIfError ?? seconds
            case "no-store": noStore = true
            case "no-cache": noCache = true   // also the field-qualified `no-cache="…"`, read as the whole response
            case "must-revalidate": mustRevalidate = true
            default: continue
            }
        }
    }
}
