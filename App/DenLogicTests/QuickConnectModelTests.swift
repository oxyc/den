import DenKit
import Foundation
import Testing
@testable import Den

/// V2-10 — proves the Quick Connect flow connects + persists a server.
@MainActor
@Suite("QuickConnectModel (V2-10)")
struct QuickConnectModelTests {
    private struct Route { let match: String; let body: String }
    private struct RouteHTTP: HTTPClient {
        let routes: [Route]
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url?.absoluteString ?? ""
            let body = routes.first { url.contains($0.match) }?.body ?? "{}"
            let response = HTTPURLResponse(url: request.url ?? URL(string: "https://x")!,
                                           statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }
    private func store() -> ServerStore {
        ServerStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!, secure: InMemorySecureStore())
    }

    private actor ScriptedHTTP: HTTPClient {
        struct Step: Sendable {
            let status: Int
            let body: String
            let error: URLError?

            init(_ body: String) {
                self.status = 200
                self.body = body
                self.error = nil
            }

            init(_ status: Int, _ body: String, error: URLError? = nil) {
                self.status = status
                self.body = body
                self.error = error
            }
        }

        private var routes: [String: [Step]]

        init(_ routes: [String: [Step]]) { self.routes = routes }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url?.absoluteString ?? ""
            guard let key = routes.keys.first(where: { url.contains($0) }),
                  var steps = routes[key], !steps.isEmpty else {
                throw URLError(.badServerResponse)
            }
            let step = steps.removeFirst()
            routes[key] = steps
            if let error = step.error { throw error }
            return (Data(step.body.utf8), HTTPURLResponse(
                url: request.url ?? URL(string: "https://x")!, statusCode: step.status,
                httpVersion: nil, headerFields: nil
            )!)
        }
    }

    private actor HeldQuickHTTP: HTTPClient {
        typealias Reply = CheckedContinuation<(Data, HTTPURLResponse), any Error>
        private let heldKeys: Set<String>
        private var waiting: [String: Reply] = [:]

        init(heldKeys: Set<String>) { self.heldKeys = heldKeys }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let key = Self.key(request)
            if heldKeys.contains(key) {
                return try await withCheckedThrowingContinuation { waiting[key] = $0 }
            }
            return Self.reply(request, body: Self.body(for: request))
        }

        func hasRequest(_ key: String) -> Bool { waiting[key] != nil }

        func release(_ key: String, body: String? = nil) {
            guard let reply = waiting.removeValue(forKey: key) else { return }
            let url = URL(string: "https://\(key.split(separator: "|")[0])")!
            var request = URLRequest(url: url)
            request.url = url.appendingPathComponent(String(key.split(separator: "|")[1]))
            reply.resume(returning: Self.reply(request, body: body ?? Self.body(for: request)))
        }

        nonisolated static func key(_ request: URLRequest) -> String {
            "\(request.url?.host ?? "missing")|\(request.url?.path ?? "")"
        }

        nonisolated static func body(for request: URLRequest) -> String {
            let host = request.url?.host ?? "missing"
            switch request.url?.path {
            case "/QuickConnect/Initiate": return #"{"Secret":"sec","Code":"123456"}"#
            case "/QuickConnect/Connect": return #"{"Authenticated":true}"#
            default: return #"{"User":{"Id":"u1"},"AccessToken":"\#(host)-token"}"#
            }
        }

        nonisolated static func reply(_ request: URLRequest, body: String) -> (Data, HTTPURLResponse) {
            (Data(body.utf8), HTTPURLResponse(
                url: request.url ?? URL(string: "https://x")!, statusCode: 200,
                httpVersion: nil, headerFields: nil
            )!)
        }
    }

    @Test("Jellyfin Quick Connect connects + saves the server")
    func test_jellyfin_quickConnectSaves() async {
        let serverStore = store()
        let http = RouteHTTP(routes: [
            Route(match: "/QuickConnect/Initiate", body: #"{"Secret":"sec","Code":"123456"}"#),
            Route(match: "/QuickConnect/Connect", body: #"{"Authenticated":true}"#),
            Route(match: "/Users/AuthenticateWithQuickConnect",
                  body: #"{"User":{"Id":"u1"},"AccessToken":"tok"}"#),
        ])
        let model = QuickConnectModel(http: http, store: serverStore, pollInterval: 0)
        await model.jellyfinQuickConnect(url: URL(string: "https://jelly.local")!)
        guard case .connected = model.phase else { Issue.record("expected .connected, got \(model.phase)"); return }
        #expect(serverStore.servers.first?.token == "tok")
    }

    @Test("Keychain refusal is visible and retry saves durably")
    func quickConnectStorageRefusalAndRetry() async {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let secure = ControlledSecureStore()
        secure.refuseNext(.jellyfinToken)
        let serverStore = ServerStore(defaults: defaults, secure: secure)
        let http = RouteHTTP(routes: [
            Route(match: "/QuickConnect/Initiate", body: #"{"Secret":"sec","Code":"123456"}"#),
            Route(match: "/QuickConnect/Connect", body: #"{"Authenticated":true}"#),
            Route(match: "/Users/AuthenticateWithQuickConnect",
                  body: #"{"User":{"Id":"u1"},"AccessToken":"tok"}"#),
        ])
        let model = QuickConnectModel(http: http, store: serverStore, pollInterval: 0)

        await model.jellyfinQuickConnect(url: URL(string: "https://jelly.local")!)
        guard case .failed(let failure) = model.phase else { Issue.record("expected visible refusal"); return }
        #expect(failure.kind == .persistence)
        #expect(failure.message.contains("Keychain"))
        #expect(serverStore.servers.isEmpty)

        await model.jellyfinQuickConnect(url: URL(string: "https://jelly.local")!)
        #expect(model.phase == .connected("jelly.local"))
        #expect(ServerStore(defaults: defaults, secure: secure).servers.first?.token == "tok")
    }

    @Test("initial rejection stays distinct and retry succeeds")
    func initialRejectionThenRetry() async {
        await assertFailureThenRetry(.initialRequest, routes: [
            "/QuickConnect/Initiate": [
                .init(500, ""), .init(#"{"Secret":"sec","Code":"123456"}"#),
            ],
            "/QuickConnect/Connect": [.init(#"{"Authenticated":true}"#)],
            "/Users/AuthenticateWithQuickConnect": [.init(authBody)],
        ])
    }

    @Test("poll failure stays distinct and retry succeeds")
    func pollFailureThenRetry() async {
        await assertFailureThenRetry(.poll, routes: [
            "/QuickConnect/Initiate": twoHandshakes,
            "/QuickConnect/Connect": [.init(500, ""), .init(#"{"Authenticated":true}"#)],
            "/Users/AuthenticateWithQuickConnect": [.init(authBody)],
        ])
    }

    @Test("denial stays distinct and retry succeeds")
    func denialThenRetry() async {
        await assertFailureThenRetry(.denied, routes: [
            "/QuickConnect/Initiate": twoHandshakes,
            "/QuickConnect/Connect": [
                .init(#"{"Authenticated":true}"#), .init(#"{"Authenticated":true}"#),
            ],
            "/Users/AuthenticateWithQuickConnect": [.init(401, ""), .init(authBody)],
        ])
    }

    @Test("timeout stays distinct and retry succeeds")
    func timeoutThenRetry() async {
        await assertFailureThenRetry(.timedOut, routes: [
            "/QuickConnect/Initiate": twoHandshakes,
            "/QuickConnect/Connect": [
                .init(#"{"Authenticated":false}"#), .init(#"{"Authenticated":true}"#),
            ],
            "/Users/AuthenticateWithQuickConnect": [.init(authBody)],
        ])
    }

    @Test("held attempts completing backwards cannot replace or clear the newer success")
    func backwardsCompletionKeepsWinner() async {
        let firstKey = "first.local|/QuickConnect/Initiate"
        let http = HeldQuickHTTP(heldKeys: [firstKey])
        let serverStore = store()
        let model = QuickConnectModel(http: http, store: serverStore, pollInterval: 0)
        let first = Task { await model.jellyfinQuickConnect(url: URL(string: "https://first.local")!) }
        while !(await http.hasRequest(firstKey)) { await Task.yield() }

        await model.jellyfinQuickConnect(url: URL(string: "https://second.local")!)
        #expect(model.phase == .connected("second.local"))
        await http.release(firstKey)
        await first.value

        #expect(model.phase == .connected("second.local"))
        #expect(serverStore.servers.first?.url.host == "second.local")
        #expect(serverStore.servers.first?.token == "second.local-token")
    }

    @Test("departure during a held poll clears the phase and commits nothing")
    func departureCancelsHeldPoll() async {
        let pollKey = "left.local|/QuickConnect/Connect"
        let http = HeldQuickHTTP(heldKeys: [pollKey])
        let serverStore = store()
        let model = QuickConnectModel(http: http, store: serverStore, pollInterval: 0)
        let attempt = Task { await model.jellyfinQuickConnect(url: URL(string: "https://left.local")!) }
        while !(await http.hasRequest(pollKey)) { await Task.yield() }
        #expect(model.phase == .waiting("123456"))

        attempt.cancel()
        model.cancel()
        await http.release(pollKey)
        await attempt.value

        #expect(model.phase == .idle)
        #expect(serverStore.servers.isEmpty)
    }

    @Test("profile replacement during a held poll commits nothing")
    func profileReplacementCancelsHeldPoll() async {
        let pollKey = "profile.local|/QuickConnect/Connect"
        let http = HeldQuickHTTP(heldKeys: [pollKey])
        let serverStore = store()
        let model = QuickConnectModel(http: http, store: serverStore, pollInterval: 0)
        let sessions = ProfileSessionTests()
        let owner = sessions.makeSession(identity: .existingOwner)
        let replacement = sessions.makeSession(identity: ProfileIdentity(rawValue: "quick-replacement"))
        let household = HouseholdModel(activeProfile: owner)
        let attempt = owner.runtime.replaceTask(named: "settings.server.connection") { _ in
            await model.jellyfinQuickConnect(url: URL(string: "https://profile.local")!)
        }
        while !(await http.hasRequest(pollKey)) { await Task.yield() }

        household.activate(replacement)
        await http.release(pollKey)
        await attempt.value

        #expect(attempt.isCancelled)
        #expect(serverStore.servers.isEmpty)
    }

    private func assertFailureThenRetry(_ kind: QuickConnectModel.Failure.Kind,
                                        routes: [String: [ScriptedHTTP.Step]]) async {
        let serverStore = store()
        let model = QuickConnectModel(
            http: ScriptedHTTP(routes), store: serverStore, pollInterval: 0, maxPollAttempts: 1
        )
        await model.jellyfinQuickConnect(url: URL(string: "https://jelly.local")!)
        guard case .failed(let failure) = model.phase else { Issue.record("expected \(kind) failure"); return }
        #expect(failure.kind == kind)
        #expect(serverStore.servers.isEmpty)

        await model.retry()
        #expect(model.phase == .connected("jelly.local"))
        #expect(serverStore.servers.first?.token == "retry-token")
    }

    private var twoHandshakes: [ScriptedHTTP.Step] {
        [.init(#"{"Secret":"sec","Code":"123456"}"#), .init(#"{"Secret":"sec","Code":"654321"}"#)]
    }

    private var authBody: String { #"{"User":{"Id":"u1"},"AccessToken":"retry-token"}"# }
}
