import DenKit
import Foundation

/// The den-edge base URL. The build's server (`DenServerConfiguration`, from the `DEN_EDGE_*` build settings) is
/// hidden from the UI (M5-05); a self-hoster can point Den at their own at first launch (`ServerSetupView`) or in
/// Advanced Settings instead (`DenServerChoice`). A build with
/// neither has no server: requests are addressed at `DenServerConfiguration.unconfiguredEdge`, which fails on the
/// device, and `isConfigured` lets the UI say so. Read by every den-edge call (pairing, companion link/inbox, TMDB
/// search).
///
/// Two addresses, two jobs. `baseURL` is the origin every den-edge REQUEST is built from;
/// `bootstrapURL` is the address the routes table is FETCHED from. They used to be one LAN address, which
/// tied routing to the table carrying a LAN entry: `RoutesTable.place` matches on the request's own origin,
/// so a request addressed at the LAN IP is routed only because the table lists that LAN IP. Away from home
/// that made library sync, pairing, the companion inbox and the update gate depend on den-edge publishing
/// its private addresses to the public internet.
///
/// Addressing requests at the public name inverts that: at home `OriginRoutes` rewrites them to whichever
/// LAN entry answered, away they go out as written, and neither needs a LAN entry in the table the device
/// happened to fetch. The LAN address stays as the bootstrap, where it is the thing being probed rather
/// than a routing dependency.
enum DenEdge {
    /// The user's custom server URL — only consulted when `customKey` is on.
    static let storageKey = DenServerChoice.urlKey
    /// Opt-in flag: use a self-hosted den-edge instead of the build's.
    static let customKey = DenServerChoice.customKey

    /// The household's den-edge, by every name the build knows it. A test run never reaches any of them
    /// (it would write test data into a real library): `TestRunEdgeGuard` swaps them for an address that never resolves.
    static var productionHosts: Set<String> { DenServerConfiguration.current.hosts }

    /// Whether there is a den-edge to talk to: a custom server, or one the build names.
    static func isConfigured(_ defaults: UserDefaults = .standard,
                             server: DenServerConfiguration = .current) -> Bool {
        customURL(defaults) != nil || server.isConfigured
    }

    /// The origin every den-edge request is built from: the user's custom server when they've opted in with a
    /// valid http(s) URL, else the build's API name. At home `OriginRoutes` rewrites requests to the LAN entry
    /// that answered, so this is where requests are ADDRESSED, not where they necessarily go. Never surfaced in
    /// the UI.
    static func baseURL(_ defaults: UserDefaults = .standard, server: DenServerConfiguration = .current,
                        testRun: Bool = AppEnvironment.current.isTestRun) -> URL {
        TestRunEdgeGuard.edge(customURL(defaults) ?? server.api ?? DenServerConfiguration.unconfiguredEdge,
                              productionHosts: server.hosts, testRun: testRun)
    }

    /// Where to fetch the routes table: the build's LAN bootstrap (the TV isn't on the tailnet), plain http,
    /// so it is believed only once the home check says this den-edge holds our library (den-spec routes-v1 §3).
    /// A custom server, or a build without a LAN address, is both roles at once: one address, nothing else
    /// to probe.
    static func bootstrapURL(_ defaults: UserDefaults = .standard, server: DenServerConfiguration = .current,
                             testRun: Bool = AppEnvironment.current.isTestRun) -> URL {
        let url = customURL(defaults) ?? server.lanBootstrap ?? server.api ?? DenServerConfiguration.unconfiguredEdge
        return TestRunEdgeGuard.edge(url, productionHosts: server.hosts, testRun: testRun)
    }

    /// Where a phone opens Den on the web to link: a custom server serves its own page, otherwise the build's
    /// public web name, so a scan works on any network. Nil when there is neither.
    static func companionBaseURL(_ defaults: UserDefaults = .standard,
                                 server: DenServerConfiguration = .current) -> URL? {
        customURL(defaults) ?? server.web
    }

    private static func customURL(_ defaults: UserDefaults) -> URL? {
        DenServerChoice(defaults: defaults).customURL
    }
}
