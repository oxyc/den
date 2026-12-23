import Foundation
import Observation

/// The Den server a person chose on this device, beside the one the build names (`DenServerConfiguration`). A build
/// with a server of its own never asks. One without asks at first launch ("Connect to your Den"), and the answer is
/// kept here: an address that answered as den-edge, or "not now". Apple TV's Settings › Advanced writes the same two
/// server keys.
public struct DenServerChoice {
    /// Opt-in flag: use the stored address instead of the build's server.
    public static let customKey = "den.customEdge"
    /// The stored address, consulted only while `customKey` is on.
    public static let urlKey = "den.denEdgeURL"
    /// Set when the person chose to go on without a server, so first launch doesn't ask again.
    public static let declinedKey = "den.serverSetup.declined"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// This device's choice in `UserDefaults.standard`; in a test run, in a suite private to the process
    /// (`TestRunEdgeGuard.retentionDefaults`), so no test launch inherits another's server.
    public static var device: DenServerChoice { DenServerChoice(defaults: TestRunEdgeGuard.retentionDefaults) }

    /// The person's own server: only while the opt-in is on and the stored value is an http(s) URL.
    public var customURL: URL? {
        guard defaults.bool(forKey: Self.customKey),
              let raw = defaults.string(forKey: Self.urlKey),
              let url = URL(string: raw), url.scheme?.hasPrefix("http") == true else { return nil }
        return url
    }

    /// Where den-edge requests are addressed: the person's server, else the build's. Nil when there is neither.
    public func api(build: DenServerConfiguration) -> URL? {
        customURL ?? build.api
    }

    public func isConfigured(build: DenServerConfiguration) -> Bool {
        api(build: build) != nil
    }

    /// Whether to ask for a server: the build names none, none was chosen, and the person hasn't said "not now".
    public func needsSetup(build: DenServerConfiguration) -> Bool {
        !isConfigured(build: build) && !isDeclined
    }

    public var isDeclined: Bool { defaults.bool(forKey: Self.declinedKey) }

    /// Keeps `url` as this device's server.
    public func save(_ url: URL) {
        defaults.set(url.absoluteString, forKey: Self.urlKey)
        defaults.set(true, forKey: Self.customKey)
        defaults.removeObject(forKey: Self.declinedKey)
    }

    /// Goes on without a server; first launch stops asking.
    public func decline() {
        defaults.set(true, forKey: Self.declinedKey)
    }
}

/// What a person types as their Den server's address, as the URL den-edge requests are built from.
public enum DenServerAddress {
    /// `host[:port][/path]` gets https unless it names http itself; anything else than http(s) with a host is nil, and
    /// so is an address carrying a user or password (`mailto:me@host` reads as one). The query, the fragment and
    /// trailing slashes are dropped, so `appending(path:)` builds clean routes.
    public static func url(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(where: \.isWhitespace),
              let parsed = DenServerConfiguration.url(trimmed, defaultScheme: "https"),
              var components = URLComponents(url: parsed, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil else { return nil }
        components.query = nil
        components.fragment = nil
        while components.path.hasSuffix("/") { components.path.removeLast() }
        return components.url
    }
}

/// Whether an address is a den-edge: `/health` answers 200 with a JSON object and `/routes` with a v1 routes table,
/// the two requests every client makes of it first (den-spec routes-v1 §2–§3). A web server that isn't Den's, or a
/// login page in front of one, fails the second.
public struct DenServerProbe: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        /// Not an http(s) address with a host.
        case invalidAddress
        /// No answer: the name doesn't resolve, the connection is refused or times out, or TLS fails.
        case unreachable
        /// Something answered, but not as den-edge does.
        case notDen
        /// den-edge's `/health` answered with this server error.
        case serverError(Int)
    }

    private let http: any HTTPClient
    private let timeout: TimeInterval

    public init(http: any HTTPClient, timeout: TimeInterval = 8) {
        self.http = http
        self.timeout = timeout
    }

    public func check(_ text: String) async -> Result<URL, Failure> {
        guard let url = DenServerAddress.url(from: text) else { return .failure(.invalidAddress) }
        let health: (data: Data, response: HTTPURLResponse)
        do {
            health = try await http.data(for: request(url.appending(path: "health")))
        } catch {
            return .failure(.unreachable)
        }
        let status = health.response.statusCode
        guard status == 200 else { return .failure(status >= 500 ? .serverError(status) : .notDen) }
        guard (try? JSONSerialization.jsonObject(with: health.data)) is [String: Any] else { return .failure(.notDen) }
        guard let (data, response) = try? await http.data(for: request(url.appending(path: "routes"))),
              response.statusCode == 200, RoutesTable.decode(data) != nil else { return .failure(.notDen) }
        return .success(url)
    }

    private func request(_ url: URL) -> URLRequest {
        URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    }
}

/// The "Connect to your Den" step both apps show when there is no server: the typed address, the check in flight,
/// what went wrong, and the server once it answered. Each app draws it with its own controls.
@MainActor
@Observable
public final class DenServerSetupModel {
    public enum Phase: Equatable, Sendable {
        case editing
        case checking
        case failed(DenServerProbe.Failure)
        case connected(URL)
    }

    public var address = ""
    public private(set) var phase: Phase = .editing
    @ObservationIgnored private let probe: DenServerProbe
    @ObservationIgnored private let choice: DenServerChoice
    /// Moves on every check and every cancel, so an answer that arrives for an abandoned check is dropped.
    @ObservationIgnored private var attempt = 0

    public init(probe: DenServerProbe, choice: DenServerChoice) {
        self.probe = probe
        self.choice = choice
    }

    public var canConnect: Bool {
        phase != .checking && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Checks the typed address and, when den-edge answers, keeps it as this device's server. A retry after a failure
    /// is the same call. Returns the server, or nil when the check failed or was cancelled.
    @discardableResult
    public func connect() async -> URL? {
        guard canConnect else { return nil }
        attempt += 1
        let current = attempt
        phase = .checking
        let result = await probe.check(address)
        guard current == attempt else { return nil }
        switch result {
        case .success(let url):
            choice.save(url)
            phase = .connected(url)
            return url
        case .failure(let failure):
            phase = .failed(failure)
            return nil
        }
    }

    /// Stops waiting on the check in flight; its answer, when it comes, changes nothing.
    public func cancel() {
        guard phase == .checking else { return }
        attempt += 1
        phase = .editing
    }

    /// Goes on without a server.
    public func decline() {
        choice.decline()
    }
}
