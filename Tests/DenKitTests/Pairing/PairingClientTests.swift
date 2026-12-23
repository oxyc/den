import Foundation
import Synchronization
import Testing
@testable import DenKit

/// den-edge's `/pair` routes in memory, with a joiner behind them: `join` writes its `a`, and it answers the host's
/// `b` with `c` — or, when `b` doesn't check out, ends the session as a real joiner does.
final class FakePairRelay: HTTPClient, @unchecked Sendable {
    struct State {
        var sid = ""
        var slots: [String: Data] = [:]
        var gone = false
        var joiner: Pairing.Joiner?
        var joined: Pairing.Joined?
        var tamperWithC = false
    }
    let state = Mutex(State())

    /// Join the session the host opened, typing `code`.
    func join(_ code: Pairing.Code, label: String = "Mac · Chrome") {
        state.withLock { state in
            let joiner = Pairing.Joiner(secret: code.secret, sid: LibraryWire.fromHex(state.sid) ?? Data(), label: label)
            state.joiner = joiner
            state.slots["a"] = joiner.message
        }
    }

    /// What the joiner opened from the host's handover.
    var handover: Pairing.Handover? {
        state.withLock { state in state.slots["d"].flatMap { state.joined?.open($0) } }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let parts = url.path.split(separator: "/").map(String.init)
        let (status, body): (Int, [String: String]) = state.withLock { state in
            if parts == ["pair", "new"] {
                let sent = try? JSONDecoder().decode([String: String].self, from: request.httpBody ?? Data())
                state.sid = sent?["sid"] ?? ""
                return (200, ["nameplate": "ABCD"])
            }
            if request.httpMethod == "DELETE" {
                state.gone = true
                return (200, [:])
            }
            guard !state.gone, parts.count == 3 else { return (410, ["error": "expired_or_unknown"]) }
            let slot = parts[2]
            if request.httpMethod == "PUT" {
                let sent = try? JSONDecoder().decode([String: String].self, from: request.httpBody ?? Data())
                guard let message = sent?["m"].flatMap(LibraryWire.fromBase64url) else { return (400, [:]) }
                state.slots[slot] = message
                if slot == "b" {
                    state.joined = state.joiner?.finish(message)
                    guard var c = state.joined?.message else {
                        state.gone = true
                        return (200, [:])
                    }
                    if state.tamperWithC { c[0] ^= 1 }
                    state.slots["c"] = c
                }
                return (200, [:])
            }
            guard let message = state.slots[slot] else { return (202, ["status": "pending"]) }
            return (200, ["m": LibraryWire.base64url(message)])
        }
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (try JSONEncoder().encode(body), response)
    }
}

/// den-edge's `/pair` routes with a host behind them: a TV showing `code` answers `a` with `b`, and hands over once
/// `c` checks out — if its user allows the joiner.
final class FakePairHost: HTTPClient, @unchecked Sendable {
    struct State {
        var opened = false
        var gone = false
        var host: Pairing.Host?
        var slots: [String: Data] = [:]
        var allowed: String?
    }
    static let code = Pairing.Code(nameplate: "ABCD", secret: "EFGHJKLM")
    let sid = Data(repeating: 9, count: 16)
    let handover = Pairing.Handover(host: "Living room", linkKey: Data(repeating: 1, count: 32),
                                    libraryKey: Data(repeating: 7, count: 32))
    let allows: Bool
    let state = Mutex(State())

    init(allows: Bool = true) { self.allows = allows }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let parts = url.path.split(separator: "/").map(String.init)
        let sent = try? JSONDecoder().decode([String: String].self, from: request.httpBody ?? Data())
        let (status, body): (Int, [String: String]) = state.withLock { state in
            if parts == ["pair", "open"] {
                guard sent?["nameplate"] == Self.code.nameplate else { return (410, ["error": "expired_or_unknown"]) }
                guard !state.opened else { return (409, ["error": "already_opened"]) }
                state.opened = true
                return (200, ["sid": LibraryWire.hex(sid)])
            }
            if request.httpMethod == "DELETE" {
                state.gone = true
                return (200, [:])
            }
            guard !state.gone, parts.count == 3 else { return (410, ["error": "expired_or_unknown"]) }
            let slot = parts[2]
            guard request.httpMethod == "PUT" else {
                guard let message = state.slots[slot] else { return (202, ["status": "pending"]) }
                return (200, ["m": LibraryWire.base64url(message)])
            }
            guard let message = sent?["m"].flatMap(LibraryWire.fromBase64url) else { return (400, [:]) }
            answer(slot, message, &state)
            return (200, [:])
        }
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (try JSONEncoder().encode(body), response)
    }

    /// The host's side: `b` for the joiner's `a`, and the handover for a `c` that checks out — if it allows.
    private func answer(_ slot: String, _ message: Data, _ state: inout State) {
        state.slots[slot] = message
        if slot == "a" {
            state.host = Pairing.Host(secret: Self.code.secret, sid: sid, label: handover.host, a: message)
            state.slots["b"] = state.host?.message
        } else if slot == "c", let host = state.host, host.confirm(message), allows {
            state.allowed = host.joiner
            state.slots["d"] = try? host.seal(handover)
        } else if slot == "c" {
            state.gone = true
        }
    }
}

