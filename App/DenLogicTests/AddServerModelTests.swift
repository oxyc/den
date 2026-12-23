import DenKit
import Foundation
import Testing
@testable import Den

/// M2-08 — proves the Settings "Connect" action authenticates + persists (was `Button{}`).
@MainActor
@Suite("AddServerModel (M2-08)")
struct AddServerModelTests {
    private actor HeldAuthHTTP: HTTPClient {
        typealias Reply = CheckedContinuation<(Data, HTTPURLResponse), any Error>
        private var waiting: [String: Reply] = [:]

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let host = request.url?.host ?? "missing"
            return try await withCheckedThrowingContinuation { waiting[host] = $0 }
        }

        func hasRequest(for host: String) -> Bool { waiting[host] != nil }

        func succeed(_ host: String, token: String) {
            let url = URL(string: "https://\(host)")!
            let body = Data(
                #"{ "User": { "Id": "u", "Name": "den" }, "AccessToken": "\#(token)", "ServerId": "s" }"#.utf8
            )
            waiting.removeValue(forKey: host)?.resume(returning: (
                body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            ))
        }
    }

    private struct StubHTTP: HTTPClient {
        let status: Int
        let body: Data
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let response = HTTPURLResponse(url: request.url ?? URL(string: "https://x")!,
                                           statusCode: status, httpVersion: nil, headerFields: nil)!
            return (body, response)
        }
    }
    private let authJSON = Data(#"{ "User": { "Id": "u1", "Name": "den" }, "AccessToken": "tok", "ServerId": "s" }"#.utf8)

    private func freshStore() -> ServerStore {
        ServerStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!, secure: InMemorySecureStore())
    }

    @Test("valid Jellyfin creds → connected + server persisted with its token (AC1)")
    func test_connectPersists() async {
        let store = freshStore()
        let model = AddServerModel(http: StubHTTP(status: 200, body: authJSON), store: store)
        await model.connect(kind: .jellyfin, urlString: "https://jelly.local", username: "den", secret: "pw")
        #expect(model.phase == .connected("jelly.local"))
        #expect(store.servers.first?.kind == .jellyfin)
        #expect(store.servers.first?.token == "tok")
    }

    @Test("bad credentials → failed, nothing persisted (AC2)")
    func test_connectFailsOnBadCreds() async {
        let store = freshStore()
        let model = AddServerModel(http: StubHTTP(status: 401, body: Data()), store: store)
        await model.connect(kind: .jellyfin, urlString: "https://jelly.local", username: "den", secret: "wrong")
        guard case .failed = model.phase else { Issue.record("expected .failed, got \(model.phase)"); return }
        #expect(store.servers.isEmpty)
    }

    @Test("a malformed URL fails fast without a request")
    func test_connectRejectsBadURL() async {
        let model = AddServerModel(http: StubHTTP(status: 200, body: authJSON), store: freshStore())
        await model.connect(kind: .jellyfin, urlString: "not-a-url", username: "den", secret: "pw")
        guard case .failed = model.phase else { Issue.record("expected .failed"); return }
    }

    @Test("a saved server survives a fresh ServerStore (Keychain + defaults persistence)")
    func test_serverPersistsAcrossStore() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let secure = InMemorySecureStore()
        let first = ServerStore(defaults: defaults, secure: secure)
        first.save(ConnectedServer(kind: .jellyfin, url: URL(string: "https://j.local")!, userID: "u", token: "tok"))
        let reopened = ServerStore(defaults: defaults, secure: secure)
        #expect(reopened.servers.first?.token == "tok")
        #expect(reopened.servers.first?.url.host == "j.local")
    }

    @Test("replacement refusal keeps the old coherent server across reopen, then retries durably")
    func replacementRefusalRollbackRetryAndReopen() async {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let secure = ControlledSecureStore()
        let original = ServerStore(defaults: defaults, secure: secure)
        #expect(original.save(ConnectedServer(
            kind: .jellyfin, url: URL(string: "https://old.local")!, userID: "old-user", token: "old-token"
        )))
        secure.refuseNext(.jellyfinToken)
        let model = AddServerModel(http: StubHTTP(status: 200, body: authJSON), store: original)

        await model.connect(
            kind: .jellyfin, urlString: "https://new.local", username: "new-user", secret: "password"
        )

        guard case .failed = model.phase else { Issue.record("refused replacement falsely connected"); return }
        #expect(original.servers.first?.url.host == "old.local")
        #expect(original.servers.first?.token == "old-token")
        let refusedReopen = ServerStore(defaults: defaults, secure: secure)
        #expect(refusedReopen.servers.first?.url.host == "old.local")
        #expect(refusedReopen.servers.first?.token == "old-token")

        await model.connect(
            kind: .jellyfin, urlString: "https://new.local", username: "new-user", secret: "password"
        )
        #expect(model.phase == .connected("new.local"))
        let successfulReopen = ServerStore(defaults: defaults, secure: secure)
        #expect(successfulReopen.servers.first?.url.host == "new.local")
        #expect(successfulReopen.servers.first?.token == "tok")
    }

    @Test("a newer connection wins when authentication responses finish backwards")
    func staleAttemptCannotReplaceWinner() async {
        let http = HeldAuthHTTP()
        let store = freshStore()
        let model = AddServerModel(http: http, store: store)
        let first = Task {
            await model.connect(kind: .jellyfin, urlString: "https://first.local", username: "u", secret: "p")
        }
        while !(await http.hasRequest(for: "first.local")) { await Task.yield() }
        let second = Task {
            await model.connect(kind: .jellyfin, urlString: "https://second.local", username: "u", secret: "p")
        }
        while !(await http.hasRequest(for: "second.local")) { await Task.yield() }

        await http.succeed("second.local", token: "second-token")
        await second.value
        await http.succeed("first.local", token: "first-token")
        await first.value

        #expect(model.phase == .connected("second.local"))
        #expect(store.servers.first?.url.host == "second.local")
        #expect(store.servers.first?.token == "second-token")
    }

    @Test("cancellation and profile-task replacement cannot commit a late authentication")
    func cancelledAttemptCannotCommit() async {
        let http = HeldAuthHTTP()
        let store = freshStore()
        let model = AddServerModel(http: http, store: store)
        let sessions = ProfileSessionTests()
        let owner = sessions.makeSession(identity: .existingOwner)
        let replacement = sessions.makeSession(identity: ProfileIdentity(rawValue: "replacement"))
        let household = HouseholdModel(activeProfile: owner)
        let attempt = owner.runtime.replaceTask(named: "settings.server.connection") { _ in
            await model.connect(kind: .jellyfin, urlString: "https://left.local", username: "u", secret: "p")
        }
        while !(await http.hasRequest(for: "left.local")) { await Task.yield() }
        household.activate(replacement)
        await http.succeed("left.local", token: "late-token")
        await attempt.value

        #expect(attempt.isCancelled)
        #expect(store.servers.isEmpty)
    }

    @Test("navigation departure cannot commit a held manual authentication")
    func departureCannotCommit() async {
        let http = HeldAuthHTTP()
        let store = freshStore()
        let model = AddServerModel(http: http, store: store)
        let attempt = Task {
            await model.connect(kind: .jellyfin, urlString: "https://departed.local", username: "u", secret: "p")
        }
        while !(await http.hasRequest(for: "departed.local")) { await Task.yield() }

        attempt.cancel()
        model.cancel()
        await http.succeed("departed.local", token: "late-token")
        await attempt.value

        #expect(model.phase == .idle)
        #expect(store.servers.isEmpty)
    }

    @Test("removal refusal stays visible and preserves the durable connection for retry")
    func removalRefusalAndRetry() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let secure = ControlledSecureStore()
        let store = ServerStore(defaults: defaults, secure: secure)
        #expect(store.save(ConnectedServer(
            kind: .jellyfin, url: URL(string: "https://kept.local")!, userID: "u", token: "token"
        )))
        secure.refuseNext(.jellyfinToken)
        let model = AddServerModel(http: StubHTTP(status: 200, body: authJSON), store: store)

        model.remove(.jellyfin)

        guard case .failed(let message) = model.phase else { Issue.record("removal falsely succeeded"); return }
        #expect(message.contains("remains connected"))
        #expect(store.servers.first?.url.host == "kept.local")
        #expect(ServerStore(defaults: defaults, secure: secure).servers.first?.token == "token")

        model.remove(.jellyfin)
        #expect(model.phase == .idle)
        #expect(ServerStore(defaults: defaults, secure: secure).servers.isEmpty)
    }
}
