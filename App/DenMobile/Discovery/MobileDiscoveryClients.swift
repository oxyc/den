import CryptoKit
import DenKit
import DenLibraryClient
import Foundation
import Synchronization

/// One cache/throttle/resilience stack shared by anonymous and household-authenticated metadata clients.
/// Capabilities remain captured here; views receive only `TMDBClient`'s metadata API.
final class MobileDiscoveryClients: Sendable {
    static let metadataStartInterval: Duration? = nil
    private let http: any HTTPClient
    private let metadataBaseURL: URL
    /// den-edge's TMDB, or nil in a build with no server: TMDB requests then fail as a missing key, sending nothing.
    private let endpoint: URL?
    private let language = Mutex(InterfaceLanguage.english)
    /// The paired session's active-profile policy. Only the paired client carries it: local use has no profiles.
    private let discoveryPolicy: AtlasPolicyScope
    /// The profile's chosen region (nil = none, the device's stands in), read live by every client built here.
    private let watchRegion = Mutex<String?>(nil)

    init(transport: any HTTPClient, edgeURL: URL, discoveryPolicy: AtlasPolicyScope) {
        self.discoveryPolicy = discoveryPolicy
        // Every metadata request is addressed to den-edge, not TMDB itself. den-edge serves its own cache and
        // paces the occasional upstream miss, so spacing these starts on the phone only turns a poster fan-out
        // into a visible queue (50 cards at 40 ms each was a two-second floor even when every response was a
        // local cache hit). Keep the connection cap, but match Apple TV and let cached Den requests start at once.
        let throttled = ThrottledHTTPClient(
            wrapping: transport, maxConcurrent: AppleNetworkPolicy.denServiceConcurrentRequests,
            minInterval: Self.metadataStartInterval
        )
        // `transport` already owns the origin-authoritative cache and shared resilience/rate-limit state.
        // Keeping only the concurrency gate avoids retries or a second TTL overriding the origin's headers.
        http = throttled
        metadataBaseURL = edgeURL
        endpoint = edgeURL == DenServerConfiguration.unconfiguredEdge ? nil : edgeURL.appendingPathComponent("tmdb/3")
    }

    func anonymous() -> TMDBClient {
        let metadata = TitleMetadataCacheClient(httpClient: http, baseURL: metadataBaseURL)
        return TMDBClient.app(httpClient: http, apiKey: { "" },
                              watchRegion: { self.watchRegion.withLock { $0 } },
                              language: { self.language.withLock { $0 } }, edge: endpoint,
                              member: { nil }, metadataCache: metadata)
    }

    func paired(session: HouseholdSession) -> TMDBClient {
        let member = LibraryWire.Keys(libraryKey: SymmetricKey(data: session.libraryKey))
        let metadata = TitleMetadataCacheClient(
            httpClient: http, baseURL: metadataBaseURL, member: { member }
        )
        return TMDBClient.app(httpClient: http, apiKey: { "" },
                              watchRegion: { self.watchRegion.withLock { $0 } },
                              language: { self.language.withLock { $0 } },
                              edge: endpoint, member: { member }, metadataCache: metadata,
                              discoveryPolicy: discoveryPolicy)
    }

    func setInterfaceLanguage(_ value: InterfaceLanguage) {
        language.withLock { $0 = value }
    }

    func setWatchRegion(_ value: String?) {
        watchRegion.withLock { $0 = value }
    }

    var interfaceLanguage: InterfaceLanguage { language.withLock { $0 } }
    var currentWatchRegion: String? { watchRegion.withLock { $0 } }
}
