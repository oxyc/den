import DenKit
import CryptoKit
import Foundation
import Synchronization
import Testing

@Suite("Legacy library move journal")
struct LegacyLibraryMoveJournalTests {
    private final class UpgradeHTTP: HTTPClient, @unchecked Sendable {
        let minimum: Int?
        init(minimum: Int? = nil) { self.minimum = minimum }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let headers = minimum.map { ["x-den-wire-min": String($0)] }
            return (Data(), HTTPURLResponse(
                url: request.url!, statusCode: 426, httpVersion: nil, headerFields: headers
            )!)
        }
    }

    private final class CleanupUpgradeHTTP: HTTPClient, @unchecked Sendable {
        let sourceID: String
        let destinationID: String
        let requests = Mutex<[String]>([])

        init(sourceID: String, destinationID: String) {
            self.sourceID = sourceID
            self.destinationID = destinationID
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let path = request.url!.path
            requests.withLock { $0.append("\(request.httpMethod ?? "GET") \(path)") }
            let status: Int
            let body: String
            if path.contains("/lib/\(sourceID)/") {
                status = 500
                body = #"{"error":"unavailable"}"#
            } else if path.contains("/lib/\(destinationID)/changes"),
                      requests.withLock({ $0.filter { $0.contains("/lib/\(destinationID)/changes") }.count }) == 1 {
                status = 404
                body = "{}"
            } else {
                status = 426
                body = ""
            }
            return (Data(body.utf8), HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil,
                headerFields: nil
            )!)
        }
    }

    private actor KeyStore: ProfileKeyResetHouseholdKeyStore {
        var key: Data?
        init(_ key: Data?) { self.key = key }
        func readHouseholdKey() -> Data? { key }
        func installHouseholdKey(_ successor: Data, replacing expectedOld: Data) throws {
            if key == successor { return }
            guard key == expectedOld else { throw ProfileKeyResetHouseholdKeyError.currentKeyChanged }
            key = successor
        }
        func householdKeyIsInstalled(_ expected: Data) -> Bool { key == expected }
    }

    private final class RefusingDeleteStore: SecureStore, @unchecked Sendable {
        let backing: InMemorySecureStore
        let refused: SecretKey
        init(_ seed: [SecretKey: String], refused: SecretKey) {
            backing = InMemorySecureStore(seed)
            self.refused = refused
        }
        func string(for key: SecretKey) -> String? { backing.string(for: key) }
        func read(_ key: SecretKey) -> SecureRead { backing.read(key) }
        func set(_ value: String?, for key: SecretKey) -> Bool {
            if key == refused, value == nil { return false }
            return backing.set(value, for: key)
        }
        func insertIfMissing(_ value: String, for key: SecretKey) -> SecureInsert {
            backing.insertIfMissing(value, for: key)
        }
        func removeAll() { backing.removeAll() }
    }

    @Test("keeps the tvOS journal shape and separates pending from held")
    func roundTrip() throws {
        let secure = InMemorySecureStore()
        let journal = LegacyLibraryMoveJournal(secure: secure)
        let move = LegacyLibraryMove(from: "old", to: "new", joining: false)

        #expect(journal.keepPending(move))
        let json = try #require(secure.string(for: .libraryKeyPending))
        #expect(json.contains("\"from\":\"old\""))
        #expect(json.contains("\"to\":\"new\""))
        #expect(journal.pending() == move)
        #expect(journal.hasPending)

        #expect(journal.keepHeld([move]))
        #expect(journal.held() == [move])
        #expect(journal.hasHeld)
        #expect(journal.keepPending(nil))
        #expect(!journal.hasPending && journal.hasHeld)
    }

    @Test("corrupt pending and held credentials remain present and block destructive actions")
    func corruptStateFailsClosed() {
        let secure = InMemorySecureStore([.libraryKeyPending: "not-json", .libraryKeyHeld: "not-json"])
        let journal = LegacyLibraryMoveJournal(secure: secure)

        guard case .unreadable = journal.pendingState() else {
            Issue.record("corrupt pending state was not reported unreadable")
            return
        }
        guard case .unreadable = journal.heldState() else {
            Issue.record("corrupt held state was not reported unreadable")
            return
        }
        #expect(journal.hasPending && journal.hasHeld)
        #expect(secure.string(for: .libraryKeyPending) == "not-json")
        #expect(secure.string(for: .libraryKeyHeld) == "not-json")
    }

    @MainActor
    @Test("an already-installed held successor clears its journal without a self-merge")
    func installedHeldSuccessorIsIdempotent() async throws {
        let old = Data(repeating: 1, count: 32)
        let successor = Data(repeating: 2, count: 32)
        let move = LegacyLibraryMove(
            from: old.base64EncodedString(), to: successor.base64EncodedString(), joining: false
        )
        let secure = InMemorySecureStore()
        let journal = LegacyLibraryMoveJournal(secure: secure)
        #expect(journal.keepHeld([move]))
        let http = MockHTTPClient()
        let coordinator = coordinator(http: http, keys: KeyStore(successor), journal: journal)

        #expect(await coordinator.adoptLatestHeld() == .adopted)
        #expect(!journal.hasHeld)
        #expect(http.requestCount == 0, "an installed successor needs no standing check or self-merge")
    }

    @MainActor
    @Test("held adoption reports failure and preserves the credential when journal deletion fails")
    func heldClearFailureIsNotSuccess() async throws {
        let old = Data(repeating: 3, count: 32)
        let successor = Data(repeating: 4, count: 32)
        let move = LegacyLibraryMove(
            from: old.base64EncodedString(), to: successor.base64EncodedString(), joining: false
        )
        let encoded = String(decoding: try JSONEncoder().encode([move]), as: UTF8.self)
        let secure = RefusingDeleteStore([.libraryKeyHeld: encoded], refused: .libraryKeyHeld)
        let journal = LegacyLibraryMoveJournal(secure: secure)
        let coordinator = coordinator(http: MockHTTPClient(), keys: KeyStore(successor), journal: journal)

        #expect(await coordinator.adoptLatestHeld() == .failed)
        #expect(journal.held() == [move])
        #expect(journal.hasHeld)
    }

    @MainActor
    @Test("settling an installed successor only clears the matching pending transaction")
    func installedPendingSuccessorIsIdempotent() async throws {
        let old = Data(repeating: 5, count: 32)
        let successor = Data(repeating: 6, count: 32)
        let move = LegacyLibraryMove(
            from: old.base64EncodedString(), to: successor.base64EncodedString(), joining: false
        )
        let secure = InMemorySecureStore()
        let journal = LegacyLibraryMoveJournal(secure: secure)
        #expect(journal.keepPending(move))
        let successorID = LibraryWire.Keys(libraryKey: SymmetricKey(data: successor)).id
        let named = LibraryLog.successorTag(successorID)
        let http = MockHTTPClient().setFallback(.json("{\"error\":\"library_moved\",\"successor\":\"\(named)\"}", status: 410))
        let coordinator = coordinator(http: http, keys: KeyStore(successor), journal: journal)

        #expect(await coordinator.settlePending() == .adopted)
        #expect(!journal.hasPending)
        #expect(http.requestCount == 1, "settlement must not open and merge the successor into itself")
    }

    @MainActor
    @Test("an installed successor stays pending when its journal cannot be cleared")
    func pendingClearFailureIsNotSuccess() async throws {
        let old = Data(repeating: 7, count: 32)
        let successor = Data(repeating: 8, count: 32)
        let move = LegacyLibraryMove(
            from: old.base64EncodedString(), to: successor.base64EncodedString(), joining: false
        )
        let encoded = String(decoding: try JSONEncoder().encode(move), as: UTF8.self)
        let secure = RefusingDeleteStore([.libraryKeyPending: encoded], refused: .libraryKeyPending)
        let journal = LegacyLibraryMoveJournal(secure: secure)
        let successorID = LibraryWire.Keys(libraryKey: SymmetricKey(data: successor)).id
        let named = LibraryLog.successorTag(successorID)
        let http = MockHTTPClient().setFallback(.json("{\"successor\":\"\(named)\"}", status: 410))
        let coordinator = coordinator(http: http, keys: KeyStore(successor), journal: journal)

        #expect(await coordinator.settlePending() == .stillPending)
        #expect(journal.pending() == move)
        #expect(journal.hasPending)
        #expect(http.requestCount == 1)
    }

    @MainActor
    @Test("destination readiness promotes a bodyless 426 from its scratch log")
    func destinationReadinessPromotesUpgrade() async throws {
        let old = Data(repeating: 9, count: 32)
        let successor = Data(repeating: 10, count: 32)
        let http = UpgradeHTTP()
        let source = try scratchLog(key: old, http: http)
        let observed = Mutex<Int??>(nil)
        let coordinator = LegacyLibraryMoveCoordinator(
            http: http, edgeURL: URL(string: "https://edge.invalid")!, deviceID: "test-device",
            localDeviceIDs: ["test-device"], scratchStateAvailable: true,
            keyStore: KeyStore(old), journal: LegacyLibraryMoveJournal(secure: InMemorySecureStore()),
            synchronize: {}, openCurrentLog: { source },
            promotionOwner: { (LibraryWire.Keys(libraryKey: SymmetricKey(data: old)).id, "test") },
            rememberUpdateRequired: { _, _, minimum in observed.withLock { $0 = .some(minimum) } }
        )

        #expect(await coordinator.move(
            from: old.base64EncodedString(), to: successor.base64EncodedString(), joining: false
        ) == false)
        #expect(observed.withLock { $0 } != nil)
    }

    @MainActor
    @Test("pending settlement promotes a header-only 426 from its scratch source")
    func pendingSettlementPromotesUpgrade() async throws {
        let old = Data(repeating: 11, count: 32)
        let successor = Data(repeating: 12, count: 32)
        let journal = LegacyLibraryMoveJournal(secure: InMemorySecureStore())
        #expect(journal.keepPending(.init(
            from: old.base64EncodedString(), to: successor.base64EncodedString(), joining: false
        )))
        let observed = Mutex<Int??>(nil)
        let coordinator = LegacyLibraryMoveCoordinator(
            http: UpgradeHTTP(minimum: 7), edgeURL: URL(string: "https://edge.invalid")!,
            deviceID: "test-device", localDeviceIDs: ["test-device"], scratchStateAvailable: true,
            keyStore: KeyStore(old), journal: journal, synchronize: {}, openCurrentLog: { nil },
            promotionOwner: { (LibraryWire.Keys(libraryKey: SymmetricKey(data: old)).id, "test") },
            rememberUpdateRequired: { _, _, minimum in observed.withLock { $0 = .some(minimum) } }
        )

        #expect(await coordinator.settlePending() == .stillPending)
        #expect(observed.withLock { $0 } == .some(7))
        #expect(journal.hasPending)
    }

    @MainActor
    @Test("abandoning a provisional library promotes its cleanup 426 before discarding the journal")
    func provisionalCleanupPromotesUpgrade() async throws {
        let old = Data(repeating: 13, count: 32)
        let successor = Data(repeating: 14, count: 32)
        let oldKeys = LibraryWire.Keys(libraryKey: SymmetricKey(data: old))
        let successorKeys = LibraryWire.Keys(libraryKey: SymmetricKey(data: successor))
        let http = CleanupUpgradeHTTP(sourceID: oldKeys.id, destinationID: successorKeys.id)
        let source = try scratchLog(key: old, http: http)
        let journal = LegacyLibraryMoveJournal(secure: InMemorySecureStore())
        let observed = Mutex<(String, String)?>(nil)
        let coordinator = LegacyLibraryMoveCoordinator(
            http: http, edgeURL: URL(string: "https://edge.invalid")!, deviceID: "test-device",
            localDeviceIDs: ["test-device"], scratchStateAvailable: true,
            keyStore: KeyStore(old), journal: journal, synchronize: {}, openCurrentLog: { source },
            promotionOwner: { (oldKeys.id, "owner-generation") },
            rememberUpdateRequired: { libraryID, authority, _ in
                observed.withLock { $0 = (libraryID, authority) }
            }
        )

        #expect(await coordinator.move(
            from: old.base64EncodedString(), to: successor.base64EncodedString(), joining: false
        ) == false)
        #expect(observed.withLock { $0?.0 } == oldKeys.id)
        #expect(observed.withLock { $0?.1 } == "owner-generation")
        #expect(!journal.hasPending)
    }

    @MainActor
    private func coordinator(http: MockHTTPClient, keys: KeyStore, journal: LegacyLibraryMoveJournal)
        -> LegacyLibraryMoveCoordinator {
        LegacyLibraryMoveCoordinator(
            http: http, edgeURL: URL(string: "https://edge.invalid")!, deviceID: "test-device",
            localDeviceIDs: ["test-device"], scratchStateAvailable: true,
            keyStore: keys, journal: journal, synchronize: {}, openCurrentLog: { nil }
        )
    }

    private func scratchLog(key: Data, http: any HTTPClient) throws -> LibraryLog {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: key))
        return try LibraryLog(
            store: InMemoryLibraryStore(), client: LibraryLogClient(
                http: http, baseURL: URL(string: "https://edge.invalid")!, keys: keys
            ), keys: keys, device: "test-device", statePath: ":memory:"
        )
    }
}