@Suite("PairingClient: this TV joining another device's library")
struct PairingJoinTests {
    private func join(_ relay: FakePairHost, typing: String = "abcd efgh-jklm") async throws -> PairingClient.JoinOutcome {
        try await PairingClient(http: relay, baseURL: URL(string: "https://edge.example")!, pollInterval: .zero)
            .join(code: typing, label: "Bedroom TV")
    }

    @Test("a joiner the host allows gets its handover, under the name it gave")
    func test_joined() async throws {
        let relay = FakePairHost()
        #expect(try await join(relay) == .joined(relay.handover))
        #expect(relay.state.withLock { $0.allowed } == "Bedroom TV")
    }

    @Test("a wrong secret or a declined prompt fails, and the session is ended")
    func test_failed() async throws {
        let mistyped = FakePairHost()
        #expect(try await join(mistyped, typing: "ABCD-EFGH-JKLN") == .failed)
        #expect(mistyped.state.withLock { $0.gone && $0.slots["c"] == nil })
        let declined = FakePairHost(allows: false)
        #expect(try await join(declined) == .failed)
        #expect(declined.state.withLock { $0.gone && $0.slots["d"] == nil })
    }

    @Test("a code that isn't whole, isn't open, or was opened first is refused before any key work")
    func test_refused() async throws {
        let relay = FakePairHost()
        #expect(try await join(relay, typing: "ABCD-EFGH") == .mistyped)
        #expect(try await join(relay, typing: "WXYZ-EFGH-JKLM") == .expired)
        relay.state.withLock { $0.opened = true }
        #expect(try await join(relay) == .claimed)
    }
}

@Suite("PairingClient: this TV hosting a pairing")
struct PairingClientTests {
    private let base = URL(string: "https://edge.example")!
    private let libraryKey = Data(repeating: 7, count: 32)

    private func host(_ relay: FakePairRelay, join: Bool = true, typing: String? = nil,
                      approve: Bool = true) async throws -> PairingClient.Outcome {
        try await PairingClient(http: relay, baseURL: base, pollInterval: .zero).host(
            label: "Living room", libraryKey: libraryKey,
            showCode: { code in
                guard join else { return relay.state.withLock { $0.gone = true } }
                relay.join(typing.flatMap(Pairing.parseCode) ?? code)
            },
            approve: { device in approve && device == "Mac · Chrome" })
    }

    @Test("a joiner the user allows gets the library key and a link key; the TV files it under the credential")
    func test_linked() async throws {
        let relay = FakePairRelay()
        let outcome = try await host(relay)
        let handover = try #require(relay.handover)
        #expect(handover.host == "Living room" && handover.libraryKey == libraryKey)
        #expect(outcome == .linked(credential: Pairing.linkCredential(handover.linkKey), device: "Mac · Chrome",
                                   linkKey: handover.linkKey))
    }

    @Test("the authenticated handover carries only an exact stamp id")
    func test_hostDeviceIdentity() async throws {
        let relay = FakePairRelay()
        let id = "0011223344556677"
        _ = try await PairingClient(http: relay, baseURL: base, pollInterval: .zero).host(
            label: "Living room", deviceID: id, libraryKey: libraryKey,
            showCode: { relay.join($0) }, approve: { _ in true })
        #expect(relay.handover?.hostDeviceId == id)

        await #expect(throws: PairingClient.PairingClientError.badResponse) {
            _ = try await PairingClient(http: FakePairRelay(), baseURL: base, pollInterval: .zero).host(
                label: "Living room", deviceID: "BAD", libraryKey: libraryKey,
                showCode: { _ in }, approve: { _ in true })
        }
    }

    @Test("declining ends the session, and nothing is handed over")
    func test_declined() async throws {
        let relay = FakePairRelay()
        #expect(try await host(relay, approve: false) == .declined)
        #expect(relay.state.withLock { $0.gone && $0.slots["d"] == nil })
    }

    @Test("a wrong code fails on both sides without the user being asked")
    func test_wrongCode() async throws {
        let relay = FakePairRelay()
        #expect(try await host(relay, typing: "ABCD-EFGH-JKLM", approve: true) == .failed)
        #expect(relay.state.withLock { $0.slots["d"] == nil })
    }

    @Test("a joiner whose confirmation doesn't check out is refused, and the session ended")
    func test_badConfirmation() async throws {
        let relay = FakePairRelay()
        relay.state.withLock { $0.tamperWithC = true }
        #expect(try await host(relay) == .failed)
        #expect(relay.state.withLock { $0.gone && $0.slots["d"] == nil })
    }

    @Test("a session den-edge ended before anyone joined is expired")
    func test_expired() async throws {
        #expect(try await host(FakePairRelay(), join: false) == .expired)
    }
}
