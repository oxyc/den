import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import DenKit

@MainActor
@Suite("Playback receipt draining")
struct PlaybackReceiptDrainerTests {
    final class Rows: PlaybackReceiptRows, @unchecked Sendable {
        struct State {
            var rows: PlaybackReceiptRowSet
            var durable: [String: ConfigValue]
            var pulls = 0
            var records: [(String, ConfigValue)] = []
            var flushes = 0
            var readbackFailuresRemaining = 0
            var readbacks = 0
        }
        let state: Mutex<State>
        let recordsSuccessfully: Bool

        init(_ rows: PlaybackReceiptRowSet = .init(), recordsSuccessfully: Bool = true,
             readbackFailures: Int = 0) {
            state = Mutex(.init(rows: rows, durable: rows.localApplied,
                                readbackFailuresRemaining: readbackFailures))
            self.recordsSuccessfully = recordsSuccessfully
        }

        func pullToHead() async -> Bool { state.withLock { $0.pulls += 1 }; return true }
        func playbackReceiptRows() async -> PlaybackReceiptRowSet { state.withLock(\.rows) }
        func recordPlaybackReceipt(setting: String, value: ConfigValue, now: Date) async -> Bool {
            guard recordsSuccessfully else { return false }
            state.withLock {
                $0.records.append((setting, value))
                $0.durable[setting] = value
            }
            return true
        }
        func containsPlaybackReceipt(setting: String, value: ConfigValue) async -> Bool {
            state.withLock {
                $0.readbacks += 1
                if $0.readbackFailuresRemaining > 0 {
                    $0.readbackFailuresRemaining -= 1
                    return false
                }
                guard $0.durable[setting] == value else { return false }
                $0.rows.localApplied[setting] = value
                return true
            }
        }
        func flush() async { state.withLock { $0.flushes += 1 } }
    }

