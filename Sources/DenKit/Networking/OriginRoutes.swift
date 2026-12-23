import Foundation
import Synchronization

/// How this device reaches Den's addons. Their install URLs name public hostnames, the same on
/// every device since they sync through the library, and den-edge's routes table (`GET /routes`) lists every address
/// each service answers on. `refresh` picks the one that answers from here — the LAN at home, a public name away —
/// and every request goes there.
///
/// The token goes only to an entry marked `access`, and never to a LAN address. In particular not to the play
/// tickets' name: a ticket answers with a 302 to the debrid, and a header sent there is repeated to the debrid's CDN.
public final class OriginRoutes: Sendable {
    public static let shared = OriginRoutes()

    public typealias AccessToken = (id: String, secret: String)

    /// Where the last routes table is kept, so it applies from launch.
    public static let tableKey = "den.routesTable"
    /// Where the last refresh's winners are kept. The table alone is not enough to route anything: a service
    /// with no winner is left as it was addressed (`target` returns nil), so between launch and the first
    /// refresh every request would go out at the public name it was built from. Kept https winners apply from
    /// launch: the certificate says who answers. A kept plain-http (LAN) winner waits for this session's home
    /// check (`plainProven`): on another network the same private address can be a stranger's device, and one
    /// that answers would never fail the request and so never ask for a probe.
    public static let winnersKey = "den.routesWinners"

    private struct State {
        var token: @Sendable () -> AccessToken? = { nil }
        /// The household's `x-den-library-member` claim (`<library id>:<member>`), read per request.
        var member: @Sendable () -> String? = { nil }
        /// den-edge's routes table (den-spec routes-v1), and the entry that answered for each service from here.
        /// A request for a service with no winner goes as it is.
        var table: RoutesTable?
        var winners: [String: RoutesTable.Entry] = [:]
        /// Whether the plain winners came from a refresh of this session that the home check passed, and no
        /// refresh (a network change, a failure, a new household) has started since. False at launch.
        var plainProven = false
        var onFailure: @Sendable () -> Void = {}

        /// The winners a request may use now: the plain ones only once proven.
        var usable: [String: RoutesTable.Entry] { plainProven ? winners : winners.filter { !$0.value.isPlain } }
    }

