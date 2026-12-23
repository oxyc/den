import CryptoKit
import Foundation
import Testing
@testable import DenKit

@Suite("Profile-aware key reset executor")
struct ProfileKeyResetExecutorTests {
    @Test("all live libraries verify before publish and all old credentials retire afterwards")
    func completeReset() async throws {
        let backend = ResetBackend()
        let keys = KeySequence()
        let executor = makeExecutor(backend, keys: keys)

        var status = try await executor.start(directory: try directory(), householdKey: Data(repeating: 4, count: 32),
                                              fence: fence)
        for _ in 0..<40 where status.phase != .complete {
            status = try #require(try await executor.resume())
        }
        #expect(status == .init(phase: .complete, verifiedProfiles: 3, profileCount: 3))

        let snapshot = await backend.snapshot()
        let publish = try #require(snapshot.publish)
        let projected = try ProfileDirectory.read(publish.directory)
        #expect(projected.liveEntries.map(\.library.keyVersion) == [2, 2, 2])
        #expect(Set(projected.liveEntries.map(\.library.key)).count == 3)
        #expect(snapshot.moved == liveIDs)
        #expect(snapshot.retiredProfiles == liveIDs)
        #expect(snapshot.retiredHousehold)
        #expect(snapshot.adoption?.expectedOldHouseholdKey == Data(repeating: 4, count: 32))
        let publishIndex = try #require(snapshot.events.firstIndex(of: "publish"))
        let lastMove = try #require(snapshot.events.lastIndex(where: { $0.hasPrefix("move:") }))
        let firstRetire = try #require(snapshot.events.firstIndex(where: { $0.hasPrefix("retire:") }))
        let lastRetire = try #require(snapshot.events.lastIndex(where: { $0.hasPrefix("retire:") }))
        let verifiedIndex = try #require(snapshot.events.firstIndex(of: "observe:committed"))
        let adoptionIndex = try #require(snapshot.events.firstIndex(of: "adopt"))
        let clearIndex = try #require(snapshot.events.firstIndex(of: "clear-journal"))
        #expect(lastMove < publishIndex)
        #expect(publishIndex < verifiedIndex)
        #expect(verifiedIndex < firstRetire)
        #expect(lastRetire < adoptionIndex)
        #expect(adoptionIndex < clearIndex)
        #expect(snapshot.everyEffectHadDurableIntent)
    }

    @Test("a killed process resumes every effect without rotating credentials again")
    func processDeathAtEveryEffect() async throws {
        let backend = ResetBackend(failAfter: [.lock, .move, .publish, .retireProfile, .retireHousehold, .adopt])
        let keys = KeySequence()
        var executor = makeExecutor(backend, keys: keys)
        do {
            _ = try await executor.start(directory: try directory(), householdKey: Data(repeating: 4, count: 32),
                                         fence: fence)
        } catch ResetBackend.Failure.killed {}

        var complete = false
        for _ in 0..<100 where !complete {
            executor = makeExecutor(backend, keys: keys)
            do {
                complete = try await executor.resume()?.phase == .complete
            } catch ResetBackend.Failure.killed {}
        }
        #expect(complete)
        #expect(keys.calls == 4, "one household plus three profile successor keys are generated once")
        let snapshot = await backend.snapshot()
        #expect(snapshot.retiredProfiles == liveIDs)
        #expect(snapshot.retiredHousehold)
        #expect(snapshot.journalCleared)
        #expect(snapshot.successorAdopted)
        #expect(snapshot.events.filter { $0 == "adopt" }.count == 1,
                "a lost adoption response is settled by readback, not a second credential install")
        #expect(snapshot.everyEffectHadDurableIntent)
        #expect(await backend.journal == nil, "old and provisional successor secrets leave secure journal storage")

