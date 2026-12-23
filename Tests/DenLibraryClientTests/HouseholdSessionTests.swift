import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@Suite("Mobile household session")
struct HouseholdSessionTests {
    private let link = Data(repeating: 0x11, count: 32)
    private let library = Data(repeating: 0x22, count: 32)

    @Test("the complete handover round-trips through one secure item")
    func roundTrip() throws {
        let secure = InMemorySecureStore()
        let store = HouseholdSessionStore(secure: secure)
        let session = try #require(HouseholdSession(
            host: " Living room\n", hostDeviceID: "0123456789abcdef",
            linkKey: link, libraryKey: library
        ))

        #expect(store.save(session))
        #expect(store.load() == .session(session))
        #expect(session.pairedHost == "Living room")
        let credential = try #require(session.inboxCredential)
        #expect(credential.count == 48)

        let encoded = try #require(secure.string(for: .mobileHouseholdSession))
        #expect(encoded.contains("linkKey") && encoded.contains("libraryKey"))
        #expect(!encoded.contains(credential), "derived credentials are not persisted beside the roots")
    }

    @Test("recovered access round-trips without inventing pairing state")
    func recoveredRoundTrip() throws {
        let secure = InMemorySecureStore()
        let store = HouseholdSessionStore(secure: secure)
        let session = try #require(HouseholdSession(recoveredLibraryKey: library))

        #expect(store.save(session))
        #expect(store.load() == .session(session))
        #expect(session.origin == .recovered)
        #expect(session.pairedHost == nil)
        #expect(session.hostDeviceID == nil)
        #expect(session.inboxCredential == nil)

        let encoded = try #require(secure.string(for: .mobileHouseholdSession))
        #expect(encoded.contains(#""origin":"recovered""#))
        #expect(!encoded.contains("linkKey") && !encoded.contains("hostDeviceID"))
    }

    @Test("rotated access round-trips without retaining retired pairing provenance")
    func rotatedRoundTrip() throws {
        let secure = InMemorySecureStore()
        let store = HouseholdSessionStore(secure: secure)
        let session = try #require(HouseholdSession(rotatedLibraryKey: library))

        #expect(store.save(session))
        #expect(HouseholdSessionStore(secure: secure).load() == .session(session))
        #expect(session.origin == .rotatedOnDevice)
        #expect(session.pairedHost == nil)
        #expect(session.hostDeviceID == nil)
        #expect(session.inboxCredential == nil)

        let encoded = try #require(secure.string(for: .mobileHouseholdSession))
        #expect(encoded.contains(#""version":3"#))
        #expect(encoded.contains(#""origin":"rotatedOnDevice""#))
        #expect(!encoded.contains("linkKey") && !encoded.contains("hostDeviceID"))
    }

    @Test("version one pairing sessions migrate without changing their capability")
    func versionOneMigration() throws {
        let encoded = """
        {"version":1,"host":"Living room","hostDeviceID":"0123456789abcdef",\
        "linkKey":"\(link.base64EncodedString())","libraryKey":"\(library.base64EncodedString())"}
        """
        let session = try JSONDecoder().decode(HouseholdSession.self, from: Data(encoded.utf8))
        #expect(session.pairedHost == "Living room")
        #expect(session.hostDeviceID == "0123456789abcdef")
        #expect(session.libraryKey == library)
        #expect(session.inboxCredential == Pairing.linkCredential(link))
    }

    @Test("version two paired and recovered sessions migrate to the current encoding")
    func versionTwoMigration() throws {
        let pairedJSON = """
        {"version":2,"origin":"paired","host":"Living room","hostDeviceID":"0123456789abcdef",\
        "linkKey":"\(link.base64EncodedString())","libraryKey":"\(library.base64EncodedString())"}
        """
        let recoveredJSON = """
        {"version":2,"origin":"recovered","libraryKey":"\(library.base64EncodedString())"}
        """

        let paired = try JSONDecoder().decode(HouseholdSession.self, from: Data(pairedJSON.utf8))
        let recovered = try JSONDecoder().decode(HouseholdSession.self, from: Data(recoveredJSON.utf8))
        #expect(paired.pairedHost == "Living room")
        #expect(recovered.origin == .recovered)
        #expect(String(decoding: try JSONEncoder().encode(paired), as: UTF8.self).contains(#""version":3"#))
        #expect(String(decoding: try JSONEncoder().encode(recovered), as: UTF8.self).contains(#""version":3"#))

        let invalidRotatedV2 = """
        {"version":2,"origin":"rotatedOnDevice","libraryKey":"\(library.base64EncodedString())"}
        """
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(HouseholdSession.self, from: Data(invalidRotatedV2.utf8))
        }

        let rotatedWithRetiredProvenance = """
        {"version":3,"origin":"rotatedOnDevice","host":"Old TV",\
        "linkKey":"\(link.base64EncodedString())","libraryKey":"\(library.base64EncodedString())"}
        """
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(HouseholdSession.self, from: Data(rotatedWithRetiredProvenance.utf8))
        }
    }

    @Test("paired, recovered, and already-rotated sessions can adopt an exact successor")
    func exactSessionReplacementTransitions() throws {
        let paired = try #require(HouseholdSession(
            host: "Living room", hostDeviceID: "0123456789abcdef", linkKey: link, libraryKey: library
        ))
        let recovered = try #require(HouseholdSession(recoveredLibraryKey: library))
        let rotated = try #require(HouseholdSession(rotatedLibraryKey: library))
        let sources = [paired, recovered, rotated]

        for (offset, source) in sources.enumerated() {
            let secure = InMemorySecureStore()
            let store = HouseholdSessionStore(secure: secure)
            let successor = try #require(HouseholdSession(
                rotatedLibraryKey: Data(repeating: UInt8(0x30 + offset), count: 32)
            ))
            #expect(store.save(source))
            #expect(store.replace(expected: source, with: successor) == .replaced(successor))
            #expect(HouseholdSessionStore(secure: secure).load() == .session(successor),
                    "the whole successor session must survive relaunch")
        }
    }

    @Test("a stale expected session never replaces the current session")
    func staleExpectedReplacement() throws {
        let expected = try #require(HouseholdSession(recoveredLibraryKey: library))
        let current = try #require(HouseholdSession(
            rotatedLibraryKey: Data(repeating: 0x33, count: 32)
        ))
        let proposed = try #require(HouseholdSession(
            rotatedLibraryKey: Data(repeating: 0x44, count: 32)
        ))
        let secure = InMemorySecureStore()
        let store = HouseholdSessionStore(secure: secure)
        #expect(store.save(current))

        #expect(store.replace(expected: expected, with: proposed) == .stale(current))
        #expect(store.load() == .session(current))
    }

    @Test("replacement fails closed for absent, corrupt, and unavailable secure state")
    func replacementRequiresReadableExpectedSession() throws {
        let expected = try #require(HouseholdSession(recoveredLibraryKey: library))
        let proposed = try #require(HouseholdSession(
            rotatedLibraryKey: Data(repeating: 0x44, count: 32)
        ))

        #expect(HouseholdSessionStore(secure: InMemorySecureStore()).replace(
            expected: expected, with: proposed
        ) == .missing)
        #expect(HouseholdSessionStore(
            secure: InMemorySecureStore([.mobileHouseholdSession: "bad"])
        ).replace(expected: expected, with: proposed) == .corrupt)
        #expect(HouseholdSessionStore(secure: FailingSecureStore()).replace(
            expected: expected, with: proposed
        ) == .unavailable)
    }

    @Test("a failed replacement reports its authoritative readback")
    func failedReplacementReadback() throws {
        let expected = try #require(HouseholdSession(recoveredLibraryKey: library))
        let proposed = try #require(HouseholdSession(
            rotatedLibraryKey: Data(repeating: 0x44, count: 32)
        ))
        let encoded = String(decoding: try JSONEncoder().encode(expected), as: UTF8.self)
        let store = HouseholdSessionStore(secure: FailingSecureStore(read: .value(encoded)))

        #expect(store.replace(expected: expected, with: proposed) == .writeFailed(readback: .session(expected)))
    }

    @Test("serialized competing replacements allow exactly one expected-session winner")
    func competingReplacements() async throws {
        let original = try #require(HouseholdSession(recoveredLibraryKey: library))
        let first = try #require(HouseholdSession(rotatedLibraryKey: Data(repeating: 0x55, count: 32)))
        let second = try #require(HouseholdSession(rotatedLibraryKey: Data(repeating: 0x66, count: 32)))
        let secure = InMemorySecureStore()
        let store = HouseholdSessionStore(secure: secure)
        #expect(store.save(original))

        let outcomes = await withTaskGroup(of: HouseholdSessionStore.Replacement.self) { group in
            group.addTask { store.replace(expected: original, with: first) }
            group.addTask { store.replace(expected: original, with: second) }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(outcomes.filter {
            if case .replaced = $0 { return true }
            return false
        }.count == 1)
        #expect(outcomes.filter {
            if case .stale = $0 { return true }
            return false
        }.count == 1)
        guard case .session(let winner) = store.load() else {
            Issue.record("one complete successor must remain authoritative")
            return
        }
        #expect(winner == first || winner == second)
    }

    @Test("recovery adoption commits atomically and survives relaunch")
    func recoveryAdoption() async throws {
        let secure = InMemorySecureStore()
        let store = HouseholdSessionStore(secure: secure)
        let redemption = RecoveryCodeService.Redemption(key: library)

        let outcome = await HouseholdRecoveryAdopter(store: store).adopt(redemption)
        guard case .adopted(let adopted) = outcome else {
            Issue.record("recovered access was not committed")
            return
        }
        #expect(adopted.origin == .recovered)
        #expect(HouseholdSessionStore(secure: secure).load() == .session(adopted))
        #expect(await HouseholdRecoveryAdopter(store: store).adopt(redemption) == .sessionAlreadyPresent)
    }

    @Test("recovery never replaces unreadable state or reports a failed Keychain write")
    func recoveryCommitFailures() async {
        let redemption = RecoveryCodeService.Redemption(key: library)
        let unavailable = HouseholdRecoveryAdopter(store: HouseholdSessionStore(secure: FailingSecureStore()))
        #expect(await unavailable.adopt(redemption) == .sessionUnavailable)

        let failed = HouseholdRecoveryAdopter(
            store: HouseholdSessionStore(secure: FailingSecureStore(read: .missing))
        )
        #expect(await failed.adopt(redemption) == .storageUnavailable)

        let corrupt = HouseholdRecoveryAdopter(
            store: HouseholdSessionStore(secure: InMemorySecureStore([.mobileHouseholdSession: "bad"]))
        )
        #expect(await corrupt.adopt(redemption) == .sessionCorrupt)
    }

    @Test("a pairing committed during recovery wins and is never replaced")
    func pairingWinsRecoveryRace() async throws {
        let paired = try #require(HouseholdSession(
            host: "Living room", hostDeviceID: nil, linkKey: link, libraryKey: Data(repeating: 0x33, count: 32)
        ))
        let secure = try RacingSecureStore(session: paired)
        let outcome = await HouseholdRecoveryAdopter(
            store: HouseholdSessionStore(secure: secure)
        ).adopt(RecoveryCodeService.Redemption(key: library))

        #expect(outcome == .sessionAlreadyPresent)
        #expect(secure.writes == 0)
    }

    @Test("an adoption that wins between the last read and atomic insert is never replaced")
    func pairingWinsAtomicCommitRace() async throws {
        let paired = try #require(HouseholdSession(
            host: "Living room", hostDeviceID: nil, linkKey: link, libraryKey: Data(repeating: 0x33, count: 32)
        ))
        let secure = try CommitRacingSecureStore(winner: paired)
        let store = HouseholdSessionStore(secure: secure)

        #expect(await HouseholdRecoveryAdopter(store: store).adopt(.init(key: library)) == .sessionAlreadyPresent)
        #expect(store.load() == .session(paired))
        #expect(secure.insertAttempts == 1)
    }

    @Test("cancelled recovery never commits secure access")
    func cancelledRecovery() async {
        let secure = InMemorySecureStore()
        let adopter = HouseholdRecoveryAdopter(store: HouseholdSessionStore(secure: secure))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await adopter.adopt(RecoveryCodeService.Redemption(key: library))
        }
        #expect(await task.value == .storageUnavailable)
        #expect(HouseholdSessionStore(secure: secure).load() == .missing)
    }

    @Test("invalid or unavailable secure state is never treated as no session")
    func loadFailures() {
        let corrupt = InMemorySecureStore([.mobileHouseholdSession: "not json"])
        #expect(HouseholdSessionStore(secure: corrupt).load() == .corrupt)
        #expect(HouseholdSessionStore(secure: FailingSecureStore()).load() == .unavailable)
        #expect(HouseholdSessionStore(secure: InMemorySecureStore()).load() == .missing)
    }

    @Test("decoded sessions revalidate version, identities and key sizes")
    func validation() throws {
        #expect(HouseholdSession(host: "TV", hostDeviceID: "UPPERCASE00000000", linkKey: link,
                                 libraryKey: library) == nil)
        #expect(HouseholdSession(host: "TV", hostDeviceID: nil, linkKey: Data(), libraryKey: library) == nil)

        let invalid = """
        {"version":2,"host":"TV","linkKey":"\(link.base64EncodedString())","libraryKey":"\(library.base64EncodedString())"}
        """
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(HouseholdSession.self, from: Data(invalid.utf8))
        }
    }

    @Test("joining commits before reporting success and a refusal writes nothing")
    func joinCommit() async throws {
        let secure = InMemorySecureStore()
        let store = HouseholdSessionStore(secure: secure)
        let handover = Pairing.Handover(host: "Bedroom TV", hostDeviceId: "fedcba9876543210",
                                        linkKey: link, libraryKey: library)
        let success = HouseholdJoiner(store: store) { _, _ in .joined(handover) }
        let outcome = try await success.join(code: "ABCD-EFGH-JKLM", label: "iPhone")
        guard case .joined(let session) = outcome else { Issue.record("join did not succeed"); return }
        #expect(store.load() == .session(session))

        let emptyStore = HouseholdSessionStore(secure: InMemorySecureStore())
        let refused = HouseholdJoiner(store: emptyStore) { _, _ in .failed }
        #expect(try await refused.join(code: "ABCD-EFGH-JKLM", label: "iPhone") == .refused)
        #expect(emptyStore.load() == .missing)
    }

    @Test("a failed atomic secure write never reports a joined household")
    func failedCommit() async throws {
        let failedSecure = FailingSecureStore(read: .missing)
        let store = HouseholdSessionStore(secure: failedSecure)
        let handover = Pairing.Handover(host: "TV", linkKey: link, libraryKey: library)
        let joiner = HouseholdJoiner(store: store) { _, _ in .joined(handover) }
        #expect(try await joiner.join(code: "ABCD-EFGH-JKLM", label: "iPhone") == .storageUnavailable)
        #expect(store.load() == .missing)
    }

    @Test("a failed read that later becomes writable cannot replace the unread session")
    func unavailableThenWritable() async throws {
        let previous = try #require(HouseholdSession(
            host: "Previous TV", hostDeviceID: nil,
            linkKey: Data(repeating: 0x33, count: 32), libraryKey: Data(repeating: 0x44, count: 32)
        ))
        let previousData = try JSONEncoder().encode(previous)
        let secure = MutableSecureStore(stored: String(decoding: previousData, as: UTF8.self))
        let store = HouseholdSessionStore(secure: secure)

        #expect(store.load() == .unavailable, "the app's first read cannot prove absence")
        secure.makeReadableAndWritable()

        let replacement = Pairing.Handover(host: "New TV", linkKey: link, libraryKey: library)
        let joiner = HouseholdJoiner(store: store) { _, _ in
            Issue.record("the relay must not be contacted while a secure session already exists")
            return .joined(replacement)
        }
        #expect(try await joiner.join(code: "ABCD-EFGH-JKLM", label: "iPhone") == .sessionAlreadyPresent)
        #expect(store.load() == .session(previous))
        #expect(secure.writes == 0)
    }

    @Test("joining is refused unless secure storage proves the session is missing")
    func joinRequiresProvenAbsence() async throws {
        let cases: [(any SecureStore, HouseholdJoiner.Outcome)] = [
            (FailingSecureStore(), .sessionUnavailable),
            (InMemorySecureStore([.mobileHouseholdSession: "not json"]), .sessionCorrupt),
        ]
        for (secure, expected) in cases {
            let joiner = HouseholdJoiner(store: HouseholdSessionStore(secure: secure)) { _, _ in
                Issue.record("the relay must not be contacted without proven session absence")
                return .failed
            }
            #expect(try await joiner.join(code: "ABCD-EFGH-JKLM", label: "iPhone") == expected)
        }
    }
}

