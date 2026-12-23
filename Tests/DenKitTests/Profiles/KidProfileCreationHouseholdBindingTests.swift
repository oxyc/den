import Foundation
import Testing
@testable import DenKit

@Suite("Kid creation household binding")
struct KidProfileCreationHouseholdBindingTests {
    @Test("a journal from another household fails closed without network effects")
    func journalIsBoundToHousehold() async throws {
        let firstKey = Data(repeating: 0x61, count: 32)
        let edge = try EdgeFixture(householdKey: firstKey, directory: directory(), failPostCreateRead: true)
        let secure = InMemorySecureStore()
        let first = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: firstKey,
            secureStore: secure
        )
        await #expect(throws: LibraryLogClient.LogError.self) {
            try await first.create(name: "Sam", maximumAge: 9)
        }
        let otherKey = Data(repeating: 0x72, count: 32)
        let otherEdge = try EdgeFixture(householdKey: otherKey, directory: directory())
        let replacement = try KidProfileCreationEngine(
            http: otherEdge, edgeURL: URL(string: "https://edge.example")!, householdKey: otherKey,
            secureStore: secure
        )

        await #expect(throws: KidProfileCreationEngine.CreationError.differentHousehold) {
            try await replacement.status()
        }
        #expect(await otherEdge.requestCount == 0)
    }

    @Test("a valid new primary replaces a foreign recovery checkpoint after the crash barrier")
    func validPrimaryRepairsForeignRecovery() async throws {
        let oldSecure = InMemorySecureStore()
        let oldKey = Data(repeating: 0x31, count: 32)
        let oldEdge = try EdgeFixture(householdKey: oldKey, directory: directory(), failPostCreateRead: true)
        let oldEngine = try KidProfileCreationEngine(
            http: oldEdge, edgeURL: URL(string: "https://edge.example")!, householdKey: oldKey,
            secureStore: oldSecure
        )
        await #expect(throws: LibraryLogClient.LogError.self) {
            try await oldEngine.create(name: "Old", maximumAge: 8)
        }

        let newSecure = InMemorySecureStore()
        let newKey = Data(repeating: 0x32, count: 32)
        let newEdge = try EdgeFixture(householdKey: newKey, directory: directory(), failPostCreateRead: true)
        let newEngine = try KidProfileCreationEngine(
            http: newEdge, edgeURL: URL(string: "https://edge.example")!, householdKey: newKey,
            secureStore: newSecure
        )
        await #expect(throws: LibraryLogClient.LogError.self) {
            try await newEngine.create(name: "New", maximumAge: 7)
        }

        let mixed = InMemorySecureStore([
            .kidProfileCreationJournal: try #require(newSecure.string(for: .kidProfileCreationJournal)),
            .kidProfileCreationRecovery: try #require(oldSecure.string(for: .kidProfileCreationRecovery)),
        ])
        let repaired = try KidProfileCreationEngine(
            http: newEdge, edgeURL: URL(string: "https://edge.example")!, householdKey: newKey,
            secureStore: mixed
        )

        #expect(try await repaired.status()?.name == "New")
        #expect(mixed.string(for: .kidProfileCreationRecovery)
                == mixed.string(for: .kidProfileCreationJournal))
    }

    @Test("ownership protects only the matching household and ignores terminal checkpoint residue")
    func ownershipProtectionIsScoped() async throws {
        let secure = InMemorySecureStore()
        let key = Data(repeating: 0x41, count: 32)
        let edge = try EdgeFixture(householdKey: key, directory: directory(), failPostCreateRead: true)
        let engine = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: key,
            secureStore: secure
        )
        await #expect(throws: LibraryLogClient.LogError.self) {
            try await engine.create(name: "Sam", maximumAge: 9)
        }
        let owner = LibraryWire.Keys(libraryKey: .init(data: key)).id

        #expect(KidProfileCreationJournalProtection.evaluate(in: secure, householdID: owner) == .owned)
        #expect(KidProfileCreationJournalProtection.evaluate(in: secure, householdID: "other") == .foreign)
        let checkpoint = try #require(secure.string(for: .kidProfileCreationRecovery))
        _ = secure.set(nil, for: .kidProfileCreationJournal)
        #expect(KidProfileCreationJournalProtection.evaluate(in: secure, householdID: owner) == .none)
        #expect(secure.string(for: .kidProfileCreationRecovery) == checkpoint)
    }

    @Test("predecessor key lifecycle excludes successor-identity Kid creation before either writes")
    func keyLifecycleAndCreationAreExclusive() async throws {
        let secure = InMemorySecureStore()
        let key = Data(repeating: 0x51, count: 32)
        let owner = LibraryWire.Keys(libraryKey: .init(data: key)).id
        let edge = try EdgeFixture(householdKey: key, directory: directory())
        let engine = try KidProfileCreationEngine(
            http: edge, edgeURL: URL(string: "https://edge.example")!, householdKey: key,
            secureStore: secure
        )
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let lifecycle = Task {
            let claim = await HouseholdProfileOperationGate.claim(
                householdID: "predecessor-\(owner)", secureStore: secure
            )
            entered.continuation.yield()
            for await _ in release.stream { break }
            if let claim { await HouseholdProfileOperationGate.release(claim) }
        }
        var iterator = entered.stream.makeAsyncIterator()
        _ = await iterator.next()

        await #expect(throws: KidProfileCreationEngine.CreationError.operationBusy) {
            try await engine.create(name: "Sam", maximumAge: 9)
        }
        #expect(await edge.requestCount == 0)
        #expect(secure.string(for: .kidProfileCreationJournal) == nil)
        release.continuation.yield()
        release.continuation.finish()
        await lifecycle.value
    }

    @Test("different household flights never join even when their request and installation match")
    func differentHouseholdsDoNotJoinFlights() async {
        struct FirstFlight: Error {}
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let coordinator = KidProfileCreationOperationCoordinator.shared
        let request = KidProfileCreationOperationCoordinator.Request(
            name: "Sam", avatar: nil, maximumAge: 9, generation: "generation"
        )
        let first = Task {
            try await coordinator.create(flightScope: "household-a|store", gateScope: "store", request: request) {
                entered.continuation.yield()
                for await _ in release.stream { break }
                throw FirstFlight()
            }
        }
        var iterator = entered.stream.makeAsyncIterator()
        _ = await iterator.next()

        await #expect(throws: KidProfileCreationEngine.CreationError.operationBusy) {
            try await coordinator.create(
                flightScope: "household-b|store", gateScope: "store", request: request
            ) {
                Issue.record("a different household operation must not run or join")
                throw FirstFlight()
            }
        }
        release.continuation.yield()
        release.continuation.finish()
        await #expect(throws: FirstFlight.self) { try await first.value }
    }

    private func directory() throws -> JSONValue {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let data = try Data(contentsOf: root.appending(path: "Vendor/DenCore/profiles-v1.json"))
        return try #require(try JSONValue.parse(data).object?["migrationBase"])
    }
}