        // Secure erasure, rather than a terminal journal, is what unblocks a future reset.
        let adoption = try #require(snapshot.adoption)
        let next = makeExecutor(backend, keys: keys)
        _ = try await next.start(directory: adoption.directory, householdKey: adoption.householdKey,
                                 fence: fence)
        #expect(keys.calls == 8)
    }

    @Test("an ambiguous publish is resolved by authenticated successor lookup")
    func ambiguousCommitLookup() async throws {
        let backend = ResetBackend(failAfter: [.publish])
        let executor = makeExecutor(backend, keys: KeySequence())
        var status: ProfileKeyResetExecutor.Status?
        do {
            status = try await executor.start(directory: try directory(),
                                              householdKey: Data(repeating: 4, count: 32), fence: fence)
        } catch ResetBackend.Failure.killed {}
        for _ in 0..<50 where status?.phase != .complete {
            do { status = try await executor.resume() } catch ResetBackend.Failure.killed { }
        }
        #expect(status?.phase == .complete)
        let snapshot = await backend.snapshot()
        #expect(snapshot.events.filter { $0 == "publish" }.count == 1)
        #expect(snapshot.events.contains("observe:committed"))
    }

    @Test("an unavailable or newer profile stops before publication and leaves every old library live")
    func profileMoveFailureFailsClosed() async throws {
        let backend = ResetBackend(profileFailure: liveIDs[1])
        let executor = makeExecutor(backend, keys: KeySequence())
        _ = try await executor.start(directory: try directory(), householdKey: Data(repeating: 4, count: 32),
                                     fence: fence)
        var failureSeen = false
        for _ in 0..<12 where !failureSeen {
            do { _ = try await executor.resume() } catch ResetBackend.Failure.unavailable {
                failureSeen = true
            }
        }
        #expect(failureSeen)
        let snapshot = await backend.snapshot()
        #expect(snapshot.publish == nil)
        #expect(snapshot.retiredProfiles.isEmpty)
        #expect(!snapshot.retiredHousehold)
    }

    @Test("corrupt durable evidence cannot omit a live profile or skip to retirement")
    func corruptJournalFailsClosed() async throws {
        let backend = ResetBackend()
        let executor = makeExecutor(backend, keys: KeySequence())
        _ = try await executor.start(directory: try directory(), householdKey: Data(repeating: 4, count: 32),
                                     fence: fence)
        var journal = try #require(await backend.journal)
        journal.profiles.removeLast()
        journal.householdCommitted = true
        journal.oldHouseholdRetired = true
        journal.phase = .complete
        await backend.replaceJournal(journal)

        await #expect(throws: ProfileKeyResetExecutor.ResetError.corruptJournal) {
            _ = try await executor.resume()
        }
        let snapshot = await backend.snapshot()
        #expect(snapshot.publish == nil)
        #expect(snapshot.retiredProfiles.isEmpty)
    }

    @Test("a successor directory is exactly bound to the verified candidate keys")
    func successorDirectoryCannotBeSubstituted() async throws {
        let backend = ResetBackend()
        let executor = makeExecutor(backend, keys: KeySequence())
        var status = try await executor.start(directory: try directory(),
                                              householdKey: Data(repeating: 4, count: 32), fence: fence)
        for _ in 0..<20 where status.phase != .publishingHousehold {
            status = try #require(try await executor.resume())
        }
        #expect(status.phase == .publishingHousehold)
        var journal = try #require(await backend.journal)
        var successor = try #require(journal.successorDirectory?.object)
        var profiles = try #require(successor["profiles"]?.object)
        var owner = try #require(profiles[liveIDs[0]]?.object)
        var library = try #require(owner["library"]?.object)
        var value = try #require(library["value"]?.object)
        value["key"] = .string(Data(repeating: 120, count: 32).base64EncodedString())
        library["value"] = .object(value)
        owner["library"] = .object(library)
        profiles[liveIDs[0]] = .object(owner)
        successor["profiles"] = .object(profiles)
        journal.successorDirectory = .object(successor)
        await backend.replaceJournal(journal)

        await #expect(throws: ProfileKeyResetExecutor.ResetError.corruptJournal) {
            _ = try await executor.resume()
        }
        #expect(await backend.snapshot().publish == nil)
    }

    @Test("the reset stamp is fresh and makes every rotated register win a merge with the old directory")
    func resetStampConvergesOverOldDirectory() async throws {
        let backend = ResetBackend()
        let executor = makeExecutor(backend, keys: KeySequence())
        var status = try await executor.start(directory: try directory(),
                                              householdKey: Data(repeating: 4, count: 32), fence: fence)
        for _ in 0..<20 where status.phase != .publishingHousehold {
            status = try #require(try await executor.resume())
        }
        let journal = try #require(await backend.journal)
        let successor = try #require(journal.successorDirectory)
        let merged = try SyncCore.profilesMerge(journal.directory, successor)
        #expect(merged == successor)
        for id in liveIDs {
            let library = try #require(successor.object?["profiles"]?.object?[id]?.object?["library"]?.object)
            let stamp = try JSONDecoder().decode(WireStamp.self,
                                                 from: JSONEncoder().encode(try #require(library["at"])))
            #expect(stamp == journal.resetStamp)
        }
    }

    @Test("invalid and duplicate randomness is rejected before a lock or network effect")
    func badRandomnessFailsBeforeEffects() async throws {
        let backend = ResetBackend()
        let repeated = Data(repeating: 4, count: 32)
        let executor = ProfileKeyResetExecutor(io: backend, randomKey: { repeated },
                                               randomAttempt: { attempt })
        await #expect(throws: ProfileKeyResetExecutor.ResetError.randomKeyFailure) {
            _ = try await executor.start(directory: try directory(), householdKey: repeated, fence: fence)
        }
        let snapshot = await backend.snapshot()
        #expect(snapshot.events.isEmpty)
        #expect(await backend.journal == nil)
    }

    private let fence = ProfileKeyResetExecutor.Fence(
        generation: 14, head: String(repeating: "d", count: 64)
    )

    private func makeExecutor(_ backend: ResetBackend, keys: KeySequence) -> ProfileKeyResetExecutor {
        ProfileKeyResetExecutor(io: backend, randomKey: { try keys.next() }, randomAttempt: { attempt })
    }
}

