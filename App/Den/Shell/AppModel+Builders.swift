import DenKit
import Foundation
import Synchronization

struct StreamResolverDependencies {
    let store: AddonStore
    let clients: AddonClientFactory
    let idSource: any ExternalIDSource
    let registry: AddonRegistry
    let deadStreams: DeadStreamStore
    let originalLanguageFor: @Sendable (MediaIdentifier) async -> String?
}

/// Small factory helpers pulled out of `AppModel.init` to keep that type within its length limit.
/// Plain builders (no view/opaque types) — safe to live in an extension across files.
extension AppModel {
    static func makeStreamResolver(_ dependencies: StreamResolverDependencies,
                                   ownerPreferences: UserPreferences) -> (StreamResolver, ActiveStreamProfile) {
        let warmOwner = AddonStreamCacheWarmOwner(scope: StreamResolutionScope.legacy.cacheWarmScope)
        let profile = ActiveStreamProfile(identity: .existingOwner, preferences: ownerPreferences,
                                          cacheWarmOwner: warmOwner)
        let provider = AddonSourcesProvider(
            store: dependencies.store, clients: dependencies.clients, idSource: dependencies.idSource,
            registry: dependencies.registry, deadStreams: dependencies.deadStreams,
            originalLanguageFor: dependencies.originalLanguageFor,
            preferredAudioLanguage: { await profile.scope.preferredAudioLanguage },
            interfaceLocale: { await profile.scope.interfaceLocale }, cacheWarmOwner: warmOwner)
        let resolver = StreamResolver(inner: provider, resolutionAuthority: { await profile.authority },
                               sourceAuthority: {
                                   await profile.availabilityAuthority(addons: dependencies.store.manifestURLs)
                               },
                               cacheWarmOwner: warmOwner)
        profile.onRetirement { retirement in Task { await resolver.retire(retirement) } }
        return (resolver, profile)
    }

    /// The app's add-on clients: streams and search on the uncached `addon` client, and the purposes that can afford
    /// staleness through their own disk caches. The dataset descriptor's transport is set per selection
    /// (`DatasetSelectionServices`).
    static func makeAddonClients(resilient: any HTTPClient, addon: any HTTPClient, subtitles: any HTTPClient,
                                 policy: AtlasPolicyScope) -> AddonClientFactory {
        var transports = AddonClientFactory.Transports(addon)
        // Resolve each manifest once and cache it stale-while-revalidate. Stream/catalog URLs stay live.
        transports.manifest = CachingHTTPClient(wrapping: addon, store: .persistent(named: "den-addon-manifests"),
                                                ttl: .days(1))
        transports.subtitles = subtitles
        // Catalog rows: the addon sends its own `max-age`+ETag, honoured here (1h fallback for any
        // catalog that doesn't) — the raw client used to refetch every Browse.
        //
        // Throttled like TMDB is. The catalog fan-out is nested task groups over addons × catalogs with no
        // bound of its own, so one addon declaring many catalogs (den-atlas declares 13 per media type)
        // fired that many simultaneous requests at a single host. With `.aggressive` (breaker opens at 3
        // failures) a burst that times out together can take the whole addon down, turning a slow row into
        // no rows. Bounding here fixes every catalog caller at once rather than each fan-out separately.
        transports.catalog = CachingHTTPClient(wrapping: ThrottledHTTPClient(wrapping: addon, maxConcurrent: 4),
                                               store: .persistent(named: "den-catalog-cache"), ttl: .hours(1))
        // Trailer resolutions (imdb → ytId → play URL) are stable → cached. Cache key includes the addon host, so
        // moving the trailer-service refetches. Short TTL: this caches the trailer /meta RESOLUTION (which points at
        // the trailer-service's own /play endpoint), not the video. Keep it fresh in case a resolution ever embeds a
        // time-limited URL or the service reselects a trailer — re-resolving is cheap. (The video is streamed by
        // AVPlayer directly, so it isn't cached here at all.) On the addon client: den-reel is an addon — addon
        // breaker pool and pacing, not TMDB's.
        transports.trailers = CachingHTTPClient(wrapping: addon, store: .persistent(named: "den-trailer-cache"),
                                                ttl: .hours(6))
        // The schedule is the same for every household, so atlas marks it cacheable; kept on disk for its max-age
        // and revalidated by ETag, so a relaunch within the hour asks nothing.
        transports.airing = CachingHTTPClient(wrapping: addon, store: .persistent(named: "den-airing-cache"),
                                              ttl: .hours(1))
        transports.index = embedHTTP
        transports.embed = embedHTTP
        transports.ranking = rankingHTTP
        transports.control = resilient
        return AddonClientFactory(transports, policy: policy)
    }

    /// The client every addon capability speaks through (sources, subtitles, catalog, search).
    ///
    /// `.aggressive` (45s timeout, 1 attempt, breaker opens at 3) on its own resilient client, so its
    /// per-host breaker pool is separate from TMDB's: a slow or dead addon — a LAN box that accepts the
    /// connection and never answers — is bounded and cannot drag TMDB/OMDb/DTDD down with it.
    ///
    /// Paced like TMDB, which addon traffic never was. Client-side pacing beats server-side for one
    /// household: the request is never sent, so a focus change that cancels the task costs the indexer
    /// nothing. Scout's own per-host limiter is the backstop for a client that misbehaves, not a
    /// substitute for this.
    ///
    /// Deliberately NOT cached. `/stream/` answers carry resolved, expiring debrid URLs, and a stale
    /// entry is served INSTANTLY while it revalidates — which would hand the player a dead link and read
    /// as a broken source. Callers that can afford staleness wrap this themselves (manifest, subtitles).
    /// The trackers this build can talk to. A key that exists and later goes bad is covered by `TrackerCircuit`.
    static func makeWatchSync(simkl: SimklClient) -> WatchSync {
        WatchSync([SimklTracker(client: simkl, token: { AppSecrets.secureStore.string(for: .simklAccessToken) })])
    }

