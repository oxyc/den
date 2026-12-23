import Foundation
import Testing
@testable import DenKit

@Suite("AddonNetwork + RouteRefresher")
struct AddonNetworkTests {
    private static let lanEdge = URL(string: "http://192.168.1.10:8094")!
    private static let everyAddress = ["192.168.1.10:8080", "192.168.1.10:8090/den", "192.168.1.10:8093",
                                       "192.168.1.10:8094", "d-api.den.example", "d-scout.den.example", "d-play.den.example",
                                       "d-subs.den.example", "d.den.example/den"]

    private func freshRoutes() -> OriginRoutes {
        let routes = OriginRoutes(defaults: UserDefaults(suiteName: "den.test.addonNetwork.\(UUID().uuidString)")!)
        routes.configureAccess { ("id-1", "secret-1") }
        routes.update(table: RoutesTableTests.table)
        return routes
    }

    private func answeringEverything() -> MockHTTPClient {
        let probe = MockHTTPClient().setFallback(.failure(URLError(.cannotConnectToHost)))
        for host in Self.everyAddress { probe.on("\(host)/health", .json(#"{"status":"ok"}"#)) }
        probe.on("192.168.1.10:8094/routes", .json(RoutesTableTests.json))
        return probe
    }

    /// A probe that reports each URL it is asked for, so a test can wait for a request instead of sleeping.
    private struct SignalingProbe: HTTPClient {
        let seen: AsyncStream<URL>.Continuation
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            seen.yield(request.url!)
            throw URLError(.cannotConnectToHost)
        }
    }

    @Test("an addon answer that says max-age is fetched again: the add-on client has no cache under it")
    func test_streamIsNeverServedFromACache() async throws {
        let transport = MockHTTPClient().on("/stream/", .json(#"{"streams":[{"url":"https://debrid.test/dl/1"}]}"#)
            .with(headers: ["Cache-Control": "public, max-age=3600"]))
        let client = AddonNetwork.client(over: transport, routes: freshRoutes())
        let request = URLRequest(url: URL(string: "https://d-scout.den.example/\(UUID().uuidString)/stream/movie/tt1.json")!)
        _ = try await client.data(for: request)
        _ = try await client.data(for: request)
        #expect(transport.requestCount == 2, "an expiring debrid link must come from the add-on every time")
    }

    @Test("every client built by AddonNetwork shares one breaker pool")
    func test_breakersAreShared() async throws {
        let host = "breaker-\(UUID().uuidString.lowercased()).test"
        let url = URL(string: "https://\(host)/stream/movie/tt1.json")!
        let down = MockHTTPClient().setFallback(.failure(URLError(.cannotConnectToHost)))
        let first = AddonNetwork.client(over: down, routes: freshRoutes())
        for _ in 0..<3 { _ = try? await first.data(for: URLRequest(url: url)) }

        let healthy = MockHTTPClient()
        let second = AddonNetwork.client(over: healthy, routes: freshRoutes())
        await #expect(throws: HTTPClientError.circuitOpen) { try await second.data(for: URLRequest(url: url)) }
        #expect(healthy.requestCount == 0, "the second client was told the host is down by the first")
    }

    @Test("a refresh that left the LAN returns once its probe is done, not after the home retries")
    func test_waitForProbeDoesNotWaitForTheLadder() async {
        let routes = freshRoutes()
        let probe = answeringEverything()
        await routes.refresh(edge: Self.lanEdge, probe: probe) { _ in true }
        #expect(routes.winners["den"] == RoutesTableTests.lanHearth)

        let refresher = RouteRefresher(routes: routes, edge: { Self.lanEdge }, probe: probe,
                                       homeRetries: [.seconds(30)], homeCheck: { _ in false })
        let started = ContinuousClock.now
        await refresher.refreshAndWaitForProbe()
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(routes.winners["den"] == RoutesTable.Entry(url: "https://d.den.example/den"), "the public relay won")
    }

    @Test("a request that fails at a routed address makes the refresher probe the routes again",
          .timeLimit(.minutes(1)))
    func test_failedRouteTriggersARefresh() async {
        let routes = freshRoutes()
        await routes.refresh(edge: Self.lanEdge, probe: answeringEverything()) { _ in true }

        let (seen, signal) = AsyncStream<URL>.makeStream()
        let refresher = RouteRefresher(routes: routes, edge: { Self.lanEdge }, probe: SignalingProbe(seen: signal),
                                       homeRetries: [], homeCheck: { _ in false })
        let down = MockHTTPClient().setFallback(.failure(URLError(.cannotConnectToHost)))
        let transport = AddonNetwork.routedTransport(over: down, routes: routes, access: { nil },
                                                     whenARouteFails: { refresher.routeFailed() })
        // The LAN winner rewrites this request; it can't connect, so the route is reported failed.
        _ = try? await transport.data(for: URLRequest(url: URL(string: "https://d-scout.den.example/cfg/manifest.json")!))
        for await url in seen where url.path == "/routes" { break }
    }
}