private let attempt = "0123456789abcdef0123456789abcdef"
private let liveIDs = [
    "00112233445566778899aabbccddeeff",
    "11112222333344445555666677778888",
    "9999aaaabbbbccccddddeeeeffff0000",
]

private final class KeySequence: @unchecked Sendable {
    private let lock = NSLock()
    private var nextByte: UInt8 = 80
    private(set) var calls = 0

    func next() throws -> Data {
        lock.withLock {
            defer { nextByte += 1; calls += 1 }
            return Data(repeating: nextByte, count: 32)
        }
    }
}

private actor ResetBackend: ProfileKeyResetExecutorIO {
    enum Operation: Hashable { case lock, move, publish, retireProfile, retireHousehold, adopt }
    enum Failure: Error { case killed, unavailable }

    struct Snapshot {
        let events: [String]
        let moved: [String]
        let publish: ProfileKeyResetExecutor.HouseholdPublishRequest?
        let retiredProfiles: [String]
        let retiredHousehold: Bool
        let successorAdopted: Bool
        let adoption: ProfileKeyResetExecutor.AdoptionRequest?
        let journalCleared: Bool
        let everyEffectHadDurableIntent: Bool
    }

    var journal: ProfileKeyResetExecutor.Journal?
    private var failAfter: Set<Operation>
    private let profileFailure: String?
    private var events: [String] = []
    private var moved: Set<String> = []
    private var publish: ProfileKeyResetExecutor.HouseholdPublishRequest?
    private var retiredProfiles: Set<String> = []
    private var retiredHousehold = false
    private var adopted: ProfileKeyResetExecutor.AdoptionRequest?
    private var journalCleared = false
    private var durableIntent = true

    init(failAfter: Set<Operation> = [], profileFailure: String? = nil) {
        self.failAfter = failAfter
        self.profileFailure = profileFailure
    }

    func loadProfileResetJournal() -> ProfileKeyResetExecutor.Journal? { journal }

    func persistProfileResetJournal(_ journal: ProfileKeyResetExecutor.Journal) {
        self.journal = journal
        journalCleared = false
    }

    func clearProfileResetJournal(attempt: String) throws {
        guard journal?.attempt == attempt, adopted != nil else { throw Failure.unavailable }
        journal = nil
        journalCleared = true
        events.append("clear-journal")
    }

    func replaceJournal(_ journal: ProfileKeyResetExecutor.Journal) { self.journal = journal }

    func acquireProfileResetLocks(_ request: ProfileKeyResetExecutor.LockRequest) throws
        -> ProfileKeyResetExecutor.LockSet {
        durableIntent = durableIntent && journal?.phase == .prepared
        events.append("lock")
        let locks = ProfileKeyResetExecutor.LockSet(
            attempt: request.attempt,
            household: .init(libraryID: request.household.libraryID, value: "household-lock"),
            profiles: request.profiles.mapValues { .init(libraryID: $0.libraryID, value: "lock-\($0.libraryID)") }
        )
        try killOnce(.lock)
        return locks
    }

    func moveAndVerifyProfile(_ request: ProfileKeyResetExecutor.ProfileMoveRequest) throws
        -> ProfileKeyResetExecutor.VerifiedProfile {
        durableIntent = durableIntent && journal?.pending == .moveProfile(request.profile)
        if request.profile == profileFailure { throw Failure.unavailable }
        moved.insert(request.profile)
        events.append("move:\(request.profile)")
        let answer = ProfileKeyResetExecutor.VerifiedProfile(
            profile: request.profile,
            successorLibraryID: LibraryWire.Keys(libraryKey: SymmetricKey(data: request.newKey)).id,
            copiedHead: String(repeating: String(request.profile.first!), count: 64)
        )
        try killOnce(.move)
        return answer
    }

    func publishSuccessorHousehold(_ request: ProfileKeyResetExecutor.HouseholdPublishRequest) throws {
        durableIntent = durableIntent && journal?.pending == .verifyHousehold
        publish = request
        events.append("publish")
        try killOnce(.publish)
    }

    func observeSuccessorHousehold(_ request: ProfileKeyResetExecutor.HouseholdObservationRequest)
        -> ProfileKeyResetExecutor.HouseholdObservation {
        guard let publish else { events.append("observe:absent"); return .absent }
        let id = LibraryWire.Keys(libraryKey: SymmetricKey(data: request.successorKey)).id
        events.append("observe:committed")
        return .committed(libraryID: id, head: String(repeating: "e", count: 64), directory: publish.directory)
    }

    func retireProfileLibrary(_ request: ProfileKeyResetExecutor.ProfileRetirementRequest) throws {
        durableIntent = durableIntent && journal?.pending == .retireProfile(request.profile)
            && journal?.householdCommitted == true
        retiredProfiles.insert(request.profile)
        events.append("retire:\(request.profile)")
        try killOnce(.retireProfile)
    }

    func retireHouseholdLibrary(_ request: ProfileKeyResetExecutor.HouseholdRetirementRequest) throws {
        durableIntent = durableIntent && journal?.pending == .retireHousehold
            && journal?.householdCommitted == true
        retiredHousehold = true
        events.append("retire:household")
        try killOnce(.retireHousehold)
    }

    func adoptSuccessor(_ request: ProfileKeyResetExecutor.AdoptionRequest) throws {
        durableIntent = durableIntent && journal?.pending == .verifyAdoption
            && journal?.oldHouseholdRetired == true
        adopted = request
        events.append("adopt")
        try killOnce(.adopt)
    }

    func successorIsAdopted(_ request: ProfileKeyResetExecutor.AdoptionRequest) -> Bool {
        let matches = adopted == request
        events.append(matches ? "observe:adopted" : "observe:not-adopted")
        return matches
    }

    func snapshot() -> Snapshot {
        Snapshot(events: events, moved: moved.sorted(), publish: publish,
                 retiredProfiles: retiredProfiles.sorted(), retiredHousehold: retiredHousehold,
                 successorAdopted: adopted != nil, adoption: adopted, journalCleared: journalCleared,
                 everyEffectHadDurableIntent: durableIntent)
    }

    private func killOnce(_ operation: Operation) throws {
        if failAfter.remove(operation) != nil { throw Failure.killed }
    }
}

