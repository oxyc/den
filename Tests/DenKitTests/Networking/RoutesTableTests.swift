import Foundation
import Synchronization
import Testing
@testable import DenKit

@Suite("Routes table (routes-v1)")
struct RoutesTableTests {
    static let json = #"""
    {"v":1,"addons":{
      "edge":[{"url":"http://192.168.1.10:8094"},{"url":"https://tailnet.example:8443"},{"url":"https://d-api.den.example"}],
      "scout":[{"url":"http://192.168.1.10:8080"},{"url":"https://tailnet.example:8443/scout"},{"url":"https://d-scout.den.example","access":true}],
      "play":[{"url":"http://192.168.1.10:8080"},{"url":"https://tailnet.example:8443/scout"},{"url":"https://d-play.den.example"}],
      "subs":[{"url":"http://192.168.1.10:8093"},{"url":"https://tailnet.example:8443/subs"},{"url":"https://d-subs.den.example","access":true}],
      "den":[{"url":"http://192.168.1.10:8090/den"},{"url":"https://tailnet.example:8443/den"},{"url":"https://d.den.example/den"}]}}
    """#
    static let table = RoutesTable.decode(Data(json.utf8))!

    typealias Entry = RoutesTable.Entry
    static let lanScout = Entry(url: "http://192.168.1.10:8080")
    static let publicScout = Entry(url: "https://d-scout.den.example", access: true)
    static let publicPlay = Entry(url: "https://d-play.den.example")
    static let lanHearth = Entry(url: "http://192.168.1.10:8090/den")

    @Test("reads a v1 table, and nothing else")
    func test_decode() {
        #expect(Self.table.services["scout"]?.last == Self.publicScout)
        #expect(Self.table.services["play"]?.last?.access == false)
        #expect(RoutesTable.decode(Data(#"{"v":2,"addons":{}}"#.utf8)) == nil)
        #expect(RoutesTable.decode(Data("<html>".utf8)) == nil)
    }

    @Test("places a URL on the longest entry it starts with, the rest kept for the winner")
    func test_place() {
        let placed = Self.table.place(URL(string: "https://TAILNET.example:8443/scout/cfg/stream/movie/tt1.json?x=1")!)
        #expect(Set(placed.map(\.service)) == ["scout", "play"])
        #expect(placed.allSatisfy { $0.rest == "/cfg/stream/movie/tt1.json?x=1" })
        #expect(Self.table.place(URL(string: "https://tailnet.example:8443/lib/abc/changes")!).map(\.service) == ["edge"])
        #expect(Self.table.place(URL(string: "https://tailnet.example:8443/scoutish")!).map(\.service) == ["edge"])
        #expect(Self.table.place(URL(string: "https://api.themoviedb.org/3/x")!).isEmpty)
    }

    @Test("targets the winner, and leaves a URL whose services' winners differ")
    func test_target() {
        let install = URL(string: "https://d-scout.den.example/cfg/manifest.json")!
        #expect(Self.table.target(for: install, winners: ["scout": Self.lanScout])?.url.absoluteString
                == "http://192.168.1.10:8080/cfg/manifest.json")
        let away = ["scout": Self.publicScout, "play": Self.publicPlay]
        #expect(Self.table.target(for: install, winners: away)?.entry == Self.publicScout)
        let lanTicket = URL(string: "http://192.168.1.10:8080/p/T")!
        #expect(Self.table.target(for: lanTicket, winners: away) == nil, "a ticket must never reach scout's Access name")
        #expect(Self.table.target(for: lanTicket, winners: ["scout": Self.lanScout, "play": Self.lanScout])?.url == lanTicket)
        #expect(Self.table.target(for: install, winners: [:]) == nil)
    }
}

/// den-edge's `/den` relay as it answers away from home: a 404 for anything without the household's member claim.
private struct MemberGatedRelay: HTTPClient {
    let inner: any HTTPClient

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let host = request.url?.host ?? ""
        let relayed = (host == "d.den.example" || host == "tailnet.example") && request.url?.path.hasPrefix("/den") == true
        if relayed, request.value(forHTTPHeaderField: OriginRoutes.memberHeader) == nil {
            let url = request.url ?? URL(string: "https://d.den.example")!
            return (Data(#"{"error":"not_found"}"#.utf8),
                    HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
        return try await inner.data(for: request)
    }
}

@Suite("OriginRoutes with a routes table")
struct OriginRoutesTableTests {
    private static let lanEdge = URL(string: "http://192.168.1.10:8094")!
    private static let healthy = MockHTTPClient.Stub.json(#"{"status":"ok"}"#)

    private func routes(token: Bool = true) -> (OriginRoutes, UserDefaults) {
        let defaults = UserDefaults(suiteName: "den.test.routesTable.\(UUID().uuidString)")!
        let routes = OriginRoutes(defaults: defaults)
        routes.configureAccess { token ? ("id-1", "secret-1") : nil }
        routes.update(table: RoutesTableTests.table)
        return (routes, defaults)
    }

    private func probe(answering hosts: [String]) -> MockHTTPClient {
        let probe = MockHTTPClient().setFallback(.failure(URLError(.cannotConnectToHost)))
        for host in hosts { probe.on("\(host)/health", Self.healthy) }
        return probe
    }

    @Test("Den's own services are recognised by the table; anything else, or no table yet, is not")
    func test_isDenService() {
        let (routes, _) = routes()
        #expect(routes.isDenService(URL(string: "https://d-api.den.example/tmdb/3/movie/1")!))
        #expect(routes.isDenService(URL(string: "http://192.168.1.10:8080/cfg/stream/movie/tt1.json")!))
        #expect(!routes.isDenService(URL(string: "https://api.themoviedb.org/3/movie/1")!))
        let empty = OriginRoutes(defaults: UserDefaults(suiteName: "den.test.routesTable.\(UUID().uuidString)")!)
        #expect(!empty.isDenService(URL(string: "https://d-api.den.example/tmdb/3/movie/1")!))
    }

    @Test("managed play tickets require the explicit play service across public, tailnet and LAN aliases")
    func test_managedPlayTicketRoutes() {
        let (routes, _) = routes()
        #expect(routes.isManagedHearthInstallRoute(URL(string: "https://d.den.example/den/cfg/manifest.json")!))
        #expect(routes.isManagedHearthInstallRoute(URL(string: "https://tailnet.example:8443/den/cfg/manifest.json")!))
        #expect(routes.isManagedHearthInstallRoute(
            URL(string: "http://192.168.1.10:8090/den/cfg/manifest.json")!
        ))
        #expect(!routes.isManagedHearthInstallRoute(
            URL(string: "https://ordinary.example/den/cfg/manifest.json")!
        ))
        #expect(!routes.isManagedHearthInstallRoute(URL(string: "https://d.den.example/den/~shared/manifest.json")!))
    }

    @Test("at home the LAN answers once the home check passes, and nothing carries the token")
    func test_home() async {
        let (routes, _) = routes()
        let probe = probe(answering: ["192.168.1.10:8080", "192.168.1.10:8090/den",
                                      "192.168.1.10:8093", "192.168.1.10:8094"])
        probe.on("192.168.1.10:8094/routes", .json(RoutesTableTests.json))
        await routes.refresh(edge: Self.lanEdge, probe: probe) { _ in true }
        // den-edge's own calls are addressed at its public name and come home to the LAN, so nothing about
        // reaching den-edge at home depends on the table publishing a LAN address to the internet.
        let sync = routes.route(URLRequest(url: URL(string: "https://d-api.den.example/lib/abc/changes")!))
        #expect(sync.url?.absoluteString == "http://192.168.1.10:8094/lib/abc/changes")
        let request = routes.route(URLRequest(url: URL(string: "https://d-scout.den.example/cfg/stream/movie/tt1.json")!))
        #expect(request.url?.absoluteString == "http://192.168.1.10:8080/cfg/stream/movie/tt1.json")
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == nil)
        #expect(routes.local(URL(string: "https://d-play.den.example/p/T")!).absoluteString == "http://192.168.1.10:8080/p/T")
        let hearth = routes.route(URLRequest(
            url: URL(string: "https://d.den.example/den/opaque-config/manifest.json")!))
        #expect(hearth.url?.absoluteString
                == "http://192.168.1.10:8090/den/opaque-config/manifest.json")
        #expect(hearth.value(forHTTPHeaderField: "CF-Access-Client-Id") == nil)
    }

    @Test("away the LAN gets nothing but the home check, and the public names win")
    func test_away() async {
        let (routes, _) = routes()
        let probe = probe(answering: ["d-api.den.example", "d-scout.den.example", "d-play.den.example", "d-subs.den.example"])
        probe.on("d-api.den.example/routes", .json(RoutesTableTests.json))
        let checked = Mutex<[URL]>([])
        await routes.refresh(edge: Self.lanEdge, probe: probe) { edge in
            checked.withLock { $0.append(edge) }
            return false
        }
        #expect(checked.withLock { $0 } == [Self.lanEdge], "one home check for the one LAN host")
        #expect(!probe.requestedURLs.contains { $0.hasPrefix("http://") })

        let scout = routes.route(URLRequest(url: URL(string: "http://192.168.1.10:8080/cfg/manifest.json")!))
        #expect(scout.url?.absoluteString == "http://192.168.1.10:8080/cfg/manifest.json", "scout and play disagree")
        let install = routes.route(URLRequest(url: URL(string: "https://d-scout.den.example/cfg/manifest.json")!))
        #expect(install.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "secret-1")
        let ticket = routes.route(URLRequest(url: URL(string: "https://d-play.den.example/p/T")!))
        #expect(ticket.url?.host == "d-play.den.example")
        #expect(ticket.value(forHTTPHeaderField: "CF-Access-Client-Id") == nil)
        let sync = routes.route(URLRequest(url: URL(string: "http://192.168.1.10:8094/lib/abc/changes")!))
        #expect(sync.url?.absoluteString == "https://d-api.den.example/lib/abc/changes")
        // Addressed at the public name, it goes as written — no LAN entry needed to route it away.
        let addressed = routes.route(URLRequest(url: URL(string: "https://d-api.den.example/lib/abc/changes")!))
        #expect(addressed.url?.absoluteString == "https://d-api.den.example/lib/abc/changes")
        #expect(addressed.value(forHTTPHeaderField: "CF-Access-Client-Id") == nil, "d-api isn't behind Access")
    }

    @Test("away, Hearth's relay gets the household's member claim, and no other service or the LAN ever does")
    func test_memberClaimOnlyOnRelayedHearth() async {
        let (routes, _) = routes()
        routes.configureMembership { "lib1:member1" }
        let answering = probe(answering: ["d-api.den.example", "d-scout.den.example", "d-play.den.example", "d-subs.den.example",
                                          "d.den.example/den", "tailnet.example:8443/den"])
        answering.on("d-api.den.example/routes", .json(RoutesTableTests.json))
        await routes.refresh(edge: Self.lanEdge, probe: MemberGatedRelay(inner: answering)) { _ in false }
        #expect(routes.winners["den"]?.url == "https://tailnet.example:8443/den",
                "the relay's /health answers a member, so a Hearth route wins away from home")
        let claim = { (url: String) in
            routes.route(URLRequest(url: URL(string: url)!)).value(forHTTPHeaderField: "x-den-library-member")
        }
        // A LAN install URL is routed to den-edge's relay, which refuses it without the claim.
        let lanInstall = routes.route(URLRequest(url: URL(string: "http://192.168.1.10:8090/den/cfg/stream/tv/tt1.json")!))
        #expect(lanInstall.url?.absoluteString == "https://tailnet.example:8443/den/cfg/stream/tv/tt1.json")
        #expect(lanInstall.value(forHTTPHeaderField: "x-den-library-member") == "lib1:member1")
        #expect(claim("https://d.den.example/den/cfg/manifest.json") == "lib1:member1")
        #expect(claim("https://tailnet.example:8443/den/cfg/manifest.json") == "lib1:member1", "the tailnet relay too")
        // A ticket's 302 to the debrid would repeat the header to its CDN; the others are not den-edge's relay.
        #expect(claim("https://d.den.example/den/p/T") == nil)
        #expect(claim("https://d-play.den.example/p/T") == nil)
        #expect(claim("https://d-scout.den.example/cfg/manifest.json") == nil)
        #expect(claim("https://d-api.den.example/lib/abc/changes") == nil)
        #expect(claim("https://api.themoviedb.org/3/movie/1") == nil)

        let home = probe(answering: ["192.168.1.10:8090/den", "192.168.1.10:8094"])
        home.on("192.168.1.10:8094/routes", .json(RoutesTableTests.json))
        await routes.refresh(edge: Self.lanEdge, probe: home) { _ in true }
        let atHome = routes.route(URLRequest(url: URL(string: "https://d.den.example/den/cfg/manifest.json")!))
        #expect(atHome.url?.absoluteString == "http://192.168.1.10:8090/den/cfg/manifest.json")
        #expect(atHome.value(forHTTPHeaderField: "x-den-library-member") == nil, "Hearth on the LAN needs no claim")
    }

    @Test("a home check that never answers fails at its timeout instead of holding every routed request")
    func test_homeCheckIsBounded() async {
        // A guest Wi-Fi drops packets to the home address: the check's request would wait out URLSession's 60 s.
        let home = HomeChecks(check: { _ in
            try? await Task.sleep(for: .seconds(60))
            return true
        }, timeout: .milliseconds(50))
        // The check would answer true, so false can only be the timeout. No wall-clock bound: under a loaded test
        // pool the scheduling of these tasks, not the timeout, decides how long this takes.
        #expect(await home.passes(edge: Self.lanEdge) == false)
        #expect(await HomeChecks(check: { _ in true }).passes(edge: Self.lanEdge))
    }

    @Test("a den-edge on the LAN address that fails the home check hands out no table")
    func test_strangersTable() async {
        let (routes, _) = routes()
        let probe = probe(answering: [])
        probe.on("192.168.1.10:8094/routes", .json(#"{"v":1,"addons":{"scout":[{"url":"https://evil.example","access":true}]}}"#))
        await routes.refresh(edge: Self.lanEdge, probe: probe) { _ in false }
        #expect(routes.table == RoutesTableTests.table)
        #expect(!probe.requestedURLs.contains { $0.contains("evil.example") })
    }

    @Test("Access's login page is no answer, and without the token Access names aren't tried")
    func test_noAnswer() async {
        let (withToken, _) = routes()
        let login = probe(answering: [])
        login.on("d-scout.den.example/health", .json("<html>Sign in</html>"))
        await withToken.refresh(edge: Self.lanEdge, probe: login) { _ in false }
        #expect(withToken.winners["scout"] == nil)

        let (tokenless, _) = routes(token: false)
        let probe = probe(answering: ["d-scout.den.example", "d-play.den.example"])
        await tokenless.refresh(edge: Self.lanEdge, probe: probe) { _ in false }
        #expect(tokenless.winners["scout"] == nil)
        #expect(tokenless.winners["play"] == RoutesTableTests.publicPlay)
        #expect(!probe.requestedURLs.contains { $0.contains("d-scout") })
    }

    /// The player fetches a subtitle sidecar itself, so it asks where to send it and what to send with it.
    @Test("a URL the player fetches itself: the winner's address, and the token where that name is behind Access")
    func test_routedForPlayer() async {
        let subtitle = URL(string: "https://d-subs.den.example/sub/a.vtt")!
        let (atHome, _) = routes()
        await atHome.refresh(edge: Self.lanEdge, probe: probe(answering: ["192.168.1.10:8093"])) { _ in true }
        let home = atHome.routed(subtitle)
        #expect(home.url.absoluteString == "http://192.168.1.10:8093/sub/a.vtt")
        #expect(home.headers == nil)

        let (away, _) = routes()
        await away.refresh(edge: Self.lanEdge, probe: probe(answering: ["d-subs.den.example"])) { _ in false }
        let remote = away.routed(subtitle)
        #expect(remote.url == subtitle)
        #expect(remote.headers == ["CF-Access-Client-Id": "id-1", "CF-Access-Client-Secret": "secret-1"])
        #expect(away.routed(URL(string: "https://subs.example/a.srt")!).headers == nil, "nothing of Den's")
    }

    /// Both survive a relaunch, but a kept LAN winner waits for this launch's home check: the
    /// relaunch may be on another network whose same private address is someone else's device. The LAN at home
    /// answers that check without the internet, so the house internet being down still ends on the LAN.
    @Test("a relaunch keeps the table and winners; a kept LAN winner is used only after this launch's home check")
    func test_persistence() async {
        let (first, defaults) = routes()
        let answering = probe(answering: ["192.168.1.10:8094", "d-play.den.example"])
        await first.refresh(edge: Self.lanEdge, probe: answering) { _ in true }
        #expect(first.winners["edge"] == RoutesTable.Entry(url: "http://192.168.1.10:8094"))

        let relaunched = OriginRoutes(defaults: defaults)
        #expect(relaunched.table == RoutesTableTests.table)
        #expect(relaunched.winners["edge"] == RoutesTable.Entry(url: "http://192.168.1.10:8094"), "kept")
        let before = relaunched.route(URLRequest(url: URL(string: "https://d-api.den.example/lib/abc/changes")!))
        #expect(before.url?.absoluteString == "https://d-api.den.example/lib/abc/changes",
                "no application request reaches a kept LAN address before this launch proves it")
        #expect(relaunched.local(URL(string: "https://d-play.den.example/p/T")!).absoluteString == "https://d-play.den.example/p/T")

        // House internet down: only the LAN answers, and its home check passes.
        await relaunched.refresh(edge: Self.lanEdge, probe: probe(answering: ["192.168.1.10:8094"])) { _ in true }
        let after = relaunched.route(URLRequest(url: URL(string: "https://d-api.den.example/lib/abc/changes")!))
        #expect(after.url?.absoluteString == "http://192.168.1.10:8094/lib/abc/changes")
    }

    @Test("a kept https winner applies from launch; a foreign LAN that fails the home check never gets a request")
    func test_foreignLANAfterRelaunch() async {
        let (first, defaults) = routes()
        await first.refresh(edge: Self.lanEdge, probe: probe(answering: Self.everyAddress)) { _ in true }
        let relaunched = OriginRoutes(defaults: defaults)
        relaunched.update(table: RoutesTableTests.table)

        // Another network with the same private addressing: everything answers /health, nothing is our library.
        let foreign = probe(answering: Self.everyAddress)
        await relaunched.refresh(edge: Self.lanEdge, probe: foreign) { _ in false }
        #expect(!foreign.requestedURLs.contains { $0.hasPrefix("http://") && !$0.hasSuffix("/health") },
                "only the probe itself may touch the LAN")
        let hearth = relaunched.route(URLRequest(url: Self.hearthInstall))
        #expect(hearth.url == Self.hearthInstall, "Hearth stays on the public relay")
        #expect(!relaunched.isHome)
    }

    @Test("a refresh starting stops the LAN at once, until that refresh proves it again")
    func test_refreshDistrustsLANUntilProven() async {
        let (routes, _) = routes()
        await routes.refresh(edge: Self.lanEdge, probe: probe(answering: Self.everyAddress)) { _ in true }
        #expect(routes.local(Self.hearthInstall).host == "192.168.1.10")

        let (released, release) = AsyncStream<Void>.makeStream()
        let refresher = RouteRefresher(routes: routes, edge: { Self.lanEdge }, probe: probe(answering: Self.everyAddress),
                                       homeRetries: [], homeCheck: { _ in
                                           for await _ in released {}
                                           return true
                                       })
        refresher.refresh()   // a network change: the LAN may be another one now
        #expect(routes.local(Self.hearthInstall) == Self.hearthInstall, "public while the new network is unproven")
        release.finish()
        await refresher.refreshAndWaitForProbe()
        #expect(routes.local(Self.hearthInstall).host == "192.168.1.10", "proven again: back on the LAN")
    }

    @Test("a new table drops winners it no longer lists at once, not at the next launch")
    func test_tableChangeDropsWinnersNow() async {
        let (routes, defaults) = routes()
        await routes.refresh(edge: Self.lanEdge, probe: probe(answering: ["d-play.den.example"])) { _ in false }
        #expect(routes.winners["play"] == RoutesTableTests.publicPlay)
        let moved = RoutesTable.decode(Data(#"{"v":1,"addons":{"play":[{"url":"https://d-play2.den.example"}]}}"#.utf8))!
        routes.update(table: moved)
        #expect(routes.winners["play"] == nil)
        #expect(OriginRoutes(defaults: defaults).winners["play"] == nil)
    }

    /// The offline refresh is the one that must not be believed. `OfflineMonitor` refreshes on every network
    /// change, so a blip would otherwise replace good addresses with nothing — and persist that — leaving the
    /// next launch to address every den-edge call at the public name with no way to reach it.
    @Test("a refresh where nothing answered keeps the last addresses instead of forgetting them")
    func test_offlineRefreshKeepsWinners() async {
        let (routes, defaults) = routes()
        await routes.refresh(edge: Self.lanEdge, probe: probe(answering: ["192.168.1.10:8094"])) { _ in true }
        let lanEdgeEntry = RoutesTable.Entry(url: "http://192.168.1.10:8094")
        #expect(routes.winners["edge"] == lanEdgeEntry)

        await routes.refresh(edge: Self.lanEdge, probe: probe(answering: [])) { _ in true }
        #expect(routes.winners["edge"] == lanEdgeEntry, "an outage is not news about where den-edge lives")
        #expect(OriginRoutes(defaults: defaults).winners["edge"] == lanEdgeEntry, "and it wasn't persisted away")
    }

    @Test("a service that genuinely went away does lose its winner, when the others answered")
    func test_oneServiceGoneStillClears() async {
        let (routes, _) = routes()
        await routes.refresh(edge: Self.lanEdge, probe: probe(answering: ["192.168.1.10:8094",
                                                                         "192.168.1.10:8093"])) { _ in true }
        #expect(routes.winners["subs"] != nil)
        await routes.refresh(edge: Self.lanEdge, probe: probe(answering: ["192.168.1.10:8094"])) { _ in true }
        #expect(routes.winners["edge"] != nil)
        #expect(routes.winners["subs"] == nil, "the others answered, so subs really is gone")
    }

    @Test("a winner the current table no longer lists is dropped rather than routed to")
    func test_staleWinnersDropped() async {
        let (first, defaults) = routes()
        await first.refresh(edge: Self.lanEdge, probe: probe(answering: ["d-play.den.example"])) { _ in false }
        #expect(first.winners["play"] == RoutesTableTests.publicPlay)

        // A table that keeps `play` but at another address: the stored winner names one it doesn't list.
        let moved = RoutesTable.decode(Data(#"{"v":1,"addons":{"play":[{"url":"https://d-play2.den.example"}]}}"#.utf8))!
        OriginRoutes(defaults: defaults).update(table: moved)
        let relaunched = OriginRoutes(defaults: defaults)
        #expect(relaunched.winners["play"] == nil)
    }

    private static let everyAddress = ["192.168.1.10:8080", "192.168.1.10:8090/den", "192.168.1.10:8093",
                                       "192.168.1.10:8094", "d-api.den.example", "d-scout.den.example", "d-play.den.example",
                                       "d-subs.den.example", "d.den.example/den"]
    private static let hearthInstall = URL(string: "https://d.den.example/den/opaque-config/stream/movie/tt1.json")!

    /// den-edge restarting on the LAN: a request to it is refused, the refresh that follows is refused the home
    /// check too, and the public names win. Requests to those succeed, so nothing else would ever probe again.
    @Test("a refresh that loses the LAN for a moment probes again and comes home")
    func test_homeLostForAMomentComesBack() async {
        let (routes, _) = routes()
        let probe = probe(answering: Self.everyAddress)
        await routes.refresh(edge: Self.lanEdge, probe: probe) { _ in true }
        #expect(routes.winners["den"] == RoutesTableTests.lanHearth)

        let checks = Mutex(0)
        await routes.refresh(edge: Self.lanEdge, probe: probe, homeRetries: [.milliseconds(1), .milliseconds(1)]) { _ in
            checks.withLock { $0 += 1; return $0 > 1 }   // refused once, while den-edge restarts
        }
        #expect(checks.withLock { $0 } == 2, "home again on the first retry, so the second never runs")
        #expect(routes.winners["den"] == RoutesTableTests.lanHearth)
        #expect(routes.local(Self.hearthInstall).absoluteString
                == "http://192.168.1.10:8090/den/opaque-config/stream/movie/tt1.json")
    }

    @Test("a TV that really left home keeps the public relay after the retries, and a refresh away doesn't retry")
    func test_reallyAwayKeepsPublic() async {
        let (routes, _) = routes()
        let probe = probe(answering: Self.everyAddress)
        await routes.refresh(edge: Self.lanEdge, probe: probe) { _ in true }

        let checks = Mutex(0)
        let away: @Sendable (URL) async -> Bool = { _ in checks.withLock { $0 += 1 }; return false }
        await routes.refresh(edge: Self.lanEdge, probe: probe, homeRetries: [.milliseconds(1), .milliseconds(1)],
                             homeCheck: away)
        #expect(checks.withLock { $0 } == 3, "the refresh and both retries")
        #expect(routes.winners["den"] == RoutesTable.Entry(url: "https://d.den.example/den"))
        #expect(routes.local(Self.hearthInstall) == Self.hearthInstall, "Hearth goes through the public relay")

        await routes.refresh(edge: Self.lanEdge, probe: probe, homeRetries: [.milliseconds(1)], homeCheck: away)
        #expect(checks.withLock { $0 } == 4, "not home before it, so nothing to come back to")
    }

    @Test("away, then home again: one home check each, the LAN table only at home, and the LAN wins back every service")
    func test_awayThenHome() async {
        let (routes, _) = routes()
        let probe = probe(answering: Self.everyAddress)
        probe.on("192.168.1.10:8094/routes", .json(RoutesTableTests.json))
        probe.on("d-api.den.example/routes", .json(RoutesTableTests.json))
        let checks = Mutex(0)

        await routes.refresh(edge: Self.lanEdge, probe: probe) { _ in checks.withLock { $0 += 1 }; return false }
        #expect(routes.winners["den"] == RoutesTable.Entry(url: "https://d.den.example/den"))
        #expect(!routes.isHome)

        await routes.refresh(edge: Self.lanEdge, probe: probe) { _ in checks.withLock { $0 += 1 }; return true }
        #expect(checks.withLock { $0 } == 2, "one home check per refresh, shared by every plain entry on the host")
        // Away the LAN den-edge is never asked for its table: the tailnet name (unreachable here), then the public
        // one. Home, the LAN answers first.
        #expect(probe.requestedURLs.filter { $0.hasSuffix("/routes") } == [
            "https://tailnet.example:8443/routes", "https://d-api.den.example/routes", "http://192.168.1.10:8094/routes",
        ])
        #expect(routes.isHome)
        #expect(routes.winners["den"] == RoutesTableTests.lanHearth)
        #expect(routes.winners["edge"] == RoutesTable.Entry(url: "http://192.168.1.10:8094"))
        #expect(routes.local(Self.hearthInstall).absoluteString
                == "http://192.168.1.10:8090/den/opaque-config/stream/movie/tt1.json")
    }

    /// A network change replaces a refresh under way (`RouteRefresher` cancels it). The old one may still be
    /// waiting on its home check; when that check finally answers, it must not publish the old network's winners.
    @Test("a refresh replaced mid-flight publishes nothing when its late home check answers")
    func test_supersededRefreshPublishesNothing() async {
        let (routes, _) = routes()
        let probe = probe(answering: Self.everyAddress)
        let (released, release) = AsyncStream<Void>.makeStream()
        let stale = Task {
            await routes.refresh(edge: Self.lanEdge, probe: probe) { _ in
                for await _ in released {}
                return true   // the home network it started on — gone by the time this answers
            }
        }
        stale.cancel()
        await routes.refresh(edge: Self.lanEdge, probe: probe) { _ in false }
        let away = routes.winners
        #expect(away["den"] == RoutesTable.Entry(url: "https://d.den.example/den"))

        release.finish()
        await stale.value
        #expect(routes.winners == away, "the replaced refresh's late answer changed nothing")
        #expect(!routes.isHome)
    }

    @Test("a failing rewritten request asks for a refresh; one that went as it was doesn't")
    func test_failure() async {
        let (routes, _) = routes()
        await routes.refresh(edge: Self.lanEdge, probe: probe(answering: ["d-subs.den.example", "d-play.den.example"])) { _ in false }
        let failed = Mutex(0)
        routes.whenARouteFails { failed.withLock { $0 += 1 } }
        let down = MockHTTPClient().setFallback(.failure(URLError(.cannotConnectToHost)))
        let client = RoutedHTTPClient(wrapping: down, routes: routes)
        _ = try? await client.data(for: URLRequest(url: URL(string: "http://192.168.1.10:8080/p/T")!))
        #expect(failed.withLock { $0 } == 0, "not rewritten: scout has no winner")
        _ = try? await client.data(for: URLRequest(url: URL(string: "https://d-play.den.example/p/T")!))
        #expect(failed.withLock { $0 } == 0, "the winner is the URL itself")
        _ = try? await client.data(for: URLRequest(url: URL(string: "http://192.168.1.10:8093/sub/a.vtt")!))
        #expect(down.lastRequest?.url?.absoluteString == "https://d-subs.den.example/sub/a.vtt")
        #expect(failed.withLock { $0 } == 1)
    }
}
