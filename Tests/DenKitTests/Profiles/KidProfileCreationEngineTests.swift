import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import DenKit

@Suite("Persistent Kid creation")
struct KidProfileCreationEngineTests {
    private let householdKey = Data(repeating: 0x61, count: 32)

    @MainActor
    private final class AuthorityState {
        var current = true
    }

    @Test("inspection and launch never create a profile")
    func inspectionIsInert() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory())
        let engine = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: InMemorySecureStore(), now: { Date(timeIntervalSince1970: 1_800_000_005) }
        )

        #expect(try await engine.status() == nil)
        #expect(await edge.requestCount == 0)
    }

    @Test("one authorized attempt creates a wire-4 library and fail-closed Kid directory entry")
    func createsPersistentKid() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory())
        let secure = InMemorySecureStore()
        let engine = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure, now: { Date(timeIntervalSince1970: 1_800_000_005) }
        )

        let entry = try await engine.create(name: "Sam", avatar: "fox", maximumAge: 8)

        #expect(entry.role == .kid)
        #expect(entry.display == .init(name: "Sam", avatar: "fox"))
        #expect(entry.library.keyVersion == 1)
        #expect(entry.policy == .init(maximumAge: 8, unknownRatings: .block))
        #expect(secure.read(.kidProfileCreationJournal) == .missing)
        #expect(await edge.profileMinimum(for: entry.library.key) == 4)
        #expect(await edge.householdKid(id: entry.id.rawValue)?.policy == entry.policy)
    }

    @Test("a legacy household cannot allocate a Kid library")
    func splitMustBeActiveBeforeAllocation() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory(), householdMinimum: 4)
        let secure = InMemorySecureStore()
        let engine = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure, now: { Date(timeIntervalSince1970: 1_800_000_005) }
        )

        await #expect(throws: KidProfileCreationEngine.CreationError.splitNotActive) {
            try await engine.create(name: "Sam", maximumAge: 8)
        }
        #expect(await edge.libraryCount == 1)
        #expect(secure.hasValue(for: .kidProfileCreationJournal))
    }

    @Test("a missing CAS response is reconciled by fresh read and never creates a second identity")
    func ambiguousCASIsAdopted() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory(), loseFirstHouseholdCAS: true)
        let secure = InMemorySecureStore()
        let engine = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure, now: { Date(timeIntervalSince1970: 1_800_000_005) }
        )

        let entry = try await engine.create(name: "Sam", maximumAge: 12)

        let householdKids = await edge.householdKids
        let householdCASCount = await edge.householdCASCount
        #expect(householdKids.filter { $0 == entry.id.rawValue }.count == 1)
        #expect(householdKids.count == 3)
        #expect(householdCASCount == 1)
        #expect(secure.read(.kidProfileCreationJournal) == .missing)
    }

    @Test("Kid creation does not downgrade a bodyless batch 426 into an ambiguous write")
    func creationPreservesUpgradeRequired() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory())
        await edge.refuseNextBatchBodyless()
        let engine = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: InMemorySecureStore()
        )

        await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: nil)) {
            try await engine.create(name: "Sam", maximumAge: 8)
        }
    }

    @Test("restart after library creation resumes the same durable identity")
    func restartResumesExactJournal() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory(),
                                   failPostCreateRead: true)
        let secure = InMemorySecureStore()
        let first = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure, now: { Date(timeIntervalSince1970: 1_800_000_005) }
        )

        await #expect(throws: LibraryLogClient.LogError.self) {
            try await first.create(name: "Sam", maximumAge: 9)
        }
        let pending = try #require(try await first.status())
        #expect(await edge.libraryCount == 2)

        let relaunched = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure, now: { Date(timeIntervalSince1970: 1_800_000_100) }
        )
        let entry = try #require(try await relaunched.resume())
        let householdKids = await edge.householdKids

        #expect(entry.id.rawValue == pending.profileID)
        #expect(await edge.libraryCount == 2)
        #expect(householdKids.filter { $0 == entry.id.rawValue }.count == 1)
        #expect(secure.read(.kidProfileCreationJournal) == .missing)
    }

    @Test("a truncated mutable journal recovers from the immutable authorized checkpoint")
    func corruptMutableJournalRecoversExactIdentity() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory(),
                                   failPostCreateRead: true)
        let secure = InMemorySecureStore()
        let first = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure, now: { Date(timeIntervalSince1970: 1_800_000_005) }
        )

        await #expect(throws: LibraryLogClient.LogError.self) {
            try await first.create(name: "Sam", maximumAge: 9)
        }
        let expected = try #require(try await first.status())
        #expect(secure.set("truncated", for: .kidProfileCreationJournal))

        let relaunched = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure, now: { Date(timeIntervalSince1970: 1_800_000_100) }
        )
        let recovered = try #require(try await relaunched.resume())

        #expect(recovered.id.rawValue == expected.profileID)
        #expect(recovered.display.name == "Sam")
        #expect(await edge.householdKids.filter { $0 == expected.profileID }.count == 1)
        #expect(secure.read(.kidProfileCreationJournal) == .missing)
    }

    @Test("a damaged recovery checkpoint is repaired from a valid owned journal")
    func corruptRecoveryCheckpointIsRepaired() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory(),
                                   failPostCreateRead: true)
        let secure = InMemorySecureStore()
        let first = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure
        )
        await #expect(throws: LibraryLogClient.LogError.self) {
            try await first.create(name: "Sam", maximumAge: 9)
        }
        #expect(secure.set("truncated", for: .kidProfileCreationRecovery))

        let relaunched = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure
        )
        let recovered = try #require(try await relaunched.resume())

        #expect(recovered.display.name == "Sam")
        #expect(secure.read(.kidProfileCreationJournal) == .missing)
    }

    @Test("a failed Keychain read is never treated as an absent creation journal")
    func secureReadFailureFailsClosed() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory())
        let secure = ReadFailingSecureStore()
        let engine = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure
        )

        await #expect(throws: KidProfileCreationEngine.CreationError.secureStorageFailed) {
            try await engine.status()
        }
        await #expect(throws: KidProfileCreationEngine.CreationError.secureStorageFailed) {
            try await engine.create(name: "Sam", maximumAge: 9)
        }
        #expect(await edge.requestCount == 0)
    }

    @Test("a concurrent household edit is merged before retrying the exact row CAS")
    func concurrentDirectoryEditConverges() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory(),
                                   conflictFirstHouseholdCAS: true)
        let engine = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: InMemorySecureStore(), now: { Date(timeIntervalSince1970: 1_800_000_005) }
        )

        let entry = try await engine.create(name: "Sam", maximumAge: 10)

        let householdKids = await edge.householdKids
        let householdOwnerName = await edge.householdOwnerName
        let householdCASCount = await edge.householdCASCount
        #expect(householdKids.filter { $0 == entry.id.rawValue }.count == 1)
        #expect(householdKids.count == 3)
        #expect(householdOwnerName == "Owner Elsewhere")
        #expect(householdCASCount == 2)
    }

    @Test("two engine instances atomically choose one durable creation owner")
    func twoEnginesChooseOneJournal() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory())
        let secure = InMemorySecureStore()
        let first = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure, now: { Date(timeIntervalSince1970: 1_800_000_005) }
        )
        let second = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure, now: { Date(timeIntervalSince1970: 1_800_000_005) }
        )

        async let one = creationOutcome(first)
        async let two = creationOutcome(second)
        let outcomes = await [one, two].sorted()

        #expect(outcomes == ["success", "success"])
        #expect(await edge.householdKids.count == 3)
        #expect(await edge.libraryCount == 2)
        #expect(await edge.householdCASCount == 1)
        #expect(secure.read(.kidProfileCreationJournal) == .missing)
    }

    @Test("two replacement coordinators cannot overwrite the same journal transition")
    func twoDriversFenceEveryTransition() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory(),
                                   failPostCreateRead: true)
        let secure = InMemorySecureStore()
        let interrupted = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure
        )
        await #expect(throws: LibraryLogClient.LogError.self) {
            try await interrupted.create(name: "Sam", maximumAge: 9)
        }
        let first = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure
        )
        let second = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: secure
        )

        async let one = resumeOutcome(first)
        async let two = resumeOutcome(second)
        let outcomes = await [one, two].sorted()

        #expect(outcomes == ["success", "success"])
        #expect(await edge.householdKids.count == 3)
        #expect(await edge.libraryCount == 2)
        #expect(await edge.householdCASCount == 1)
        #expect(secure.read(.kidProfileCreationJournal) == .missing)
    }

    @Test("a Kid's policy is changed in the household directory, once, and a lost response is not written twice")
    func changesKidPolicy() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory(), loseFirstHouseholdCAS: true)
        let kid = try await KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: InMemorySecureStore(), now: { Date(timeIntervalSince1970: 1_800_000_005) }
        ).create(name: "Sam", maximumAge: 12)
        let policy = try KidProfilePolicyEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            now: { Date(timeIntervalSince1970: 1_800_000_100) }
        )

        #expect(try await policy.set(profile: kid.id, maximumAge: 8, unknownRatings: .block) == .changed)
        #expect(await edge.householdKid(id: kid.id.rawValue)?.policy == .init(maximumAge: 8, unknownRatings: .block))
        #expect(try await policy.set(profile: kid.id, maximumAge: 8, unknownRatings: .block) == .unchanged)
        #expect(try await policy.set(profile: kid.id, maximumAge: nil, unknownRatings: .allow) == .changed)
        #expect(await edge.householdKid(id: kid.id.rawValue)?.policy == .init(maximumAge: nil, unknownRatings: .allow))
    }

    @Test("Kid policy does not retry a bodyless batch 426 as a conflict")
    func policyPreservesUpgradeRequired() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory())
        let kid = try await KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: InMemorySecureStore()
        ).create(name: "Sam", maximumAge: 12)
        await edge.refuseNextBatchBodyless()
        let policy = try KidProfilePolicyEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey
        )

        await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: nil)) {
            try await policy.set(profile: kid.id, maximumAge: 8, unknownRatings: .block)
        }
    }

    @Test("a request already accepted by the CAS keeps its exact durable result but loses runtime publication")
    func policyRequestInFlightReplacement() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory())
        let kid = try await KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            secureStore: InMemorySecureStore(), now: { Date(timeIntervalSince1970: 1_800_000_005) }
        ).create(name: "Sam", maximumAge: 12)
        let policy = try KidProfilePolicyEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey,
            now: { Date(timeIntervalSince1970: 1_800_000_100) }
        )
        let authority = AuthorityState()
        await edge.holdNextHouseholdCAS()

        let write = Task {
            try await policy.set(
                profile: kid.id, maximumAge: 8, unknownRatings: .block,
                isAuthorized: { authority.current }
            )
        }
        await edge.householdCASArrival()
        await MainActor.run { authority.current = false }
        write.cancel() // The transport fake deliberately ignores cancellation after accepting the request.
        await edge.releaseHouseholdCAS()

        await #expect(throws: KidProfilePolicyEngine.PolicyError.superseded) { try await write.value }
        #expect(await edge.householdKid(id: kid.id.rawValue)?.policy == .init(maximumAge: 8, unknownRatings: .block),
                "an accepted exact-row CAS may land; its retired runtime still receives no success authority")
    }

    @Test("a policy change names a live Kid, a valid age, and a split household")
    func policyChangeIsRefusedWithoutAKid() async throws {
        let edge = try EdgeFixture(householdKey: householdKey, directory: directory())
        let policy = try KidProfilePolicyEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey
        )
        await #expect(throws: KidProfilePolicyEngine.PolicyError.notALiveKid) {
            try await policy.set(profile: .init(rawValue: String(repeating: "f", count: 32)),
                                 maximumAge: 8, unknownRatings: .block)
        }
        await #expect(throws: KidProfilePolicyEngine.PolicyError.invalidInput) {
            try await policy.set(profile: .init(rawValue: String(repeating: "f", count: 32)),
                                 maximumAge: 19, unknownRatings: .block)
        }
        let legacy = try EdgeFixture(householdKey: householdKey, directory: directory(), householdMinimum: 4)
        let blocked = try KidProfilePolicyEngine(
            http: legacy, edgeURL: URL(string: "https://edge.example")!, householdKey: householdKey
        )
        await #expect(throws: KidProfilePolicyEngine.PolicyError.splitNotActive) {
            try await blocked.set(profile: .init(rawValue: String(repeating: "f", count: 32)),
                                  maximumAge: 8, unknownRatings: .block)
        }
    }

    private func directory() throws -> JSONValue {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let fixture = try JSONValue.parse(Data(contentsOf: root.appending(path: "Vendor/DenCore/profiles-v1.json")))
        return try #require(fixture.object?["migrationBase"])
    }

    private func creationOutcome(_ engine: KidProfileCreationEngine) async -> String {
        do {
            _ = try await engine.create(name: "Sam", maximumAge: 9)
            return "success"
        } catch KidProfileCreationEngine.CreationError.operationBusy {
            return "busy"
        } catch {
            return "unexpected:\(error)"
        }
    }
    private func resumeOutcome(_ engine: KidProfileCreationEngine) async -> String {
        do {
            _ = try await engine.resume()
            return "success"
        } catch KidProfileCreationEngine.CreationError.operationBusy {
            return "busy"
        } catch {
            return "unexpected:\(error)"
        }
    }
}

