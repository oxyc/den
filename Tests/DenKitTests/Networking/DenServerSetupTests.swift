import Foundation
import Testing
@testable import DenKit

@Suite("Connect to your Den: the address, the check, and the server kept")
@MainActor
struct DenServerSetupTests {
    private static let health = #"{"status":"ok"}"#
    private static let routes = #"{"v":1,"addons":{"edge":[{"url":"https://den.example"}]}}"#

    private static func defaults() -> UserDefaults {
        UserDefaults(suiteName: "den-server-setup-\(UUID().uuidString)")!
    }

    private static func denEdge() -> MockHTTPClient {
        MockHTTPClient().on("/health", .json(health)).on("/routes", .json(routes))
    }

    // MARK: Address

    @Test("a bare host gets https; a port, a path and an explicit http scheme are kept")
    func addressForms() {
        #expect(DenServerAddress.url(from: "den.example") == URL(string: "https://den.example"))
        #expect(DenServerAddress.url(from: "  den.example:8443  ") == URL(string: "https://den.example:8443"))
        #expect(DenServerAddress.url(from: "http://192.168.1.10:8094") == URL(string: "http://192.168.1.10:8094"))
        #expect(DenServerAddress.url(from: "https://home.example/den/") == URL(string: "https://home.example/den"))
        #expect(DenServerAddress.url(from: "https://den.example/?x=1#top") == URL(string: "https://den.example"))
    }

    @Test("empty, spaced, hostless or non-http input is not an address")
    func invalidAddresses() {
        for text in ["", "   ", "den example", "ftp://den.example", "https://", "mailto:me@den.example"] {
            #expect(DenServerAddress.url(from: text) == nil, "\(text)")
        }
    }

    // MARK: Probe

    @Test("a den-edge answers /health with JSON and /routes with a v1 table")
    func probeAcceptsDenEdge() async {
        let http = Self.denEdge()
        let result = await DenServerProbe(http: http).check("den.example")
        #expect(result == .success(URL(string: "https://den.example")!))
        #expect(http.requestedURLs == ["https://den.example/health", "https://den.example/routes"])
    }

    @Test("an invalid address sends nothing")
    func probeRefusesInvalidAddress() async {
        let http = Self.denEdge()
        #expect(await DenServerProbe(http: http).check("not an address") == .failure(.invalidAddress))
        #expect(http.requestCount == 0)
    }

    @Test("no answer at all is unreachable")
    func probeUnreachable() async {
        let http = MockHTTPClient().setFallback(.failure(URLError(.cannotFindHost)))
        #expect(await DenServerProbe(http: http).check("den.example") == .failure(.unreachable))
    }

