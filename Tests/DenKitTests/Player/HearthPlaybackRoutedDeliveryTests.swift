import Foundation
import Testing
@testable import DenKit

@Suite("Neutral Hearth playback routed delivery")
struct HearthPlaybackRoutedDeliveryTests {
    private let publicBase = URL(string: "https://d.den.example/den/config")!
    private static let lanStart = #"""
    {"allowedActions":["close","replace"],"availability":"ready",
    "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"/remux/s/sid1/sig1/master.m3u8"},
    "sessionId":"session-lan","tracks":{"audio":[],"selection":{
    "audio":{"active":null,"fallback":false,"requested":"automatic"},
    "subtitle":{"active":"sub-en","fallback":false,"requested":"sub-en"}},
    "subtitles":[{"delivery":{"expiresAt":1893456000000,"format":"vtt","kind":"sidecar",
    "url":"/remux/s/sid1/sig1/sub0.vtt"},"handle":"sub-en","label":"English","language":"en"},
    {"delivery":{"expiresAt":1893456000000,"format":"vtt","kind":"sidecar",
    "url":"/den/_sidecar/tok/0.vtt"},"handle":"sub-sv","label":"Swedish","language":"sv"}]},"v":1}
    """#
    private static let lanReplace = #"""
    {"allowedActions":["close"],"availability":"ready",
    "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"/remux/s/sid2/sig2/master.m3u8"},
    "sessionId":"session-lan","v":1}
    """#

    private func homeRoutes() async throws -> (OriginRoutes, () -> Void) {
        let suiteName = "HearthPlaybackRoutedDeliveryTests.\(UUID().uuidString)"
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

    @Test("relative delivery and sidecar URLs resolve against the routed LAN Hearth origin, not public baseURL")
    func routedLANResolvesRelativeDeliveryAndSidecars() async throws {
        let (routes, cleanup) = try await homeRoutes()
        defer { cleanup() }
        #expect(routes.reachesHome)

        let first = try #require(HearthPlaybackSource(
            baseURL: publicBase, contentRef: "content-opaque", sourceOptionID: "opt-one"
        ))
        let second = try #require(HearthPlaybackSource(
            baseURL: publicBase, contentRef: "content-opaque", sourceOptionID: "opt-two"
        ))
        let backend = MockHTTPClient()
            .on("http://192.168.1.10:8090/den/config/playback/capabilities",
                .json(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#))
            .on("http://192.168.1.10:8090/den/config/playback/sessions/session-lan/replace", .json(Self.lanReplace))
            .on("http://192.168.1.10:8090/den/config/playback/sessions", .json(Self.lanStart))
            .setFallback(.status(404))
        let controller = HearthPlaybackSessionController(
            http: RoutedHTTPClient(wrapping: backend, routes: routes),
            product: .appleTV, interfaceLocale: "en-US", delivery: .lan
        )

        let opened = try await controller.open(first, strategy: .explicit(sourceOptionID: first.sourceOptionID))
        guard case .delivery(let delivery) = opened else {
            Issue.record("expected LAN delivery")
            return
        }
        #expect(delivery.url.absoluteString == "http://192.168.1.10:8090/remux/s/sid1/sig1/master.m3u8")
        let sidecarURLs = (await controller.representation?.tracks?.subtitles ?? []).compactMap { track -> String? in
            if case .sidecar(let url, _, _)? = track.delivery { return url.absoluteString }
            return nil
        }
        #expect(sidecarURLs == [
            "http://192.168.1.10:8090/remux/s/sid1/sig1/sub0.vtt",
            "http://192.168.1.10:8090/den/_sidecar/tok/0.vtt",
        ])

        let replaced = try await controller.open(second, strategy: .explicit(sourceOptionID: second.sourceOptionID))
        guard case .delivery(let next) = replaced else {
            Issue.record("expected replaced LAN delivery")
            return
        }
        #expect(next.url.absoluteString == "http://192.168.1.10:8090/remux/s/sid2/sig2/master.m3u8")
    }

    @Test("remote absolute delivery stays intact while relative sidecars resolve against the public response origin")
    func remoteAbsoluteDeliveryAndRelativeSidecar() async throws {
        let publicSource = try #require(HearthPlaybackSource(
            baseURL: publicBase, contentRef: "content-opaque", sourceOptionID: "opt-one"
        ))
        let remoteBody = #"""
        {"allowedActions":["close"],"availability":"ready",
        "delivery":{"expiresAt":1893456000000,"kind":"remote",
        "url":"https://d-play.den.example/remux/s/sid1/sig1/master.m3u8"},
        "sessionId":"session-remote","tracks":{"audio":[],"selection":{
        "audio":{"active":null,"fallback":false,"requested":"automatic"},
        "subtitle":{"active":"sub-en","fallback":false,"requested":"sub-en"}},
        "subtitles":[{"delivery":{"expiresAt":1893456000000,"format":"vtt","kind":"sidecar",
        "url":"/den/_sidecar/tok/0.vtt"},"handle":"sub-en","label":"English","language":"en"}]},"v":1}
        """#
        let mock = MockHTTPClient()
            .on("/playback/capabilities", .json(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#))
            .on("/playback/sessions", .json(remoteBody))
        let client = HearthPlaybackClient(
            http: mock, baseURL: publicBase, product: .appleTV, interfaceLocale: "en-US"
        )
        let representation = try await client.start(
            source: publicSource, strategy: .explicit(sourceOptionID: publicSource.sourceOptionID), delivery: .remote
        )
        #expect(representation.delivery?.url.absoluteString == "https://d-play.den.example/remux/s/sid1/sig1/master.m3u8")
        if case .sidecar(let url, _, _)? = representation.tracks?.subtitles.first?.delivery {
            #expect(url.absoluteString == "https://d.den.example/den/_sidecar/tok/0.vtt")
        } else {
            Issue.record("expected public sidecar subtitle URL")
        }
    }
}
