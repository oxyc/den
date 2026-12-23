import Foundation
import Synchronization
import Testing
@testable import DenKit

@Suite("AddonRegistry")
struct AddonRegistryTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("successful and failed manifests use their separate TTLs")
    func cacheTTLs() async throws {
        let clock = Mutex(start)
        let manifest = #"{"id":"org.test.stream","resources":["stream"]}"#
        let mock = MockHTTPClient().on("/manifest.json", .json(manifest))
        let registry = AddonRegistry(http: mock, now: { clock.withLock { $0 } })
        let url = URL(string: "https://stream.example/manifest.json")!

        #expect(await registry.manifest(for: url)?.id == "org.test.stream")
        #expect(await registry.manifest(for: url)?.id == "org.test.stream")
        #expect(mock.requestCount == 1)

        clock.withLock { $0.addTimeInterval(3_601) }
        #expect(await registry.manifest(for: url)?.id == "org.test.stream")
        #expect(mock.requestCount == 2)

        let failedMock = MockHTTPClient().on("/manifest.json", .status(503))
        let failed = AddonRegistry(http: failedMock, now: { clock.withLock { $0 } })
        #expect(await failed.manifest(for: url) == nil)
        #expect(await failed.manifest(for: url) == nil)
        #expect(failedMock.requestCount == 1)
        clock.withLock { $0.addTimeInterval(61) }
        #expect(await failed.manifest(for: url) == nil)
        #expect(failedMock.requestCount == 2)
    }

    @Test("capability filtering keeps input order and warms each manifest once")
    func capabilitiesAndWarm() async {
        let stream = URL(string: "https://stream.example/manifest.json")!
        let catalog = URL(string: "https://catalog.example/manifest.json")!
        let mock = MockHTTPClient()
            .on("stream.example", .json(#"{"id":"stream","resources":["stream"]}"#))
            .on("catalog.example", .json(#"{"id":"catalog","resources":["catalog"]}"#))
        let registry = AddonRegistry(http: mock)

        await registry.warm([catalog, stream])
        #expect(await registry.urls([catalog, stream], providing: "stream") == [stream])
        #expect(mock.requestCount == 2)
    }

    @Test("stream ticket authority requires the exact combined Hearth install")
    func streamTicketAuthority() async {
        let combined = URL(string: "https://home.example/den/cfg/manifest.json")!
        let shared = URL(string: "https://home.example/den/~abc12345/manifest.json")!
        let spoof = URL(string: "https://spoof.example/den/forged/manifest.json")!
        let ordinary = URL(string: "https://other.example/manifest.json")!
        let hearth = #"{"id":"com.den.hearth","resources":["stream"],"denInstallId":"installed"}"#
        let routes = OriginRoutes(defaults: UserDefaults(suiteName: #function)!)
        routes.update(table: RoutesTable(services: ["den": [.init(url: "https://home.example/den")]]))
        let mock = MockHTTPClient()
            .on("home.example", .json(hearth))
            .on("spoof.example", .json(hearth))
            .on("other.example", .json(#"{"id":"other","resources":["stream"]}"#))
        let installs = await AddonRegistry(http: mock, routes: routes)
            .streamInstallations([spoof, shared, combined, ordinary])
        #expect(installs.map(\.isHearthAuthority) == [false, false, true, false])
    }

    @Test("Hearth trailers use the unconfigured reel mount and refresh bypasses caches")
    func trailersAndRefresh() async {
        let hearth = URL(string: "https://home.example/config/manifest.json")!
        let other = URL(string: "https://trailers.example/install/manifest.json")!
        let mock = MockHTTPClient()
            .on("home.example", .json(
                #"{"id":"com.den.hearth","resources":["stream","subtitles","meta"]}"#
            ))
            .on("trailers.example", .json(#"{"id":"org.test.trailers","resources":["meta"]}"#))
        let registry = AddonRegistry(http: mock)

        #expect(await registry.trailerBaseURLs([other, hearth, hearth]) == [
            URL(string: "https://trailers.example/install/")!,
            URL(string: "https://home.example/reel")!,
        ])
        _ = await registry.refresh(hearth)
        #expect(mock.lastRequest?.cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test("den-atlas serves meta but is never a trailer source; Hearth still is")
    func atlasIsNotATrailerSource() async {
        let atlas = URL(string: "https://atlas.example/manifest.json")!
        let hearth = URL(string: "https://home.example/config/manifest.json")!
        let mock = MockHTTPClient()
            .on("atlas.example", .json(
                #"{"id":"com.den.atlas","resources":["dataset","catalog","meta"],"idPrefixes":["tt","tmdb:"]}"#
            ))
            .on("home.example", .json(
                #"{"id":"com.den.hearth","resources":["stream","subtitles","meta"]}"#
            ))
        let registry = AddonRegistry(http: mock)

        #expect(await registry.manifest(for: atlas)?.provides("meta") == true)
        #expect(await registry.trailerBaseURLs([atlas, hearth]) == [URL(string: "https://home.example/reel")!])
    }

    private static let hearthCapabilities =
        #"["playbackSessions","readResources","jobs","activity","trailers","wakeController","segmentScan"]"#

    /// capabilities-v1 §5/§6: the lists atlas and Hearth emit lead to the decisions their ids led to, so a new server
    /// and a new client behave as an old pair did.
    @Test("emitted capability lists decide trailers and stream authority exactly as the ids did")
    func capabilityListsMatchTheIDs() async {
        let atlas = URL(string: "https://atlas.example/manifest.json")!
        let combined = URL(string: "https://home.example/den/cfg/manifest.json")!
        let spoof = URL(string: "https://spoof.example/den/forged/manifest.json")!
        let other = URL(string: "https://trailers.example/install/manifest.json")!
        let routes = OriginRoutes(defaults: UserDefaults(suiteName: #function)!)
        routes.update(table: RoutesTable(services: ["den": [.init(url: "https://home.example/den")]]))
        func registry(declaring: Bool) -> AddonRegistry {
            let atlasCaps = declaring ? #","denCapabilities":["dataset"]"# : ""
            let hearthCaps = declaring ? #","denCapabilities":\#(Self.hearthCapabilities)"# : ""
            let hearth = #"{"id":"com.den.hearth","resources":["stream","meta"],"denInstallId":"i"\#(hearthCaps)}"#
            let atlasManifest = #"{"id":"com.den.atlas","resources":["dataset","catalog","meta"]\#(atlasCaps)}"#
            let mock = MockHTTPClient()
                .on("atlas.example", .json(atlasManifest))
                .on("home.example", .json(hearth))
                .on("spoof.example", .json(hearth))
                .on("trailers.example", .json(#"{"id":"org.test.trailers","resources":["meta","stream"]}"#))
            return AddonRegistry(http: mock, routes: routes)
        }
        let byID = registry(declaring: false), declared = registry(declaring: true)
        let urls = [atlas, combined, spoof, other]
        #expect(await declared.trailerBaseURLs(urls) == byID.trailerBaseURLs(urls))
        #expect(await declared.trailerBaseURLs(urls) == [
            URL(string: "https://home.example/reel")!, URL(string: "https://spoof.example/reel")!,
            URL(string: "https://trailers.example/install/")!,
        ])
        #expect(await declared.streamInstallations(urls).map(\.isHearthAuthority)
                == byID.streamInstallations(urls).map(\.isHearthAuthority))
        #expect(await declared.streamInstallations(urls).map(\.isHearthAuthority) == [true, false, false])
    }

    @Test("a declared list decides alone: Hearth without trailers or playbackSessions loses only those")
    func declaredListDecidesAlone() async {
        let combined = URL(string: "https://home.example/den/cfg/manifest.json")!
        let routes = OriginRoutes(defaults: UserDefaults(suiteName: #function)!)
        routes.update(table: RoutesTable(services: ["den": [.init(url: "https://home.example/den")]]))
        let mock = MockHTTPClient().on("home.example", .json(
            #"{"id":"com.den.hearth","resources":["stream","meta"],"denInstallId":"i","denCapabilities":["jobs"]}"#))
        let registry = AddonRegistry(http: mock, routes: routes)
        #expect(await registry.trailerBaseURLs([combined]).isEmpty)
        #expect(await registry.streamInstallations([combined]).map(\.isHearthAuthority) == [false])
    }
}
