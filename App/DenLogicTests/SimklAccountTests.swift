import DenKit
import Foundation
import Testing
@testable import Den

/// TRACK-01 — proves SIMKL PIN auth connects + stores the token.
@MainActor
@Suite("SimklAccount (TRACK-01)")
struct SimklAccountTests {
    private struct Route { let match: String; let status: Int; let body: String }
    private struct RouteHTTP: HTTPClient {
        let routes: [Route]
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url?.absoluteString ?? ""
            let route = routes.first { url.contains($0.match) }
            let response = HTTPURLResponse(url: request.url ?? URL(string: "https://x")!,
                                           statusCode: route?.status ?? 200, httpVersion: nil, headerFields: nil)!
            return (Data((route?.body ?? "{}").utf8), response)
        }
    }
    // "/oauth/pin/" (poll) listed first so the pin request ("/oauth/pin?…") falls through to the second.
    private let pin = #"{"result":"OK","user_code":"UC123","verification_url":"https://simkl.com/pin","interval":1,"expires_in":600}"#
    private let token = #"{"result":"OK","access_token":"AT"}"#

    private final class FallibleSecureStore: SecureStore, @unchecked Sendable {
        var readResult: SecureRead
        var acceptsWrites: Bool

        init(read: SecureRead, acceptsWrites: Bool = true) {
            readResult = read
            self.acceptsWrites = acceptsWrites
        }

        func string(for key: SecretKey) -> String? {
            guard case .value(let value) = readResult else { return nil }
            return value
        }

        func read(_ key: SecretKey) -> SecureRead { readResult }

        func set(_ value: String?, for key: SecretKey) -> Bool {
            guard acceptsWrites else { return false }
            readResult = value.map(SecureRead.value) ?? .missing
            return true
        }

        func removeAll() { readResult = .missing }
    }

    @Test("PIN connect stores the access token")
    func test_simkl_connects() async {
        let secure = InMemorySecureStore()
        let account = SimklAccount(
            client: SimklClient(httpClient: RouteHTTP(routes: [
                Route(match: "/users/settings", status: 200,
                      body: #"{"user":{"name":"Viewer"},"account":{"id":42}}"#),
                Route(match: "/oauth/pin/", status: 200, body: token),
                Route(match: "/oauth/pin", status: 200, body: pin),
            ]), clientID: "cid"),
            secure: secure, pollInterval: 0)
        await account.connect()
        #expect(account.phase == .connected)
        #expect(account.isConnected)
        #expect(secure.string(for: .simklAccessToken) == "AT")
        #expect(TrackerIdentity.simkl("AT") == "42")
    }

    @Test("disconnect clears the connection + token")
    func test_simkl_disconnect() {
        let secure = InMemorySecureStore()
        _ = secure.set("AT", for: .simklAccessToken)
        let account = SimklAccount(client: SimklClient(httpClient: RouteHTTP(routes: []), clientID: "c"), secure: secure)
        #expect(account.phase == .checking, "a stored token is a session to verify, not a proven one")
        account.disconnect()
        #expect(!account.isConnected)
        #expect(account.phase == .idle)
        #expect(secure.string(for: .simklAccessToken) == nil)
    }

    @Test("a failed disconnect stays connected and can retry durably")
    func test_simkl_disconnectFailureRetry() {
        let secure = FallibleSecureStore(read: .value("AT"), acceptsWrites: false)
        let account = SimklAccount(
            client: SimklClient(httpClient: RouteHTTP(routes: []), clientID: "c"), secure: secure
        )

        account.disconnect()
        #expect(secure.string(for: .simklAccessToken) == "AT")
        guard case .unverified(let notice) = account.phase else {
            Issue.record("expected reachable failure state"); return
        }
        #expect(notice.contains("Try again"))

        secure.acceptsWrites = true
        account.disconnect()
        #expect(account.phase == .idle)
        let reopened = SimklAccount(
            client: SimklClient(httpClient: RouteHTTP(routes: []), clientID: "c"), secure: secure
        )
        #expect(reopened.phase == .idle)
    }

    @Test("a failed Keychain read is not reported as a missing connection and can recover")
    func test_keychainReadFailurePreservesConnection() async {
        let secure = FallibleSecureStore(read: .failed)
        let account = SimklAccount(
            client: SimklClient(httpClient: RouteHTTP(routes: [
                Route(match: "/sync/activities", status: 200, body: #"{"all":"2026-01-01T00:00:00Z"}"#),
                Route(match: "/users/settings", status: 200,
                      body: #"{"user":{"name":"Viewer"},"account":{"id":42}}"#),
            ]), clientID: "cid"), secure: secure)

        #expect(account.phase == .checking, "unknown Keychain state must not become Not connected")
        await account.verify()
        guard case .unverified(let reason) = account.phase else {
            Issue.record("a failed read should remain a retriable saved connection")
            return
        }
        #expect(reason.contains("Keychain"))

        secure.readResult = .value("AT")
        await account.verify()
        #expect(account.phase == .connected)
    }

    @Test("connect never claims success when the token was not saved")
    func test_tokenWriteFailureDoesNotConnect() async {
        let secure = FallibleSecureStore(read: .missing, acceptsWrites: false)
        let account = SimklAccount(
            client: SimklClient(httpClient: RouteHTTP(routes: [
                Route(match: "/oauth/pin/", status: 200, body: token),
                Route(match: "/oauth/pin", status: 200, body: pin),
            ]), clientID: "cid"), secure: secure, pollInterval: 0)

        await account.connect()

        #expect(!account.isConnected)
        guard case .failed(let reason) = account.phase else {
            Issue.record("a failed token write should be visible")
            return
        }
        #expect(reason.contains("Keychain"))
    }
}