    private let state: Mutex<State>
    nonisolated(unsafe) private let defaults: UserDefaults   // UserDefaults is thread-safe

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let table = defaults.data(forKey: Self.tableKey).flatMap { try? JSONDecoder().decode(RoutesTable.self, from: $0) }
        // Winners are kept only for the table they were chosen on: entries from an older table can name
        // addresses this one no longer lists, and routing a request to one of those is worse than not
        // routing it at all.
        let stored = defaults.data(forKey: Self.winnersKey)
            .flatMap { try? JSONDecoder().decode([String: RoutesTable.Entry].self, from: $0) } ?? [:]
        let winners = stored.filter { service, entry in table?.services[service]?.contains(entry) == true }
        state = Mutex(State(table: table, winners: winners))
    }

    /// den-edge's latest routes table. Winners it no longer lists are dropped with it, in the same step: a refresh
    /// cancelled between reading the table and choosing winners would otherwise leave them pointing at an address
    /// the current table doesn't name.
    public func update(table: RoutesTable) {
        let winners = state.withLock { state in
            state.table = table
            state.winners = state.winners.filter { table.services[$0.key]?.contains($0.value) == true }
            return state.winners
        }
        defaults.set(try? JSONEncoder().encode(table), forKey: Self.tableKey)
        defaults.set(try? JSONEncoder().encode(winners), forKey: Self.winnersKey)
    }

    var table: RoutesTable? { state.withLock { $0.table } }
    var winners: [String: RoutesTable.Entry] { state.withLock { $0.winners } }
    /// Whether a service is reached on a plain-http (LAN) address: the last refresh passed the home check.
    var isHome: Bool { winners.values.contains(where: \.isPlain) }
    /// Whether this session's home check passed and a service is reached on the LAN now: the network a delivery
    /// rate measured here belongs to (`DeliveryRateStore.Network`). False at launch until a refresh proves it.
    public var reachesHome: Bool { state.withLock { $0.plainProven && $0.winners.values.contains(where: \.isPlain) } }

    /// Whether this exact configured manifest is below the trusted combined-Hearth service published by
    /// routes-v1. Manifest fields are addon-controlled input, so `com.den.hearth` and `denInstallId` can only
    /// refine this provenance; they can never establish it. Public, LAN and tailnet install URLs all place on
    /// the trusted `den` service with the same `/<config>/manifest.json` remainder.
    public func isManagedHearthInstallRoute(_ url: URL) -> Bool {
        state.withLock {
            $0.table?.place(url).contains(where: { placement in
                guard placement.service == "den" else { return false }
                let path = placement.rest.split(separator: "?").first.map(String.init) ?? ""
                let parts = path.split(separator: "/")
                return parts.count == 2 && !parts[0].isEmpty && !parts[0].hasPrefix("~")
                    && parts[1] == "manifest.json"
            }) == true
        }
    }

    /// What to do when a request sent to a service's chosen address fails: probe again, since the network or the
    /// address may have moved.
    public func whenARouteFails(_ action: @escaping @Sendable () -> Void) {
        state.withLock { $0.onFailure = action }
    }

    func routeFailed() {
        state.withLock { $0.onFailure }()
    }

    /// Stop using the plain winners until a refresh proves them again: the network, or the household, may be
    /// another one now. `RouteRefresher` calls this as each refresh starts.
    public func distrustPlainWinners() {
        state.withLock { $0.plainProven = false }
    }

    /// Reads den-edge's table and picks each service's address from here (den-spec routes-v1 §2): the first entry
    /// this device may use that answers `/health` with JSON. `probe` must not route through here.
    ///
    /// The table comes from `edge`, the den-edge this device is set up with, else from the last table's https
    /// `edge` entries. A plain-http den-edge — its table, and every plain entry on its host — is believed only once
    /// `homeCheck` says it holds this library (§3): on another network, that address can be a stranger's device.
    ///
    /// A refresh that leaves the LAN this device was on a moment ago probes again after each of `homeRetries`,
    /// until it is home again. Such a refresh usually means den-edge on the LAN is restarting: a request to it is
    /// refused, that refresh's home check is refused too, and the public names win. Nothing would probe again
    /// after that — requests to a public name succeed, so no rewritten request fails — and the TV would stay on
    /// the relay until the next network change. Away from home, the ladder runs once and the public names stay.
    ///
    /// `onProbed` is called once the first probe is done, before the `homeRetries` wait: a caller that only needs
    /// the table can stop waiting there.
    public func refresh(edge: URL, probe: any HTTPClient, homeRetries: [Duration] = [],
                        homeCheck: @escaping @Sendable (URL) async -> Bool,
                        onProbed: @Sendable () -> Void = {}) async {
        let wasHome = isHome
        await probeRoutes(edge: edge, probe: probe, homeCheck: homeCheck)
        onProbed()
        guard wasHome else { return }
        for delay in homeRetries {
            guard !Task.isCancelled, !isHome else { return }
            DenLog.shared.notice(.config, "routes: left the LAN — probing again in \(delay)")
            do { try await Task.sleep(for: delay) } catch { return }
            await probeRoutes(edge: edge, probe: probe, homeCheck: homeCheck)
        }
    }

    private func probeRoutes(edge: URL, probe: any HTTPClient, homeCheck: @escaping @Sendable (URL) async -> Bool) async {
        let home = HomeChecks(check: homeCheck)
        await fetchTable(edge: edge, probe: probe, home: home)
        guard !Task.isCancelled, let table = self.table else { return }
        let token = state.withLock { $0.token }()
        let member = state.withLock { $0.member }()
        let plainEdges = ((table.services["edge"] ?? []).filter(\.isPlain).compactMap { URL(string: $0.url) } + [edge])
            .filter { $0.scheme?.lowercased() == "http" }
        let winners = await withTaskGroup(of: (String, RoutesTable.Entry?).self) { group in
            for (service, entries) in table.services {
                group.addTask {
                    (service, await Self.firstAnswering(entries, token: token, member: service == "den" ? member : nil,
                                                        plainEdges: plainEdges, home: home, probe: probe))
                }
            }
            var found: [String: RoutesTable.Entry] = [:]
            for await (service, entry) in group { found[service] = entry }
            return found
        }
        guard !Task.isCancelled else { return }
        // A refresh where NOTHING answered says the network is down, not that every service moved at once —
        // no deployment loses all of its addresses simultaneously. Taking that result would throw away the
        // winners kept for exactly this situation and persist the emptiness, so the next launch would have
        // nothing and address every request at the public name. `OfflineMonitor` refreshes on each network
        // change, so a Wi-Fi blip is enough to trigger it. Keep what was known and wait for a real answer.
        //
        // A service that genuinely went away still loses its winner: that is a refresh where the others
        // answered, which is a fact about the deployment rather than about this device's connectivity.
        if winners.isEmpty && !(state.withLock { $0.winners }).isEmpty {
            DenLog.shared.warning(.config, "routes: nothing answered — keeping the addresses from the last refresh")
            return
        }
        // Every plain entry among these passed this refresh's home check (`firstAnswering`).
        state.withLock {
            $0.winners = winners
            $0.plainProven = true
        }
        defaults.set(try? JSONEncoder().encode(winners), forKey: Self.winnersKey)
        DenLog.shared.info(.config, "routes: " + (table.services.keys.sorted().map { "\($0)=\(winners[$0]?.url ?? "none")" })
            .joined(separator: " "))
    }

    /// The table from `edge`, else from the last table's https `edge` entries; from a plain-http den-edge only once
    /// it passes the home check.
    private func fetchTable(edge: URL, probe: any HTTPClient, home: HomeChecks) async {
        let known = table
        let https = (known?.services["edge"] ?? []).filter { !$0.isPlain }.compactMap { URL(string: $0.url) }
        for candidate in [edge] + https {
            if candidate.scheme?.lowercased() == "http", !(await home.passes(edge: candidate)) { continue }
            let request = URLRequest(url: candidate.appending(path: "routes"), cachePolicy: .reloadIgnoringLocalCacheData,
                                     timeoutInterval: 4)
            if let (data, response) = try? await probe.data(for: request), response.statusCode == 200,
               let fetched = RoutesTable.decode(data) {
                if fetched != known { update(table: fetched) }
                return
            }
        }
    }

    // swiftlint:disable function_parameter_count
    /// A service's first entry this device may use that answers: an Access name only with the token, a plain-http
    /// one only on a host that passed the home check. `member` is `den`'s claim: den-edge's relay refuses its
    /// `/health` without one, as it does every other Hearth request (`relaysToMembers`).
    private static func firstAnswering(_ entries: [RoutesTable.Entry], token: AccessToken?, member: String?,
                                       plainEdges: [URL], home: HomeChecks,
                                       probe: any HTTPClient) async -> RoutesTable.Entry? {
        for entry in entries {
            if entry.access && token == nil { continue }
            if entry.isPlain {
                let host = URL(string: entry.url)?.host?.lowercased()
                guard let edge = plainEdges.first(where: { $0.host?.lowercased() == host }),
                      await home.passes(edge: edge) else { continue }
            }
            if await answers(entry, token: entry.access ? token : nil, member: entry.isPlain ? nil : member,
                             probe: probe) { return entry }
        }
        return nil
    }
    // swiftlint:enable function_parameter_count

    /// Whether `entry` answers `/health` with JSON (§2). Access's login page, a web server that isn't Den's, and a
    /// name that doesn't resolve all fail.
    private static func answers(_ entry: RoutesTable.Entry, token: AccessToken?, member: String?,
                                probe: any HTTPClient) async -> Bool {
        guard let url = URL(string: entry.url + "/health") else { return false }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        attach(token, to: &request)
        if let member { request.setValue(member, forHTTPHeaderField: memberHeader) }
        guard let (data, response) = try? await probe.data(for: request), response.statusCode == 200 else { return false }
        return (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
    }

    private static func attach(_ token: AccessToken?, to request: inout URLRequest) {
        guard let token else { return }
        request.setValue(token.id, forHTTPHeaderField: "CF-Access-Client-Id")
        request.setValue(token.secret, forHTTPHeaderField: "CF-Access-Client-Secret")
    }

    /// Where the Access service token is read from. Read per request, so a token that arrives through the library
    /// reaches every request without a relaunch.
    public func configureAccess(token: @escaping @Sendable () -> AccessToken?) {
        state.withLock { $0.token = token }
    }

    /// Where the household's member claim is read from, per request, so joining or leaving needs no relaunch.
    public func configureMembership(claim: @escaping @Sendable () -> String?) {
        state.withLock { $0.member = claim }
    }

    /// Whether `url` is one of Den's own services in the routes table. False before a table has loaded.
    public func isDenService(_ url: URL) -> Bool {
        state.withLock { $0.table }.map { !$0.place(url).isEmpty } ?? false
    }

    /// `url` at the address its service answered on from here; anything else as it is.
    public func local(_ url: URL) -> URL {
        let (table, winners) = state.withLock { ($0.table, $0.usable) }
        return table?.target(for: url, winners: winners)?.url ?? url
    }

    /// The request to send: at the address its service answered on, with the Access token when that is a name behind
    /// Access. A URL that sits only on Access names, whose service answered nowhere, still carries the token.
    public func route(_ request: URLRequest) -> URLRequest {
        guard let url = request.url, Self.origin(of: url) != nil else { return request }
        let (table, winners, token, member) = state.withLock { ($0.table, $0.usable, $0.token, $0.member) }
        var routed = request
        if let target = table?.target(for: url, winners: winners) {
            routed.url = target.url
            if target.entry.access { Self.attach(token(), to: &routed) }
        } else if let table {
            let placements = table.place(url)
            if !placements.isEmpty, placements.allSatisfy(\.entry.access) { Self.attach(token(), to: &routed) }
        }
        if let table, let sent = routed.url, Self.relaysToMembers(sent, in: table), let claim = member() {
            routed.setValue(claim, forHTTPHeaderField: Self.memberHeader)
        }
        return routed
    }

    static let memberHeader = "x-den-library-member"

    /// Whether `url` goes to den-edge's `den` relay, which answers household members only on its public and tailnet
    /// names (den-edge `relay.rs`, `member_only`) — away from home, every source request without the claim is a 404.
    /// A LAN entry is Hearth itself and needs none. No other service gets the claim: it opens the household's
    /// relay allowance to whoever holds it, so like the web app's `relayFetch` allow-list this is the boundary.
    /// Nor does a play ticket (`/den/p/<ticket>`), which den-edge relays without membership: its answer is a
    /// redirect to the debrid's CDN, and the player replays every header it does not know as a credential there.
    private static func relaysToMembers(_ url: URL, in table: RoutesTable) -> Bool {
        table.place(url).contains { placement in
            let path = placement.rest.split(separator: "?").first.map(String.init) ?? ""
            let firstSegment = path.split(separator: "/").first
            return placement.service == "den" && !placement.entry.isPlain && firstSegment != "p"
        }
    }

    /// `route` for a URL something else fetches (the player's subtitle sidecars): where to fetch it, and the
    /// headers to send there — nil when there are none.
    public func routed(_ url: URL) -> (url: URL, headers: [String: String]?) {
        let request = route(URLRequest(url: url))
        let headers = request.allHTTPHeaderFields
        return (request.url ?? url, headers?.isEmpty == false ? headers : nil)
    }

    /// `scheme://host[:port]`, lower-cased, with a default port left out — how a routes-table entry is matched.
    public static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        guard let port = url.port, !(scheme == "https" && port == 443), !(scheme == "http" && port == 80) else {
            return "\(scheme)://\(host)"
        }
        return "\(scheme)://\(host):\(port)"
    }
}