private final class FailingSecureStore: SecureStore, @unchecked Sendable {
    private let result: SecureRead
    init(read: SecureRead = .failed) { result = read }
    func string(for key: SecretKey) -> String? { nil }
    func read(_ key: SecretKey) -> SecureRead { result }
    func set(_ value: String?, for key: SecretKey) -> Bool { false }
    func removeAll() {}
}

private final class MutableSecureStore: SecureStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    private var available = false
    private var writable = false
    private var writeCount = 0

    init(stored: String) { self.stored = stored }

    var writes: Int { lock.withLock { writeCount } }

    func makeReadableAndWritable() {
        lock.withLock {
            available = true
            writable = true
        }
    }

    func string(for key: SecretKey) -> String? {
        guard case .value(let value) = read(key) else { return nil }
        return value
    }

    func read(_ key: SecretKey) -> SecureRead {
        lock.withLock {
            guard available else { return .failed }
            return stored.map(SecureRead.value) ?? .missing
        }
    }

    func set(_ value: String?, for key: SecretKey) -> Bool {
        lock.withLock {
            writeCount += 1
            guard writable else { return false }
            stored = value
            return true
        }
    }

    func removeAll() {}
}

private final class RacingSecureStore: SecureStore, @unchecked Sendable {
    private let lock = NSLock()
    private let encoded: String
    private var reads = 0
    private var writeCount = 0

