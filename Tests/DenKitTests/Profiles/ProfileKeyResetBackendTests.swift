import CryptoKit
import Foundation
import Testing
@testable import DenKit

@Suite("Profile key reset backend against den-edge's §9.1 lock")
struct ProfileKeyResetBackendTests {
    // MARK: Whole reset

    @Test("a clean reset locks, moves, commits, retires household last and adopts the successor")
    func completeReset() async throws {
        let world = try ProfileResetWorld()
        try await world.service().reset()
        try world.expectCompleted()

        let requests = world.edge.requests
        let lastAcquire = try #require(requests.lastIndex { $0.hasPrefix("acquire:") })
        let firstBatch = try #require(requests.firstIndex { $0.hasPrefix("batch:") })
        let commit = try #require(requests.firstIndex { $0.hasPrefix("commit:") })
        let lastBatch = try #require(requests.lastIndex { $0.hasPrefix("batch:") })
        let retires = requests.indices.filter { requests[$0].hasPrefix("retire:") }
        #expect(requests[0] == "changes:\(world.household.id)", "the generation registration names")
        #expect(requests[1] == "register:\(world.household.id)", "the household is registered before it is observed")
        #expect(requests[2].hasPrefix("source:"))
        #expect(requests.first { $0.hasPrefix("acquire:") } == "acquire:\(world.household.id)", "household lock first")
        let profileAcquires = requests.filter { $0.hasPrefix("acquire:") }.dropFirst()
        #expect(Array(profileAcquires) == world.profiles.map { "acquire:\(world.id(of: $0.key))" }.sorted(),
                "members acquire in ascending library id")
        #expect(lastAcquire < firstBatch)
        #expect(lastBatch < commit)
        #expect(try #require(retires.first) > commit)
        #expect(requests[try #require(retires.last)] == "retire:\(world.household.id)", "household retires last")
        #expect(retires.count == 4)
    }

    @Test("profile reset preserves a bodyless library 426 for its owning app runtime")
    func bodylessUpgradeRequiredEscapesService() async throws {
        let world = try ProfileResetWorld()
        world.edge.refuseNextLibraryRequest()

        await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: nil)) {
            try await world.service().reset()
        }
        #expect(world.edge.requests.count == 1)
        #expect(try await world.backend().loadProfileResetJournal() == nil)
    }

    @Test("profile reset preserves a bodyless 426 from lock acquisition")
    func lockAcquireUpgradeRequiredEscapesService() async throws {
        let world = try ProfileResetWorld()
        world.edge.refuse("acquire")

        await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: nil)) {
            try await world.service().reset()
        }
        #expect(world.edge.count("acquire") == 1)
        #expect(world.edge.count("batch") == 0, "no copy may start after the terminal lock refusal")
    }

    @Test("profile reset preserves a header-only 426 from successor commit")
    func successorCommitUpgradeRequiredEscapesService() async throws {
        let world = try ProfileResetWorld()
        world.edge.refuse("commit", minimum: 6)

        await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: 6)) {
            try await world.service().reset()
        }
        #expect(world.edge.count("commit") == 1)
        #expect(world.edge.count("retire") == 0, "retirement may not follow a terminal successor refusal")
    }

    @Test("a 426 while resolving a lost successor commit remains terminal")
    func successorCommitLookupUpgradeRequiredEscapesService() async throws {
        let world = try ProfileResetWorld()
        world.edge.loseResponse("commit")
        world.edge.refuseFirstLookupAfterCommit()

        await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: nil)) {
            try await world.service().reset()
        }
        #expect(world.edge.count("commit") == 1)
        let commit = try #require(world.edge.requests.firstIndex { $0.hasPrefix("commit:") })
        #expect(world.edge.requests.dropFirst(commit + 1).first?.hasPrefix("lookup:") == true)
        #expect(world.edge.count("retire") == 0)
    }

    @Test("a 426 while confirming an already-retired library remains terminal")
    func retirementLookupUpgradeRequiredEscapesService() async throws {
        let world = try ProfileResetWorld()
        world.edge.loseResponse("retire")
        await #expect(throws: (any Error).self) { try await world.service().reset() }
        world.edge.refuse("lookup")

        await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: nil)) {
            try await world.service().reset()
        }
        #expect(world.edge.count("lookup") >= 1)
    }

    @Test("every lost response is resolved by lookup-first replay and the reset still completes")
    func lostResponseAtEveryRequest() async throws {
        // One live profile still exercises all 8 request kinds (household + member) while keeping replay cost low.
        let baseline = try ProfileResetWorld(profileCount: 1)
        try await baseline.service().reset()
        let kinds = ["register", "source", "acquire", "changes", "batch", "lookup", "commit", "retire"]
        let counts = kinds.map { ($0, baseline.edge.count($0)) }
        #expect(counts.allSatisfy { $0.1 > 0 })

        for (kind, count) in counts {
            for nth in 0..<count {
                let world = try ProfileResetWorld(profileCount: 1)
                world.edge.loseResponse(kind, nth: nth)
                var finished = false
                var interrupted = false
                for _ in 0..<6 where !finished {
                    do {
                        try await world.service().reset()
                        finished = true
                    } catch { interrupted = true }
                }
                #expect(finished, "\(kind) #\(nth) did not complete")
                // A lost commit answer is settled by lookup inside the same step, and a lost read inside a library
                // pull is repeated by the §12 primitive itself, so neither has to interrupt the reset.
                let settledInStep = kind == "commit" || kind == "changes"
                #expect(interrupted || settledInStep, "\(kind) #\(nth) was not actually interrupted")
                try world.expectCompleted()
                #expect(world.edge.count("commit") >= 1)
            }
        }
    }

    @Test("an ambiguous publish is settled by looking the household lock up, and is committed exactly once")
    func ambiguousPublishResolvedByLookup() async throws {
        let world = try ProfileResetWorld()
        world.edge.loseResponse("batch", nth: 3)
        await #expect(throws: (any Error).self) { try await world.service().reset() }
        let before = world.edge.requests.count
        try await world.service().reset()
        let replay = Array(world.edge.requests.dropFirst(before))
        let lookup = try #require(replay.firstIndex { $0 == "lookup:\(world.household.id)" })
        let commit = try #require(replay.firstIndex { $0.hasPrefix("commit:") })
        #expect(lookup < commit)
        #expect(world.edge.count("commit") == 1)
        try world.expectCompleted()
    }

    @Test("a lost successor-commit response is settled by lookup, not by a second commit")
    func lostCommitResponse() async throws {
        let world = try ProfileResetWorld()
        world.edge.loseResponse("commit")
        try await world.service().reset()
        #expect(world.edge.count("commit") == 1)
        let lookups = world.edge.requests.drop { !$0.hasPrefix("commit:") }.filter { $0 == "lookup:\(world.household.id)" }
        #expect(!lookups.isEmpty, "the household lock was looked up after the commit's answer was lost")
        try world.expectCompleted()
    }

    @Test("the journal lives in the device-only Keychain and holds every key until the successor is adopted")
    func journalIsSecureAndErased() async throws {
        let world = try ProfileResetWorld()
        let backend = world.backend()
        let executor = ProfileKeyResetExecutor(io: backend)
        let observed = try await backend.observeHousehold(key: world.householdKey)
        _ = try await executor.start(directory: observed.directory, householdKey: world.householdKey,
                                     fence: observed.fence)
        #expect(SecretKey.profileKeyResetJournal.isDeviceOnly)
        let journal = try #require(try await backend.loadProfileResetJournal())
        #expect(journal.oldHouseholdKey == world.householdKey)
        #expect(journal.profiles.count == 3)
        #expect(world.secure.hasValue(for: .profileKeyResetJournal))
        try await world.service().reset()
        #expect(world.secure.read(.profileKeyResetJournal) == .missing)
        try world.expectCompleted()
    }

    @Test("a concurrent household-key change wins and the reset journal preserves every recovery key")
    func changedHouseholdKeyRefusesAdoptionAndPreservesJournal() async throws {
        let world = try ProfileResetWorld()
        let journal = try await world.leaveReset { $0.pending == .adoptSuccessor }
        let winner = Data(repeating: 211, count: 32)
        world.secure.set(winner.base64EncodedString(), for: .libraryKey)

        await #expect(throws: ProfileKeyResetHouseholdKeyError.currentKeyChanged) {
            _ = try await world.service().resume()
        }

        #expect(world.secure.read(.libraryKey) == .value(winner.base64EncodedString()),
                "a stale journal must not overwrite a newer local credential")
        let preserved = try #require(try await world.backend().loadProfileResetJournal())
        #expect(preserved.attempt == journal.attempt)
        #expect(preserved.oldHouseholdKey == journal.oldHouseholdKey)
        #expect(preserved.newHouseholdKey == journal.newHouseholdKey)
        #expect(preserved.profiles == journal.profiles)
        #expect(preserved.pending == .verifyAdoption,
                "the durable lookup-first marker remains resumable after a refused install")
    }

    @Test("a corrupt journal fails closed instead of starting a second reset")
    func corruptJournal() async throws {
        let world = try ProfileResetWorld()
        world.secure.set("not base64 json", for: .profileKeyResetJournal)
        await #expect(throws: (any Error).self) { try await world.service().reset() }
        #expect(world.edge.count("acquire") == 0)
    }

    // MARK: Abort

    @Test("an owner abort releases the whole set in one household commit and discards the journal")
    func ownerAbort() async throws {
        let world = try ProfileResetWorld()
        let backend = world.backend()
        let executor = ProfileKeyResetExecutor(io: backend)
        let observed = try await backend.observeHousehold(key: world.householdKey)
        _ = try await executor.start(directory: observed.directory, householdKey: world.householdKey,
                                     fence: observed.fence)
        for _ in 0..<5 { _ = try await executor.resume() }
        #expect(world.edge.count("batch") > 0, "profiles were already being moved")

        try await executor.abort()
        #expect(world.edge.reset(world.household.id)?.state == "aborted")
        #expect(world.edge.count("abort") == 1)
        #expect(try await backend.loadProfileResetJournal() == nil)
        for profile in world.profiles { #expect(world.edge.library(world.id(of: profile.key))?.retired == false) }
        #expect(world.edge.count("retire") == 0)

        // A retry generates entirely new keys and succeeds: the void member locks no longer refuse anything.
        try await world.service().reset()
        try world.expectCompleted()
    }

    @Test("a non-retryable refusal before the commit aborts by itself and discards the journal")
    func permanentRefusalAborts() async throws {
        let world = try ProfileResetWorld(extraRow: (profile: 1, name: "mystery"))
        let backend = world.backend()
        let executor = ProfileKeyResetExecutor(io: backend)
        let observed = try await backend.observeHousehold(key: world.householdKey)
        var status = try await executor.start(directory: observed.directory, householdKey: world.householdKey,
                                              fence: observed.fence)
        var error: (any Error)?
        for _ in 0..<20 where error == nil {
            do { status = try #require(try await executor.resume()) } catch let thrown { error = thrown }
        }
        #expect(status.phase != .complete)
        #expect(error as? ProfileKeyResetExecutor.ResetError == .aborted("update_required"))
        #expect(world.edge.reset(world.household.id)?.state == "aborted")
        #expect(try await backend.loadProfileResetJournal() == nil)
        #expect(world.edge.count("retire") == 0)
    }

    @Test("a household that changed since it was observed aborts before any member is locked")
    func staleFenceAborts() async throws {
        let world = try ProfileResetWorld()
        let backend = world.backend()
        let executor = ProfileKeyResetExecutor(io: backend)
        let observed = try await backend.observeHousehold(key: world.householdKey)
        world.edge.mutate { state in
            state.libraries[world.household.id]?.head += 1
            state.libraries[world.household.id]?.counter += 1
        }
        await #expect(throws: ProfileKeyResetExecutor.ResetError.aborted("409:migration_source_changed")) {
            _ = try await executor.start(directory: observed.directory, householdKey: world.householdKey,
                                         fence: observed.fence)
        }
        #expect(try await backend.loadProfileResetJournal() == nil)
        #expect(world.edge.reset(world.household.id) == nil)
    }

    @Test("an abort that finds the commit already landed refuses to release and resumes forward")
    func abortAfterCommitIsRefused() async throws {
        let world = try ProfileResetWorld()
        let backend = world.backend()
        let executor = ProfileKeyResetExecutor(io: backend)
        let observed = try await backend.observeHousehold(key: world.householdKey)
        _ = try await executor.start(directory: observed.directory, householdKey: world.householdKey,
                                     fence: observed.fence)
        try await world.advance(executor, backend) { $0.householdCommitted }
        await #expect(throws: ProfileKeyResetExecutor.ResetError.alreadyCommitted) { try await executor.abort() }
        #expect(world.edge.reset(world.household.id)?.state == "committed")
        try await world.service().reset()
        try world.expectCompleted()
    }

    // MARK: Recovery

    @Test("recovery before the successor commit aborts the reset with a single household commit")
    func recoveryOpenAborts() async throws {
        let world = try ProfileResetWorld()
        try await world.leaveReset { $0.locks != nil }
        world.secure.set(nil, for: .profileKeyResetJournal)
        #expect(try await world.service().recover() == .aborted)
        #expect(world.edge.reset(world.household.id)?.state == "aborted")
        #expect(world.edge.count("retire") == 0)
        try await world.service().reset()
        try world.expectCompleted()
    }

    @Test("proofless recovery of a committed reset is the rollback itself")
    func recoveryCommittedRollsBack() async throws {
        let world = try ProfileResetWorld()
        try await world.leaveReset { $0.householdCommitted && !$0.oldHouseholdRetired
            && !$0.profiles.contains(where: \.oldRetired) }
        world.secure.set(nil, for: .profileKeyResetJournal)
        #expect(try await world.service().recover() == .rolledBack)
        #expect(world.edge.reset(world.household.id)?.state == "aborted")
        #expect(world.edge.count("retire") == 0, "nothing was retired")
    }

    @Test("proofless recovery once retirement began is refused: another device must finish it")
    func recoveryRetiringNeedsAnotherDevice() async throws {
        let world = try ProfileResetWorld()
        try await world.leaveReset { $0.profiles.contains(where: \.oldRetired) && !$0.oldHouseholdRetired }
        world.secure.set(nil, for: .profileKeyResetJournal)
        await #expect(throws: ProfileKeyResetService.Failure.anotherDeviceMustFinish) {
            _ = try await world.service().recover()
        }
        #expect(world.edge.reset(world.household.id)?.state == "retiring")
    }

    @Test("recovery with proof of the successor key finishes retirement and adopts the key")
    func recoveryWithProofRetires() async throws {
        let world = try ProfileResetWorld()
        let journal = try await world.leaveReset { $0.householdCommitted && !$0.profiles.contains(where: \.oldRetired) }
        world.secure.set(nil, for: .profileKeyResetJournal)
        let outcome = try await world.service().recover(successorKey: journal.newHouseholdKey)
        #expect(outcome == .retired(adopted: true))
        for profile in journal.profiles { #expect(world.edge.library(profile.oldLibraryID)?.retired == true) }
        #expect(world.edge.library(world.household.id)?.retired == true)
        #expect(world.secure.read(.libraryKey) == .value(journal.newHouseholdKey.base64EncodedString()))
    }

    @Test("recovery with proof also finishes a reset the original owner left partly retired")
    func recoveryWithProofCompletesRetiring() async throws {
        let world = try ProfileResetWorld()
        let journal = try await world.leaveReset { $0.profiles.contains(where: \.oldRetired) && !$0.oldHouseholdRetired }
        world.secure.set(nil, for: .profileKeyResetJournal)
        #expect(world.edge.reset(world.household.id)?.state == "retiring")
        let outcome = try await world.service().recover(successorKey: journal.newHouseholdKey)
        #expect(outcome == .retired(adopted: true))
        for profile in journal.profiles { #expect(world.edge.library(profile.oldLibraryID)?.retired == true) }
        #expect(world.edge.reset(world.household.id)?.state == "retired")
    }

    @Test("a proof offered before the successor exists is refused and recovery falls back to the abort")
    func recoveryProofBeforeSuccessorExists() async throws {
        let world = try ProfileResetWorld()
        let journal = try await world.leaveReset { $0.locks != nil }
        world.secure.set(nil, for: .profileKeyResetJournal)
        #expect(try await world.service().recover(successorKey: journal.newHouseholdKey) == .aborted)
        #expect(world.edge.reset(world.household.id)?.state == "aborted")
    }

    @Test("a journaled executor whose lock was recovered stops, and discards when the recovery aborted")
    func journaledExecutorSeesRecovery() async throws {
        let world = try ProfileResetWorld()
        try await world.leaveReset { $0.locks != nil }
        #expect(try await world.service().recover() == .aborted)
        await #expect(throws: ProfileKeyResetService.Failure.aborted("recovered")) {
            _ = try await world.service().resume()
        }
        #expect(world.secure.read(.profileKeyResetJournal) == .missing)
    }

    @Test("a journaled executor adopts its own successor after a recovery with proof retired everything")
    func journaledExecutorAdoptsAfterRecoveryRetired() async throws {
        let world = try ProfileResetWorld()
        let journal = try await world.leaveReset { $0.householdCommitted && !$0.profiles.contains(where: \.oldRetired) }
        _ = try await world.service().recover(successorKey: journal.newHouseholdKey)
        world.secure.set(world.householdKey.base64EncodedString(), for: .libraryKey)
        try await world.service().reset()
        try world.expectCompleted(newKey: journal.newHouseholdKey)
    }

    @Test("a recovery attempt waits while another recovery's takeover has no outcome yet")
    func journaledExecutorWaitsForRecovery() async throws {
        let world = try ProfileResetWorld()
        let journal = try await world.leaveReset { $0.householdCommitted && !$0.profiles.contains(where: \.oldRetired) }
        // A proven takeover that has not retired anything yet.
        let proof = LibraryWire.Keys(libraryKey: SymmetricKey(data: journal.newHouseholdKey)).token
        let lock = ProfileResetLockClient(http: world.edge, baseURL: world.url)
        let library = ProfileResetLockClient.Library(keys: world.household, wire: 5)
        let source = try await lock.source(library)
        _ = try await lock.recover(library, attempt: String(repeating: "a", count: 32), expectedSource: source,
                                   successorToken: proof)
        await #expect(throws: ProfileKeyResetService.Failure.recoveryInProgress) {
            _ = try await world.service().resume()
        }
        #expect(world.secure.hasValue(for: .profileKeyResetJournal), "the journal keeps the keys while it waits")
    }
}