/// An `HTTPClient` that sends each request as `OriginRoutes` says. It sits directly on the transport, under the
/// caches and breakers, so they key on the URL the addon handed out — and `AddonClient`'s https check sees the
/// public name, not the plain-http LAN address it becomes.
public struct RoutedHTTPClient: HTTPClient {
    private let inner: any HTTPClient
    private let routes: OriginRoutes

    public init(wrapping inner: any HTTPClient, routes: OriginRoutes = .shared) {
        self.inner = inner
        self.routes = routes
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await send(request) { try await inner.data(for: $0) }
    }

    public func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        try await send(request) { try await inner.boundedData(for: $0, maxBytes: maxBytes) }
    }

    public func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int {
        try await send(request) { try await inner.download($0, to: fileURL, maxBytes: maxBytes) }
    }

    /// A rewritten request that can't connect says the chosen address may be gone, so `OriginRoutes` is told.
    private func send<T>(_ request: URLRequest, _ body: (URLRequest) async throws -> T) async throws -> T {
        let routed = routes.route(request)
        do {
            return try await body(routed)
        } catch let error as URLError where error.code != .cancelled && routed.url != request.url {
            routes.routeFailed()
            throw error
        }
    }
}

/// The home check (den-spec routes-v1 §3), asked once per host for one refresh.
///
/// Bounded like the `/health` probes: on a network that silently drops packets to the home address (a guest
/// Wi-Fi, a hotel), the check's request would otherwise wait out URLSession's 60 s default, and every request
/// waiting for the routes waits with it — sources then time out on a refresh that the public names would have
/// answered in a second. At home the check answers in milliseconds.
actor HomeChecks {
    static let timeout = Duration.seconds(4)

    private let check: @Sendable (URL) async -> Bool
    private let timeout: Duration
    private var asked: [String: Task<Bool, Never>] = [:]

    init(check: @escaping @Sendable (URL) async -> Bool, timeout: Duration = HomeChecks.timeout) {
        self.check = check
        self.timeout = timeout
    }

    func passes(edge: URL) async -> Bool {
        let host = edge.host?.lowercased() ?? ""
        if let asked = asked[host] { return await asked.value }
        let check = self.check, timeout = self.timeout
        let task = Task {
            await withTaskGroup(of: Bool?.self) { group in
                group.addTask { await check(edge) }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    return nil
                }
                let first = await group.next().flatMap { $0 }
                group.cancelAll()
                if first == nil { DenLog.shared.warning(.config, "routes: home check gave no answer in \(timeout)") }
                return first ?? false
            }
        }
        asked[host] = task
        return await task.value
    }
}