    static func addonHTTPClient() -> any HTTPClient {
        AddonNetwork.client(over: transport)
    }

    /// The transport every client sits on: `URLSession.uncached` (no Foundation `URLCache` under
    /// `CachingHTTPClient`), with each request routed by `OriginRoutes` — to the LAN at home, with the Access
    /// token to the names behind Cloudflare Access away.
    nonisolated static let transport: any HTTPClient = AddonNetwork.routedTransport(
        over: URLSession.uncached,
        access: { AppSecrets.accessCredentials() },
        whenARouteFails: { Task { @MainActor in RouteResolver.routeFailed() } }
    )

    /// The mock discovery backend for `--uitesting`, chosen by the requested mock mode.
    /// The UI-test source provider — empty (the production default with no addons), or the mock, which can
    /// report every source as needing a download first so the readiness surfaces can be exercised.
    static func mockSources(for environment: AppEnvironment) -> any SourcesProviding {
        environment.emptySources ? EmptySourcesProvider()
            : MockSourcesProvider(uncached: environment.uncachedSources,
                                  undeliverable: environment.undeliverableSources,
                                  updateRequired: environment.sourceUpdateRequired)
    }

    static func mockDiscovery(for mode: AppEnvironment.MockMode) -> any Discovery {
        switch mode {
        case .normal: return MockDiscovery()
        case .personMissingKey: return MockDiscovery(personFailure: .missingAPIKey)
        case .pagingError: return MockDiscovery(browsePageFailure: MockBrowsePageFailure())
        case .empty: return EmptyDiscovery()
        case .error: return FailingDiscovery()
        }
    }

    /// The remote-config model under test: `--config-gate` returns a below-min config (so the update
    /// gate is testable), else the permissive default.
    static func uiTestingConfig() -> ConfigModel {
        let gated = ProcessInfo.processInfo.arguments.contains("--config-gate")
        let hardOnForeground = ProcessInfo.processInfo.arguments.contains("--config-hard-on-foreground")
        let profiles = ProcessInfo.processInfo.arguments.contains("--profiles")
        let fetches = Mutex(0)
        return ConfigModel(currentVersion: appVersion, fetcher: {
            let request = fetches.withLock { count in
                count += 1
                return count
            }
            let hard = gated || (hardOnForeground && request > 1)
            return hard ? RemoteConfig(minSupportedVersion: SemanticVersion(999, 0, 0), recommendedVersion: nil,
                                       features: [:], notice: nil)
                        : RemoteConfig(minSupportedVersion: SemanticVersion(0, 0, 0), recommendedVersion: nil,
                                       features: profiles ? [Feature.profiles: true] : [:], notice: nil)
        })
    }

    /// IMDb/RT/Metacritic ratings, as den-edge keeps them for every device. A kept title shows with no key; this TV's
    /// OMDb key, or its library there, lets den-edge look up one nobody has opened yet.
    ///
    /// Ratings keep their own disk store over `http`, where den-edge's max-age decides freshness (a minute on a
    /// stale rating, an hour on a title known to have none); a day is only the fallback for an answer naming none.
    static func makeRatings(over http: any HTTPClient) -> any RatingsProviding {
        let cached = CachingHTTPClient(wrapping: http, store: .persistent(named: "den-ratings-cache"), ttl: .days(1))
        return OMDbRatings(client: RatingsClient(httpClient: cached, baseURL: DenEdge.baseURL(),
                                          apiKey: { AppSecrets.omdbAPIKey },
                                          member: { RouteResolver.libraryKeys() }))
    }

    /// den-edge's TMDB (`/tmdb/3`), which every TMDB request asks first: it lends the household's key and keeps each
    /// answer for every device, so a page the web app or another TV has opened costs nothing here. Nil without a
    /// server: TMDB is then asked directly with this TV's own key, and without one Den shows the metadata onboarding.
    static var tmdbEdge: URL? { DenEdge.isConfigured() ? DenEdge.baseURL().appending(path: "tmdb/3") : nil }

    /// doesthedogdie.com content warnings, as den-edge keeps them for every device (CW-01). A kept title shows with no
    /// key at all; this TV's own key, or its library there, lets den-edge look up one nobody has opened yet.
    ///
    /// Warnings keep their own disk store over `http`, freshness set by den-edge's max-age as for ratings.
    static func makeContentWarnings(over http: any HTTPClient) -> any ContentWarningsProviding {
        let cached = CachingHTTPClient(wrapping: http, store: .persistent(named: "den-warnings-cache"), ttl: .days(1))
        return DDDContentWarnings(client: DoesTheDogDieClient(httpClient: cached, baseURL: DenEdge.baseURL(),
                                                       apiKey: { AppSecrets.doesTheDogDieKey },
                                                       member: { RouteResolver.libraryKeys() }))
    }
}