private func directory() throws -> JSONValue {
    let owner = liveIDs[0]
    let kid = liveIDs[1]
    let adult = liveIDs[2]
    let deleted = "aaaaaaaabbbbccccddddeeeeffff0000"
    let json = """
    {"format":4,"kind":"profiles","schema":1,"owner":"\(owner)",
     "migration":{"version":1,"attempt":"fedcba9876543210fedcba9876543210",
      "source":{"generation":7,"head":"\(String(repeating: "a", count: 64))"},
      "backup":{"id":"backup-7","digest":"\(String(repeating: "b", count: 64))"},
      "ownerProfile":"\(owner)","ownerHead":"\(String(repeating: "c", count: 64))"},
     "profiles":{
      "\(owner)":\(entry(id: owner, role: "owner", keyByte: 17, clock: 1, deleted: false)),
      "\(kid)":\(entry(id: kid, role: "kid", keyByte: 34, clock: 10, deleted: false)),
      "\(adult)":\(entry(id: adult, role: "adult", keyByte: 51, clock: 20, deleted: false)),
      "\(deleted)":\(entry(id: deleted, role: "kid", keyByte: 68, clock: 30, deleted: true))}}
    """
    return try JSONValue.parse(Data(json.utf8))
}

private func entry(id: String, role: String, keyByte: UInt8, clock: Int, deleted: Bool) -> String {
    let key = Data(repeating: keyByte, count: 32).base64EncodedString()
    let age = role == "kid" ? "12" : "null"
    let unknown = role == "kid" ? "block" : "allow"
    return """
    {"id":"\(id)","role":"\(role)",
     "display":{"value":{"name":"\(role.capitalized)"},"at":[\(clock),0,"a1b2c3d4e5f60718"]},
     "library":{"value":{"keyVersion":1,"key":"\(key)"},"at":[\(clock),1,"a1b2c3d4e5f60718"]},
     "policy":{"value":{"maximumAge":\(age),"unknownRatings":"\(unknown)"},
               "at":[\(clock),2,"a1b2c3d4e5f60718"]},
     "deleted":{"value":\(deleted),"at":[\(clock),3,"a1b2c3d4e5f60718"]}}
    """
}