    @Test("a web server that isn't Den's, or a login page, is not a Den server")
    func probeNotDen() async {
        let html = MockHTTPClient().setFallback(.json("<html>login</html>"))
        #expect(await DenServerProbe(http: html).check("den.example") == .failure(.notDen))
        let missing = MockHTTPClient().setFallback(.status(404))
        #expect(await DenServerProbe(http: missing).check("den.example") == .failure(.notDen))
        let noTable = MockHTTPClient().on("/health", .json(Self.health)).on("/routes", .status(404))
        #expect(await DenServerProbe(http: noTable).check("den.example") == .failure(.notDen))
        let wrongVersion = MockHTTPClient().on("/health", .json(Self.health)).on("/routes", .json(#"{"v":2,"addons":{}}"#))
        #expect(await DenServerProbe(http: wrongVersion).check("den.example") == .failure(.notDen))
    }

    @Test("a server error on /health is named with its status")
    func probeServerError() async {
        let http = MockHTTPClient().on("/health", .status(502))
        #expect(await DenServerProbe(http: http).check("den.example") == .failure(.serverError(502)))
    }

    // MARK: Choice

    @Test("a build without a server asks until a server is saved or the person declines")
    func needsSetup() {
        let defaults = Self.defaults()
        let choice = DenServerChoice(defaults: defaults)
        #expect(choice.needsSetup(build: .none))
        #expect(!choice.needsSetup(build: .testRun), "a build with its own server never asks")
        choice.decline()
        #expect(choice.isDeclined)
        #expect(!choice.needsSetup(build: .none))
        #expect(!choice.isConfigured(build: .none), "declining is not a server")
    }

    @Test("a saved server is the device's server, survives a relaunch and clears a decline")
    func saveSurvives() {
        let defaults = Self.defaults()
        DenServerChoice(defaults: defaults).decline()
        DenServerChoice(defaults: defaults).save(URL(string: "https://den.example:8443")!)
        let relaunched = DenServerChoice(defaults: defaults)
        #expect(relaunched.customURL == URL(string: "https://den.example:8443"))
        #expect(relaunched.api(build: .none) == URL(string: "https://den.example:8443"))
        #expect(relaunched.isConfigured(build: .none))
        #expect(!relaunched.isDeclined)
        #expect(!relaunched.needsSetup(build: .none))
        // The same keys Settings › Advanced writes on Apple TV.
        #expect(defaults.bool(forKey: DenServerChoice.customKey))
        #expect(defaults.string(forKey: DenServerChoice.urlKey) == "https://den.example:8443")
    }

    @Test("with nothing chosen the build's server stands")
    func buildServerStands() {
        let choice = DenServerChoice(defaults: Self.defaults())
        #expect(choice.api(build: .testRun) == DenServerConfiguration.testRun.api)
        #expect(choice.api(build: .none) == nil)
    }

    // MARK: Model

    @Test("connecting checks the address, keeps the server and reports it")
    func modelConnects() async {
        let defaults = Self.defaults()
        let model = DenServerSetupModel(probe: DenServerProbe(http: Self.denEdge()),
                                        choice: DenServerChoice(defaults: defaults))
        #expect(!model.canConnect, "nothing typed yet")
        model.address = "den.example"
        #expect(model.canConnect)
        let url = await model.connect()
        #expect(url == URL(string: "https://den.example"))
        #expect(model.phase == .connected(URL(string: "https://den.example")!))
        #expect(DenServerChoice(defaults: defaults).customURL == URL(string: "https://den.example"))
    }

    @Test("a failure is shown and nothing is kept; a retry after fixing the cause connects")
    func modelFailsThenRetries() async {
        let defaults = Self.defaults()
        let http = MockHTTPClient()
            .onSequence("/health", [.failure(URLError(.timedOut)), .json(Self.health)])
            .on("/routes", .json(Self.routes))
        let model = DenServerSetupModel(probe: DenServerProbe(http: http), choice: DenServerChoice(defaults: defaults))
        model.address = "den.example"
        #expect(await model.connect() == nil)
        #expect(model.phase == .failed(.unreachable))
        #expect(DenServerChoice(defaults: defaults).customURL == nil)
        #expect(model.canConnect, "the failure leaves a way to try again")
        #expect(await model.connect() == URL(string: "https://den.example"))
        #expect(model.phase == .connected(URL(string: "https://den.example")!))
    }

    @Test("an invalid address fails without a request")
    func modelInvalidAddress() async {
        let http = Self.denEdge()
        let model = DenServerSetupModel(probe: DenServerProbe(http: http),
                                        choice: DenServerChoice(defaults: Self.defaults()))
        model.address = "den example"
        #expect(await model.connect() == nil)
        #expect(model.phase == .failed(.invalidAddress))
        #expect(http.requestCount == 0)
    }

    @Test("a cancelled check's late answer changes nothing")
    func modelCancel() async {
        let defaults = Self.defaults()
        let gate = AsyncGate()
        let model = DenServerSetupModel(probe: DenServerProbe(http: HeldProbeClient(gate: gate, inner: Self.denEdge())),
                                        choice: DenServerChoice(defaults: defaults))
        model.address = "den.example"
        let check = Task { await model.connect() }
        while model.phase != .checking { await Task.yield() }
        #expect(!model.canConnect, "one check at a time")
        model.cancel()
        #expect(model.phase == .editing)
        await gate.open()
        #expect(await check.value == nil)
        #expect(model.phase == .editing)
        #expect(DenServerChoice(defaults: defaults).customURL == nil)
    }

    @Test("declining is kept")
    func modelDecline() {
        let defaults = Self.defaults()
        DenServerSetupModel(probe: DenServerProbe(http: MockHTTPClient()), choice: DenServerChoice(defaults: defaults))
            .decline()
        #expect(DenServerChoice(defaults: defaults).isDeclined)
    }
}

/// Holds every request until opened.
private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private struct HeldProbeClient: HTTPClient {
    let gate: AsyncGate
    let inner: MockHTTPClient

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        await gate.wait()
        return try await inner.data(for: request)
    }
}