    init(session: HouseholdSession) throws {
        encoded = String(decoding: try JSONEncoder().encode(session), as: UTF8.self)
    }

    var writes: Int { lock.withLock { writeCount } }

    func string(for key: SecretKey) -> String? {
        guard case .value(let value) = read(key) else { return nil }
        return value
    }

    func read(_ key: SecretKey) -> SecureRead {
        lock.withLock {
            reads += 1
            return reads == 1 ? .missing : .value(encoded)
        }
    }

    func set(_ value: String?, for key: SecretKey) -> Bool {
        lock.withLock { writeCount += 1 }
        return false
    }

    func removeAll() {}
}

private final class CommitRacingSecureStore: SecureStore, @unchecked Sendable {
    private let lock = NSLock()
    private let winner: String
    private var stored: String?
    private var attempts = 0

    init(winner: HouseholdSession) throws {
        self.winner = String(decoding: try JSONEncoder().encode(winner), as: UTF8.self)
    }

    var insertAttempts: Int { lock.withLock { attempts } }

    func string(for key: SecretKey) -> String? { lock.withLock { stored } }
    func read(_ key: SecretKey) -> SecureRead { lock.withLock { stored.map(SecureRead.value) ?? .missing } }
    func set(_ value: String?, for key: SecretKey) -> Bool { lock.withLock { stored = value }; return true }
    func insertIfMissing(_ value: String, for key: SecretKey) -> SecureInsert {
        lock.withLock {
            attempts += 1
            stored = winner
            return .present
        }
    }
    func removeAll() { lock.withLock { stored = nil } }
}