    @Test("transport and acknowledgement failures remain explicitly retryable")
    func visibleFailures() async {
        final class FailingEdge: HTTPClient, @unchecked Sendable {
            let drainStatus: Int
            init(drainStatus: Int) { self.drainStatus = drainStatus }
            func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let drain = request.url?.path == "/playback/receipts/drain"
                let body = drain && drainStatus == 200
                    ? try JSONSerialization.data(withJSONObject: ["messages": [["seq": 1, "sealed": "bad"]]])
                    : Data()
                return (body, HTTPURLResponse(url: request.url!, statusCode: drain ? drainStatus : 503,
                                              httpVersion: nil, headerFields: nil)!)
            }
        }
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 5, count: 32)))
        func drainer(_ edge: FailingEdge) -> PlaybackReceiptDrainer {
            PlaybackReceiptDrainer(
                client: AssistantClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys),
                rows: Rows(), effects: Effects(), libraryID: keys.id, device: "0123456789abcdef"
            )
        }

        #expect(await drainer(FailingEdge(drainStatus: 403)).drainOutcome() == .unavailable)
        #expect(await drainer(FailingEdge(drainStatus: 503)).drainOutcome() == .pending(.transport))
        #expect(await drainer(FailingEdge(drainStatus: 200)).drainOutcome() == .pending(.acknowledgement))
    }

    @Test("host state keeps first success quiet and reports recovery only after explicit Retry")
    func recoveryState() {
        #expect(PlaybackReceiptRecoveryState.resolved(.pending(.dropbox), retry: false) == .failed)
        #expect(PlaybackReceiptRecoveryState.resolved(.pending(.persistence), retry: true) == .failed)
        #expect(PlaybackReceiptRecoveryState.resolved(.empty, retry: false) == .idle)
        #expect(PlaybackReceiptRecoveryState.resolved(.empty, retry: true) == .idle)
        #expect(PlaybackReceiptRecoveryState.resolved(.unsupported, retry: true) == .idle)
        #expect(PlaybackReceiptRecoveryState.resolved(.rejected, retry: true) == .idle)
        #expect(PlaybackReceiptRecoveryState.resolved(.unavailable, retry: true) == .idle)
        #expect(PlaybackReceiptRecoveryState.resolved(.alreadyApplied, retry: false) == .idle)
        #expect(PlaybackReceiptRecoveryState.resolved(.completed, retry: false) == .idle)
        #expect(PlaybackReceiptRecoveryState.resolved(.alreadyApplied, retry: true) == .recovered)
        #expect(PlaybackReceiptRecoveryState.resolved(.completed, retry: true) == .recovered)
        #expect(PlaybackReceiptRecoveryState.resolved(.cancelled, retry: true) == .idle)
    }

    final class Effects: PlaybackReceiptEffects, @unchecked Sendable {
        let calls = Mutex(0)
        func apply(_ receipt: PlaybackReceiptEffect) async -> Bool {
            calls.withLock { $0 += 1 }
            return true
        }
    }

    final class Edge: HTTPClient, @unchecked Sendable {
        let acks = Mutex<[Int]>([])
        let onDrain: @Sendable () -> Void
        let sealed: String

        init(sealed: String = "not-a-receipt", onDrain: @escaping @Sendable () -> Void = {}) {
            self.sealed = sealed
            self.onDrain = onDrain
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let body: Data
            if request.url?.path == "/playback/receipts/drain" {
                onDrain()
                body = try JSONSerialization.data(withJSONObject: [
                    "messages": [["seq": 1, "sealed": sealed]],
                ])
            } else {
                let decoded = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Int]
                if let seq = decoded?["upTo"] { acks.withLock { $0.append(seq) } }
                body = Data("{}".utf8)
            }
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                          headerFields: nil)!)
        }
    }

    @Test("local persistence and durable readback failures stay pending and unacknowledged")
    @available(macOS 26.0, iOS 26.0, tvOS 26.0, *)
    func localPersistenceFailures() async throws {
        let fixture = try receiptFixture()
        func outcome(rows: Rows) async -> (PlaybackReceiptDrainOutcome, [Int]) {
            let edge = Edge(sealed: fixture.sealed)
            let drainer = PlaybackReceiptDrainer(
                client: AssistantClient(
                    http: edge, baseURL: URL(string: "https://edge.example")!, keys: fixture.keys
                ),
                rows: rows, effects: Effects(), libraryID: fixture.keys.id, device: "0123456789abcdef"
            )
            return (await drainer.drainOutcome(), edge.acks.withLock { $0 })
        }

        let refused = await outcome(rows: Rows(fixture.rows, recordsSuccessfully: false))
        #expect(refused.0 == .pending(.persistence))
        #expect(refused.1.isEmpty)
        let unreadable = await outcome(rows: Rows(fixture.rows, readbackFailures: 1))
        #expect(unreadable.0 == .pending(.durableReadback))
        #expect(unreadable.1.isEmpty)
    }

    @Test("retry repeats the exact durable read before acknowledgement")
    @available(macOS 26.0, iOS 26.0, tvOS 26.0, *)
    func retryRepeatsDurableReadback() async throws {
        let fixture = try receiptFixture()
        let rows = Rows(fixture.rows, readbackFailures: 1)
        let edge = Edge(sealed: fixture.sealed)
        let drainer = PlaybackReceiptDrainer(
            client: AssistantClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: fixture.keys),
            rows: rows, effects: Effects(), libraryID: fixture.keys.id, device: "0123456789abcdef"
        )

        #expect(await drainer.drainOutcome() == .pending(.durableReadback))
        #expect(edge.acks.withLock { $0 }.isEmpty)
        #expect(await drainer.drainOutcome(retry: true) == .completed)
        #expect(edge.acks.withLock { $0 } == [1])
        #expect(rows.state.withLock { $0.readbacks == 2 && $0.records.count == 2 },
                "retry must reapply and repeat the exact durable read, not trust an optimistic replay marker")
    }

    @available(macOS 26.0, iOS 26.0, tvOS 26.0, *)
    private func receiptFixture() throws -> (keys: LibraryWire.Keys, rows: PlaybackReceiptRowSet, sealed: String) {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 4, count: 32)))
        let dropbox = try XWingMLKEM768X25519.PrivateKey.generate()
        let kid = SHA256.hash(data: dropbox.publicKey.rawRepresentation).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
        let base64url: (Data) -> String = {
            $0.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let stamp = WireStamp(t: Int64(Date().timeIntervalSince1970 * 1_000), c: 0, d: "0123456789abcdef")
        let assistant = SettingsRow(
            schema: 2, name: "assistant",
            values: ["dropbox.\(kid)": WireStamped(.string(base64url(dropbox.seedRepresentation)), at: stamp)]
        )
        let receiptID = SHA256.hash(data: Data("persistence-failure".utf8)).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let plain = try JSONSerialization.data(withJSONObject: [
            "v": 1, "library": keys.id, "kid": kid, "id": receiptID,
            "title": ["type": "movie", "id": 550], "positionSeconds": 3_500,
            "durationSeconds": 3_600, "completed": true, "endedAt": now - 1_000,
            "expiresAt": now + 86_400_000,
        ], options: [.sortedKeys, .withoutEscapingSlashes])
        var sender = try HPKE.Sender(
            recipientKey: dropbox.publicKey,
            ciphersuite: .XWingMLKEM768X25519_SHA256_AES_GCM_256,
            info: Data("den/playback-receipt/v1".utf8)
        )
        let sealed = try sender.seal(plain, authenticating: Data(keys.id.utf8))
        return (keys, .init(assistant: assistant), base64url(sender.encapsulatedKey + sealed))
    }

    @Test("a response for replaced authority cannot touch rows, effects, or acknowledgement")
    func replacedAuthority() async {
        let current = Mutex(true)
        let rows = Rows()
        let effects = Effects()
        let edge = Edge(onDrain: { current.withLock { $0 = false } })
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 8, count: 32)))
        let drainer = PlaybackReceiptDrainer(
            client: AssistantClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys),
            rows: rows, effects: effects, libraryID: keys.id, device: "0123456789abcdef",
            isCurrent: { current.withLock { $0 } }
        )

        #expect(await drainer.drain() == false)
        #expect(effects.calls.withLock { $0 } == 0)
        #expect(rows.state.withLock { $0.pulls == 0 && $0.records.isEmpty && $0.flushes == 0 })
        #expect(edge.acks.withLock { $0 }.isEmpty)
    }

    @Test("a cancelled response cannot touch rows, effects, or acknowledgement")
    func cancelledResponse() async {
        let rows = Rows()
        let effects = Effects()
        let edge = Edge(onDrain: { withUnsafeCurrentTask { $0?.cancel() } })
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 7, count: 32)))
        let drainer = PlaybackReceiptDrainer(
            client: AssistantClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys),
            rows: rows, effects: effects, libraryID: keys.id, device: "0123456789abcdef"
        )

        let cancelled = Task { await drainer.drain() }
        #expect(await cancelled.value == false)
        #expect(effects.calls.withLock { $0 } == 0)
        #expect(rows.state.withLock { $0.pulls == 0 && $0.records.isEmpty && $0.flushes == 0 })
        #expect(edge.acks.withLock { $0 }.isEmpty)
    }

    @Test("the replay record survives a library-log relaunch")
    func durableReplayRecord() async throws {
        let path = NSTemporaryDirectory() + "playback-receipt-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let edge = Edge()
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 6, count: 32)))
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        let first = try LibraryLog(store: InMemoryLibraryStore(), client: client, keys: keys,
                                   device: "0123456789abcdef", statePath: path)

        #expect(await first.recordPlaybackReceipt(
            setting: "receipt", value: .bool(true), now: Date(timeIntervalSince1970: 1_000)
        ))
        let relaunched = try LibraryLog(store: InMemoryLibraryStore(), client: client, keys: keys,
                                        device: "0123456789abcdef", statePath: path)
        #expect(await relaunched.playbackReceiptRows().localApplied["receipt"] == .bool(true))
    }

    @Test("malformed opaque entries are harmless and acknowledged")
    func malformed() async {
        let rows = Rows()
        let effects = Effects()
        let edge = Edge()
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32)))
        let drainer = PlaybackReceiptDrainer(
            client: AssistantClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys),
            rows: rows, effects: effects, libraryID: keys.id, device: "0123456789abcdef"
        )

        #expect(await drainer.drainOutcome(retry: true) == .rejected)
        #expect(PlaybackReceiptRecoveryState.resolved(.rejected, retry: true) == .idle)
        #expect(effects.calls.withLock { $0 } == 0)
        #expect(rows.state.withLock { $0.records.isEmpty && $0.flushes == 0 && $0.pulls == 1 })
        #expect(edge.acks.withLock { $0 } == [1])
    }

    @Test("a split household reads its key from Household and records replay state in Owner")
    func splitRows() async {
        let assistant = SettingsRow(schema: 2, name: "assistant", values: [:])
        let applied = SettingsRow(schema: 2, name: "playback-receipts-applied", values: [:])
        let household = Rows(.init(assistant: assistant))
        let owner = Rows(.init(applied: applied, localApplied: ["receipt": .bool(true)]))
        let split = SplitHouseholdPlaybackReceiptRows(household: household, owner: owner)

        #expect(await split.pullToHead())
        let combined = await split.playbackReceiptRows()
        #expect(combined.assistant == assistant)
        #expect(combined.applied == applied)
        #expect(combined.localApplied == ["receipt": .bool(true)])
        #expect(await split.recordPlaybackReceipt(setting: "next", value: .bool(true), now: Date()))
        await split.flush()
        #expect(household.state.withLock { $0.records.isEmpty && $0.flushes == 0 })
        #expect(owner.state.withLock { $0.records.count == 1 && $0.flushes == 1 })
    }
}
