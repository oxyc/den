import Foundation
import Testing
@testable import DenKit

@Suite("HearthReadClient routed URL resolution")
struct HearthReadRoutedURLTests {
    private static let publicBase = URL(string: "https://d.den.example/den/config")!
    private static let authority = "addon:11111111111111111111111111111111"
    private static let contentID = AddonContentIdentity(namespace: authority, type: "series", id: "tracker")
    private static let videoID = AddonVideoIdentity(content: contentID, id: "tracker:1:1")

    private static let catalogJSON = #"""
    {"items":[{"identity":{"namespace":"addon:11111111111111111111111111111111","type":"series","id":"tracker"},
    "name":"Tracker","artwork":{"poster":"/den/art/poster.jpg","background":"https://cdn.example/bg.jpg"}}]}
    """#
    private static let metadataJSON = #"""
    {"identity":{"namespace":"addon:11111111111111111111111111111111","type":"series","id":"tracker"},
    "name":"Tracker","artwork":{"poster":"/den/art/poster.jpg","logo":"/den/art/logo.png"},
    "videos":[{"identity":{"content":{"namespace":"addon:11111111111111111111111111111111",
    "type":"series","id":"tracker"},"id":"tracker:1:1"},"title":"Pilot","thumbnail":"/den/art/ep1.jpg",
    "sources":[{"sourceOptionId":"opt-1","readiness":"ready",
    "subtitles":[{"id":"s1","language":"en","delivery":{"url":"/den/_sidecar/meta/0.vtt"}}]}]}]}
    """#
    private static let sourcesJSON = #"""
    {"sources":[{"sourceOptionId":"opt-1","readiness":"ready",
    "subtitles":[{"id":"s1","language":"en","delivery":{"url":"/den/_sidecar/src/0.vtt"}}]}],
    "contentRef":"cref-tracker"}
    """#
    private static let subtitlesJSON = #"""
    {"tracks":[{"id":"s1","language":"en","delivery":{"url":"/den/_sidecar/sub/0.vtt"}},
    {"id":"s2","language":"sv","delivery":{"url":"https://subs.example/sv.vtt"}}]}
    """#

    private func homeRoutes() async throws -> (OriginRoutes, () -> Void) {
        let suiteName = "HearthReadRoutedURLTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let routesJSON = #"""
        {"v":1,"addons":{
            "den":[{"url":"http://192.168.1.10:8090/den"},{"url":"https://d.den.example/den"}],
            "edge":[{"url":"http://192.168.1.10:8094"},{"url":"https://d-api.den.example"}]
        }}
        """#
        let probe = MockHTTPClient()
            .on("http://192.168.1.10:8094/routes", .json(routesJSON))
            .on("http://192.168.1.10:8090/den/health", .json(#"{"status":"ok"}"#))
            .on("http://192.168.1.10:8094/health", .json(#"{"status":"ok"}"#))
            .setFallback(.status(404))
        let routes = OriginRoutes(defaults: defaults)
        await routes.refresh(edge: try #require(URL(string: "http://192.168.1.10:8094")),
                             probe: probe) { _ in true }
        return (routes, { defaults.removePersistentDomain(forName: suiteName) })
    }

    @Test("relative artwork, thumbnails, and subtitle URLs resolve against the routed LAN Hearth origin")
    func routedLANResolvesRelativeReadURLs() async throws {
        let (routes, cleanup) = try await homeRoutes()
        defer { cleanup() }
        #expect(routes.reachesHome)

        let backend = MockHTTPClient()
            .on("http://192.168.1.10:8090/den/config/read/catalog", .json(Self.catalogJSON))
            .on("http://192.168.1.10:8090/den/config/read/metadata", .json(Self.metadataJSON))
            .on("http://192.168.1.10:8090/den/config/read/sources", .json(Self.sourcesJSON))
            .on("http://192.168.1.10:8090/den/config/read/subtitles", .json(Self.subtitlesJSON))
            .setFallback(.status(404))
        let context = HearthReadProjectionContext(
            interfaceLocale: "en-US", profileID: "owner",
            contentPolicy: .init(maximumAge: nil, unknownRatings: .allow, revision: "r1")
        )
        let client = HearthReadClient(
            http: RoutedHTTPClient(wrapping: backend, routes: routes),
            baseURL: Self.publicBase, product: .appleTV, context: context
        )
        let catalog = HearthReadCatalog(type: "series", catalogID: "featured", name: "Featured")

        let items = try await client.catalog(authority: Self.authority, catalog: catalog)
        #expect(items.first?.artwork.poster?.absoluteString == "http://192.168.1.10:8090/den/art/poster.jpg")
        #expect(items.first?.artwork.background?.absoluteString == "https://cdn.example/bg.jpg")

        let meta = try await client.metadata(identity: Self.contentID)
        #expect(meta.artwork.logo?.absoluteString == "http://192.168.1.10:8090/den/art/logo.png")
        #expect(meta.videos.first?.thumbnail?.absoluteString == "http://192.168.1.10:8090/den/art/ep1.jpg")
        #expect(
            meta.videos.first?.sources?.first?.subtitles.first?.deliveryURL?.absoluteString
                == "http://192.168.1.10:8090/den/_sidecar/meta/0.vtt"
        )

        let answer = try await client.sources(video: Self.videoID)
        #expect(
            answer.sources.first?.subtitles.first?.deliveryURL?.absoluteString
                == "http://192.168.1.10:8090/den/_sidecar/src/0.vtt"
        )

        let subs = try await client.subtitles(video: Self.videoID)
        #expect(subs.map { $0.deliveryURL?.absoluteString } == [
            "http://192.168.1.10:8090/den/_sidecar/sub/0.vtt",
            "https://subs.example/sv.vtt",
        ])
    }
}