actor EdgeFixture: HTTPClient {
    private struct Stored {
        var sequence: Int
        var value: String
    }
    private struct Library {
        var rows: [String: Stored] = [:]
        var head = 0
        var minimum: Int
    }
    private struct BatchBody: Decodable {
        struct Write: Decodable { let k: String; let base: Int; let v: String }
        let writes: [Write]
    }

    private let household: LibraryWire.Keys
    private var libraries: [String: Library]
    private var requests = 0
    private var loseFirstHouseholdCAS: Bool
    private var conflictFirstHouseholdCAS: Bool
    private var failPostCreateRead: Bool
    private var holdHouseholdCAS = false
    private var householdCASArrived = false
    private var refuseNextBatch = false
    private var householdCASArrivalWaiter: CheckedContinuation<Void, Never>?
    private var householdCASReleaseWaiter: CheckedContinuation<Void, Never>?
    private(set) var householdCASCount = 0
    private let generation = "store-a.library-9"

    init(householdKey: Data, directory: JSONValue, householdMinimum: Int = 5,
         loseFirstHouseholdCAS: Bool = false,
         conflictFirstHouseholdCAS: Bool = false,
         failPostCreateRead: Bool = false) throws {
        household = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        let materialized = try SyncCore.profilesMaterialize(directory)
        let plaintext = try #require(LibraryWire.fromBase64url(materialized.plaintext))
        let sealed = try LibraryWire.seal(plaintext, name: "profiles", keys: household,
                                          nonce: try AES.GCM.Nonce(data: Data(repeating: 1, count: 12)))
        libraries = [household.id: Library(rows: [sealed.k: Stored(sequence: 1, value: sealed.v)],
                                           head: 1, minimum: householdMinimum)]
        self.loseFirstHouseholdCAS = loseFirstHouseholdCAS
        self.conflictFirstHouseholdCAS = conflictFirstHouseholdCAS
        self.failPostCreateRead = failPostCreateRead
    }

    var requestCount: Int { requests }
    var libraryCount: Int { libraries.count }

    var householdKids: [String] {
        guard let directory = householdDirectory() else { return [] }
        return directory.liveEntries.filter { $0.role == .kid }.map(\.id.rawValue).sorted()
    }

    var householdOwnerName: String? { householdDirectory()?.owner.display.name }

    func householdKid(id: String) -> ProfileDirectory.Entry? {
        householdDirectory()?.liveEntry(id: .init(rawValue: id))
    }

    func holdNextHouseholdCAS() {
        holdHouseholdCAS = true
        householdCASArrived = false
    }

    func refuseNextBatchBodyless() { refuseNextBatch = true }

    func householdCASArrival() async {
        if householdCASArrived { return }
        await withCheckedContinuation { householdCASArrivalWaiter = $0 }
    }

    func releaseHouseholdCAS() {
        householdCASReleaseWaiter?.resume()
        householdCASReleaseWaiter = nil
    }

    func profileMinimum(for key: Data) -> Int? {
        libraries[LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id]?.minimum
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests += 1
        let parts = request.url?.pathComponents ?? []
        guard let libIndex = parts.firstIndex(of: "lib"), parts.indices.contains(libIndex + 1) else {
            return response(request, status: 404, body: #"{"error":"not_found"}"#)
        }
        let id = parts[libIndex + 1]
        if request.httpMethod == "DELETE" { return delete(request, id: id) }
        if parts.last == "changes" { return try changes(request, id: id) }
        if parts.last == "batch" { return try await batch(request, id: id) }
        return response(request, status: 404, body: #"{"error":"not_found"}"#)
    }

    private func changes(_ request: URLRequest, id: String) throws -> (Data, HTTPURLResponse) {
        if id == household.id, libraries.count > 1, failPostCreateRead {
            failPostCreateRead = false
            throw URLError(.networkConnectionLost)
        }
        guard let library = libraries[id] else {
            return response(request, status: 404, body: #"{"generation":"store-a.library-9"}"#,
                            headers: ["x-den-generation": generation])
        }
        let entries = library.rows.map {
            LibraryLogClient.Entry(k: $0.key, seq: $0.value.sequence, v: $0.value.value)
        }.sorted { $0.seq < $1.seq }
        let encodedEntries = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entries))
        let data = try JSONSerialization.data(withJSONObject: [
            "entries": encodedEntries, "head": library.head, "more": false,
        ])
        return response(request, status: 200, data: data,
                        headers: ["x-den-generation": generation, "x-den-wire-min": String(library.minimum)])
    }

    private func batch(_ request: URLRequest, id: String) async throws -> (Data, HTTPURLResponse) {
        if refuseNextBatch {
            refuseNextBatch = false
            return response(request, status: 426, body: "")
        }
        if id == household.id, holdHouseholdCAS {
            holdHouseholdCAS = false
            householdCASArrived = true
            householdCASArrivalWaiter?.resume()
            householdCASArrivalWaiter = nil
            await withCheckedContinuation { householdCASReleaseWaiter = $0 }
        }
        let body = try JSONDecoder().decode(BatchBody.self, from: request.httpBody ?? Data())
        let requestedMinimum = request.value(forHTTPHeaderField: "x-den-wire-min").flatMap(Int.init) ?? 4
        var library = libraries[id] ?? Library(minimum: requestedMinimum)
        if id == household.id, conflictFirstHouseholdCAS {
            conflictFirstHouseholdCAS = false
            library = try concurrentOwnerRename(library)
        }
        var applied: [[String: Any]] = []
        var conflicts: [[String: Any]] = []
        for write in body.writes {
            let current = library.rows[write.k]
            guard (current?.sequence ?? 0) == write.base else {
                conflicts.append(["k": write.k, "seq": current?.sequence ?? 0,
                                  "v": current.map { $0.value as Any } ?? NSNull()])
                continue
            }
            library.head += 1
            library.rows[write.k] = Stored(sequence: library.head, value: write.v)
            applied.append(["k": write.k, "seq": library.head])
        }
        libraries[id] = library
        if id == household.id {
            householdCASCount += 1
            if loseFirstHouseholdCAS {
                loseFirstHouseholdCAS = false
                throw URLError(.networkConnectionLost)
            }
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "head": library.head, "applied": applied, "conflicts": conflicts,
        ])
        return response(request, status: 200, data: data,
                        headers: ["x-den-generation": generation, "x-den-wire-min": String(library.minimum)])
    }

    private func concurrentOwnerRename(_ library: Library) throws -> Library {
        var library = library
        guard let directory = householdDirectory() else { throw KidProfileCreationEngine.CreationError.invalidDirectory }
        let renamed: JSONValue = try SyncCore.call([
            "op": .string("profiles_apply"), "document": directory.canonicalDocument,
            "operation": .string("rename"), "profile": .string(directory.ownerID.rawValue),
            "value": .object(["name": .string("Owner Elsewhere")]),
            "at": .array([.number(1_800_000_006_000), .number(0), .string("ffffffffffffffff")]),
        ])
        let materialized = try SyncCore.profilesMaterialize(renamed)
        guard let plaintext = LibraryWire.fromBase64url(materialized.plaintext) else {
            throw KidProfileCreationEngine.CreationError.invalidDirectory
        }
        let sealed = try LibraryWire.seal(plaintext, name: "profiles", keys: household)
        library.head += 1
        library.rows[sealed.k] = Stored(sequence: library.head, value: sealed.v)
        libraries[household.id] = library
        return library
    }

    private func delete(_ request: URLRequest, id: String) -> (Data, HTTPURLResponse) {
        libraries[id] = nil
        return response(request, status: 200, body: "{}")
    }

    private func householdDirectory() -> ProfileDirectory? {
        guard let library = libraries[household.id],
              let stored = library.rows.values.max(by: { $0.sequence < $1.sequence }) else { return nil }
        let key = library.rows.first { $0.value.sequence == stored.sequence }!.key
        guard case .profileDirectory(let directory) = LibraryWire.openEntry(k: key, v: stored.value,
                                                                            keys: household) else { return nil }
        return directory
    }

    private func response(_ request: URLRequest, status: Int, body: String,
                          headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
        response(request, status: status, data: Data(body.utf8), headers: headers)
    }

    private func response(_ request: URLRequest, status: Int, data: Data,
                          headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: headers)!
        return (data, response)
    }
}
