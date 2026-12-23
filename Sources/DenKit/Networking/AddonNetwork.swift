import Foundation
import Synchronization

/// How Den's Apple apps (tvOS and iPhone) reach the addons — one construction, so the two cannot drift.
///
/// The client is `Throttled(Resilient(Routed(transport)))` and deliberately has NO cache under it. `/stream/`
/// answers carry resolved, expiring debrid URLs, and a cached entry is served instantly while it revalidates,
/// which would hand the player a dead link and read as a broken source. A caller that can afford staleness
/// (manifests, catalogs, subtitles) wraps this in its own `CachingHTTPClient`.
public enum AddonNetwork {
    /// The one breaker pool behind every client that reaches the addons: the capability fan-outs, atlas's
    /// billboard GETs and `/embed`, and the dataset sync. A 429 or an outage one of them has been told about
    /// reaches the others, and they stop asking. The pool is keyed per host and port, so sharing it can't let
    /// one addon's trouble close another's.
    public static let breakers = HostCircuitBreakers(policy: .aggressive)

    /// `base` with each request routed by `routes` — to the LAN at home, with the Access token to the names
    /// behind Cloudflare Access away. A request that fails at its chosen address calls
    /// `whenARouteFails`, so the route table is probed again.
    public static func routedTransport(
        over base: any HTTPClient, routes: OriginRoutes = .shared,
        access: @escaping @Sendable () -> OriginRoutes.AccessToken?,
        whenARouteFails: @escaping @Sendable () -> Void
    ) -> any HTTPClient {
        routes.configureAccess(token: access)
        routes.whenARouteFails(whenARouteFails)
        return RoutedHTTPClient(wrapping: base, routes: routes)
    }

    /// The client every addon capability speaks through (sources, subtitles, catalog, search).
    ///
    /// `.aggressive` (45s timeout, 1 attempt, breaker opens at 3), so a slow or dead addon — a LAN box that
    /// accepts the connection and never answers — is bounded. Paced like TMDB: client-side pacing beats
    /// server-side for one household, since a request a cancelled task never sends costs the indexer nothing.
    /// Den's own services (per `routes`) are not paced here; they own their upstream pacing.
    public static func client(over routedTransport: any HTTPClient, routes: OriginRoutes = .shared,
                              breakers: HostCircuitBreakers = AddonNetwork.breakers) -> any HTTPClient {
        ThrottledHTTPClient(wrapping: ResilientHTTPClient(wrapping: routedTransport, policy: .aggressive,
                                                          breakers: breakers),
                            maxConcurrent: AppleNetworkPolicy.denServiceConcurrentRequests,
                            minInterval: .milliseconds(40),
                            unpaced: { routes.isDenService($0) })
    }
}

/// Keeps `OriginRoutes` on the address each of Den's services answers on from where this device is now (den-spec
/// routes-v1): refreshed at launch and on every network change by the app, and after a request to a
/// chosen address fails. The home check (routes-v1 §3) is the app's, since it needs the app's library key.
public final class RouteRefresher: Sendable {
    /// When a refresh takes the device off the LAN it was just on, it probes again after these: a den-edge
    /// restart takes seconds, and without them the device stays on the public relay until the network changes.
    public static let homeRetries: [Duration] = [.seconds(15), .seconds(60), .seconds(300)]
    /// A failing request probes again at most this often: a service that is down everywhere fails every request.
    public static let retryGap = Duration.seconds(30)

    private struct State {
        var running: Task<Void, Never>?
        var lastRetry: ContinuousClock.Instant?
    }

    private let routes: OriginRoutes
    private let edge: @Sendable () -> URL
    private let probe: any HTTPClient
    private let homeCheck: @Sendable (URL) async -> Bool
    private let homeRetries: [Duration]
    private let state = Mutex(State())

    /// - Parameter edge: the BOOTSTRAP address, not the request origin: the table is fetched from den-edge on
    ///   the LAN, while requests are addressed at its public name and routed from there.
    /// - Parameter probe: must not route through `OriginRoutes`.
    public init(routes: OriginRoutes = .shared, edge: @escaping @Sendable () -> URL, probe: any HTTPClient,
                homeRetries: [Duration] = RouteRefresher.homeRetries,
                homeCheck: @escaping @Sendable (URL) async -> Bool) {
        self.routes = routes
        self.edge = edge
        self.probe = probe
        self.homeRetries = homeRetries
        self.homeCheck = homeCheck
    }

    /// Read the table and probe again, replacing a refresh under way: the network it probed may be gone.
    public func refresh() {
        start(onProbed: {})
    }

    /// `refresh`, returning once the first probe has finished (or the refresh was replaced), not after the
    /// `homeRetries` ladder: for a request that has to wait for the table.
    public func refreshAndWaitForProbe() async {
        let (probed, signal) = AsyncStream<Void>.makeStream()
        start(onProbed: { signal.finish() })
        for await _ in probed {}
    }

    private func start(onProbed: @escaping @Sendable () -> Void) {
        let routes = routes, edge = edge, probe = probe, homeRetries = homeRetries, homeCheck = homeCheck
        routes.distrustPlainWinners()
        let task = Task {
            await routes.refresh(edge: edge(), probe: probe, homeRetries: homeRetries, homeCheck: homeCheck,
                                 onProbed: onProbed)
        }
        state.withLock {
            $0.running?.cancel()
            $0.running = task
        }
    }

    /// A request to a chosen address failed: probe again, unless one did within `retryGap`.
    public func routeFailed() {
        let now = ContinuousClock.now
        let due = state.withLock { state in
            if let last = state.lastRetry, now - last < Self.retryGap { return false }
            state.lastRetry = now
            return true
        }
        if due { refresh() }
    }
}
