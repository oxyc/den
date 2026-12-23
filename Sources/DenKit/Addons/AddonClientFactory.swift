import Foundation

/// Builds every `AddonClient` one profile session uses: which transport each purpose goes over, and which purposes
/// carry the profile's content policy. Both apps build one per session and hand it to whatever talks to add-ons,
/// so the rule for which add-ons are sent the Kid policy is written once, here.
///
/// Only den-atlas can honour the policy, so only the purposes that ask atlas's index carry it: `index`,
/// `searchIndex`, `ranking`, and `catalog` for a dataset add-on. Every other purpose asks unrestricted.
public struct AddonClientFactory: Sendable {
    /// The transport each purpose goes over. Each defaults to the one given at init; an app sets the purposes it
    /// caches, throttles or paces apart.
    public struct Transports: Sendable {
        /// Manifest and `/health` reads (the registry).
        public var manifest: any HTTPClient
        /// Stream lists and the availability probe.
        public var streams: any HTTPClient
        public var subtitles: any HTTPClient
        public var trailers: any HTTPClient
        /// Catalog rows and their pages.
        public var catalog: any HTTPClient
        /// Catalog add-ons' own search, and atlas's search lanes.
        public var search: any HTTPClient
        public var airing: any HTTPClient
        /// The dataset add-on's descriptor.
        public var descriptor: any HTTPClient
        /// atlas's index queries.
        public var index: any HTTPClient
        public var embed: any HTTPClient
        /// The billboard's ranking.
        public var ranking: any HTTPClient
        /// Device-control calls, such as registering this TV as a wake target.
        public var control: any HTTPClient

        public init(_ http: any HTTPClient) {
            manifest = http
            streams = http
            subtitles = http
            trailers = http
            catalog = http
            search = http
            airing = http
            descriptor = http
            index = http
            embed = http
            ranking = http
            control = http
        }
    }

    public var transports: Transports
    /// The active profile's content policy, read per request by the clients that carry it. nil asks unrestricted.
    public var policy: AtlasPolicyScope?

    public init(_ transports: Transports, policy: AtlasPolicyScope? = nil) {
        self.transports = transports
        self.policy = policy
    }

    public init(http: any HTTPClient, policy: AtlasPolicyScope? = nil) {
        self.init(Transports(http), policy: policy)
    }

    public func manifest(_ manifestURL: URL) -> AddonClient {
        AddonClient(httpClient: transports.manifest, baseURL: manifestURL.deletingLastPathComponent())
    }

    /// A stream add-on, with Den's request extensions only when it is the validated combined Hearth install.
    public func streams(_ installation: AddonRegistry.StreamInstallation, interfaceLocale: String) -> AddonClient {
        AddonClient(httpClient: transports.streams, baseURL: installation.manifestURL.deletingLastPathComponent(),
                    hearthManifestURL: installation.isHearthAuthority ? installation.manifestURL : nil,
                    sourcePresentationLocale: interfaceLocale)
    }

    /// A stream add-on asked a stock request, for the availability probe.
    public func availability(_ manifestURL: URL) -> AddonClient {
        AddonClient(httpClient: transports.streams, baseURL: manifestURL.deletingLastPathComponent())
    }

    public func subtitles(_ manifestURL: URL) -> AddonClient {
        AddonClient(httpClient: transports.subtitles, baseURL: manifestURL.deletingLastPathComponent())
    }

    public func trailers(base: URL) -> AddonClient {
        AddonClient(httpClient: transports.trailers, baseURL: base)
    }

    /// One add-on's catalog rows. A dataset add-on's (atlas) carries the policy; any other add-on's is nil under a
    /// restricted policy, since it cannot establish that its titles are eligible, and unrestricted otherwise.
    public func catalog(_ manifest: AddonManifest, at manifestURL: URL) -> AddonClient? {
        let base = manifestURL.deletingLastPathComponent()
        if manifest.supports(.dataset) {
            return AddonClient(httpClient: transports.catalog, baseURL: base, policy: policy)
        }
        if policy?.current.failsClosed == true { return nil }
        return AddonClient(httpClient: transports.catalog, baseURL: base)
    }

    /// One add-on's catalog rows asked without the policy, whatever the add-on. The iPhone's service shelf reads
    /// through this, and asks nothing at all for a restricted profile; Apple TV's service rows go through
    /// `catalog(_:at:)`.
    public func unfilteredCatalog(_ manifestURL: URL) -> AddonClient {
        AddonClient(httpClient: transports.catalog, baseURL: manifestURL.deletingLastPathComponent())
    }

    /// A catalog add-on's own search.
    public func catalogSearch(_ manifestURL: URL) -> AddonClient {
        AddonClient(httpClient: transports.search, baseURL: manifestURL.deletingLastPathComponent())
    }

    /// atlas's index, for search's lanes.
    public func searchIndex(base: URL) -> AddonClient {
        AddonClient(httpClient: transports.search, baseURL: base, policy: policy)
    }

    public func airing(base: URL) -> AddonClient {
        AddonClient(httpClient: transports.airing, baseURL: base)
    }

    public func descriptor(base: URL) -> AddonClient {
        AddonClient(httpClient: transports.descriptor, baseURL: base)
    }

    /// atlas's index queries: rows, labels, similar titles, maturity.
    public func index(base: URL) -> AddonClient {
        AddonClient(httpClient: transports.index, baseURL: base, policy: policy)
    }

    public func embed(base: URL) -> AddonClient {
        AddonClient(httpClient: transports.embed, baseURL: base)
    }

    /// atlas's billboard ranking.
    public func ranking(base: URL) -> AddonClient {
        AddonClient(httpClient: transports.ranking, baseURL: base, policy: policy)
    }

    public func control(_ manifestURL: URL) -> AddonClient {
        AddonClient(httpClient: transports.control, baseURL: manifestURL.deletingLastPathComponent())
    }
}
