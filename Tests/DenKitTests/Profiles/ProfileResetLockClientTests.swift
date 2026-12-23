import CryptoKit
import Foundation
import Testing
@testable import DenKit

// The route table is one case per documented route and refusal; splitting it would only scatter the table.
// swiftlint:disable cyclomatic_complexity function_body_length

@Suite("Profile reset lock client routes (profiles-v1 §9.1)")
struct ProfileResetLockClientTests {
    @Test("each route returns the documented status and body", arguments: [
        "source", "household acquire", "replay", "attempt mismatch", "second reset", "source changed",
        "profile before household", "lookup unknown", "commit locks incomplete", "commit not ready",
        "abort", "abort by stranger", "retire malformed", "retire without lock", "retire before commit",
        "retire successor mismatch", "retire stale generation", "household before members", "wrong wire",
        "lookup malformed", "retire without generation", "retired lookup by recovery owner",
    ])
    func routeTable(_ route: String) async throws {
        let world = try ProfileResetWorld()
        let client = ProfileResetLockClient(http: world.edge, baseURL: world.url)
        let household = ProfileResetLockClient.Library(keys: world.household, wire: 5)
        let member = ProfileResetLockClient.Library(keys: world.keys(world.profiles[0].key), wire: 4)
        let attempt = String(repeating: "1", count: 32)
        let successor = String(repeating: "c", count: 32)
        let memberSuccessors = world.profiles.map { ProfileResetLockClient.Member(
            libraryId: world.id(of: $0.key), successor: String(repeating: "d", count: 31) + String($0.id.first!)) }
            .sorted { $0.libraryId < $1.libraryId }

        func acquire() async throws -> ProfileResetLockClient.Answer {
            try await client.acquireHousehold(household, attempt: attempt, expectedSource: try await client.source(household),
                                              successor: successor, members: memberSuccessors)
        }
        func refusal(_ body: () async throws -> some Any) async -> (Int, String?)? {
            do { _ = try await body(); return nil } catch ProfilesRuntime.ClientError.refused(let status, let code) {
                return (status, code)
            } catch { return (-1, "\(error)") }
        }

        switch route {
        case "source":
            let source = try await client.source(household)
            #expect(source.generation == 3 && source.head.count == 64)
        case "household acquire":
            let answer = try await acquire()
            #expect(answer.state == "open" && answer.purpose == "key-reset" && answer.role == "household")
            #expect(answer.members == memberSuccessors && answer.successor == successor && answer.fence?.generation == 3)
        case "replay":
            let first = try await acquire()
            let again = try await client.acquireHousehold(household, attempt: attempt,
                                                          expectedSource: .init(generation: 3, head: first.fence!.head),
                                                          successor: successor, members: memberSuccessors)
            #expect(first == again)
        case "attempt mismatch":
            let first = try await acquire()
            let other = await refusal { try await client.acquireHousehold(
                household, attempt: attempt, expectedSource: .init(generation: 3, head: first.fence!.head),
                successor: String(repeating: "e", count: 32), members: memberSuccessors) }
            #expect(other?.0 == 409 && other?.1 == "migration_attempt_mismatch")
        case "second reset":
            let first = try await acquire()
            let other = await refusal { try await client.acquireHousehold(
                household, attempt: String(repeating: "2", count: 32),
                expectedSource: .init(generation: 3, head: first.fence!.head), successor: successor,
                members: memberSuccessors) }
            #expect(other?.0 == 409 && other?.1 == "migration_in_progress")
        case "source changed":
            let stale = await refusal { try await client.acquireHousehold(
                household, attempt: attempt, expectedSource: .init(generation: 3, head: String(repeating: "0", count: 64)),
                successor: successor, members: memberSuccessors) }
            #expect(stale?.0 == 409 && stale?.1 == "migration_source_changed")
        case "profile before household":
            let source = try await client.source(member)
            let early = await refusal { try await client.acquireProfile(
                member, attempt: attempt, expectedSource: source, successor: memberSuccessors[0].successor,
                household: world.household.id) }
            #expect(early?.0 == 409 && early?.1 == "migration_in_progress")
        case "lookup unknown":
            #expect(try await client.lookup(household, attempt: attempt) == nil)
        case "commit locks incomplete":
            _ = try await acquire()
            let early = await refusal { try await client.commitSuccessor(household, attempt: attempt, successor: successor) }
            #expect(early?.0 == 409 && early?.1 == "locks_incomplete")
        case "commit not ready":
            _ = try await acquire()
            for profile in world.profiles {
                let keys = world.keys(profile.key)
                let lib = ProfileResetLockClient.Library(keys: keys, wire: 4)
                let declared = try #require(memberSuccessors.first { $0.libraryId == keys.id })
                _ = try await client.acquireProfile(lib, attempt: attempt, expectedSource: try await client.source(lib),
                                                    successor: declared.successor, household: world.household.id)
            }
            let early = await refusal { try await client.commitSuccessor(household, attempt: attempt, successor: successor) }
            #expect(early?.0 == 409 && early?.1 == "successor_not_ready")
        case "abort":
            _ = try await acquire()
            let answer = try await client.abort(household, attempt: attempt)
            #expect(answer.state == "aborted" && answer.library == world.household.id)
            #expect(try await client.abort(household, attempt: attempt) == answer, "an aborted attempt replays")
        case "abort by stranger":
            _ = try await acquire()
            let stranger = await refusal { try await client.abort(household, attempt: String(repeating: "9", count: 32)) }
            #expect(stranger?.0 == 409 && stranger?.1 == "migration_in_progress")
        case "retire malformed":
            let malformed = await refusal { try await client.retire(member, attempt: "bad", successor: successor, generation: "g1") }
            #expect(malformed?.0 == 400)
        case "retire without lock":
            let none = await refusal { try await client.retire(member, attempt: attempt, successor: successor, generation: "g1") }
            #expect(none?.0 == 409 && none?.1 == "lock_not_held")
        case "retire before commit":
            _ = try await acquire()
            let early = await refusal { try await client.retire(household, attempt: attempt, successor: successor, generation: "g1") }
            #expect(early?.0 == 409 && early?.1 == "successor_not_committed")
        case "retire successor mismatch":
            _ = try await acquire()
            let wrong = await refusal { try await client.retire(household, attempt: attempt,
                                                                successor: String(repeating: "f", count: 32), generation: "g1") }
            #expect(wrong?.0 == 409 && wrong?.1 == "successor_mismatch")
        case "retire stale generation":
            try await world.commitSet(client, attempt: attempt, successor: successor, memberSuccessors: memberSuccessors)
            let stale = await refusal { try await client.retire(member, attempt: attempt,
                                                                successor: memberSuccessors.first { $0.libraryId == member.keys.id }!.successor,
                                                                generation: "g2") }
            #expect(stale?.0 == 409 && stale?.1 == "generation_changed")
        case "household before members":
            try await world.commitSet(client, attempt: attempt, successor: successor, memberSuccessors: memberSuccessors)
            let early = await refusal { try await client.retire(household, attempt: attempt, successor: successor, generation: "g1") }
            #expect(early?.0 == 409 && early?.1 == "locks_held")
            try await client.retire(member, attempt: attempt,
                                    successor: memberSuccessors.first { $0.libraryId == member.keys.id }!.successor,
                                    generation: "g1")
            let again = await refusal { try await client.retire(member, attempt: String(repeating: "7", count: 32),
                                                                successor: successor, generation: "g1") }
            #expect(again?.0 == 410 && again?.1 == "library_moved")
        case "lookup malformed":
            let bad = await refusal { try await client.lookup(household, attempt: "NOT-an-attempt") }
            #expect(bad?.0 == 400 && bad?.1 == "bad_request")
        case "retire without generation":
            try await world.commitSet(client, attempt: attempt, successor: successor, memberSuccessors: memberSuccessors)
            let missing = await refusal { try await client.retire(member, attempt: attempt,
                                                                  successor: memberSuccessors.first { $0.libraryId == member.keys.id }!.successor,
                                                                  generation: "") }
            #expect(missing?.0 == 409 && missing?.1 == "generation_changed")
        case "retired lookup by recovery owner":
            // A recovery with proof finishes the household: it reads back `completed`, the replaced attempt `recovered`.
            try await world.commitSet(client, attempt: attempt, successor: successor, memberSuccessors: memberSuccessors)
            let recovery = String(repeating: "a", count: 32)
            let source = try await client.source(household)
            let token = world.keys(Data(repeating: 99, count: 32)).token
            _ = try await client.recover(household, attempt: recovery, expectedSource: source, successorToken: token)
            for profile in world.profiles {
                let keys = world.keys(profile.key)
                try await client.retire(.init(keys: keys, wire: 4), attempt: recovery,
                                        successor: memberSuccessors.first { $0.libraryId == keys.id }!.successor, generation: "g1")
            }
            try await client.retire(household, attempt: recovery, successor: successor, generation: "g1")
            let finished = try #require(try await client.lookup(household, attempt: recovery))
            #expect(finished.state == "completed" && finished.outcome == "retired")
            let replaced = try #require(try await client.lookup(household, attempt: attempt))
            #expect(replaced.state == "recovered" && replaced.recovery == recovery && replaced.outcome == "retired")
            let memberLookup = try #require(try await client.lookup(member, attempt: recovery))
            #expect(memberLookup.state == "retired", "a member's authority follows the household's current owner")
        case "wrong wire":
            await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: 5)) {
                try await client.source(.init(keys: world.household, wire: 4))
            }
        default:
            Issue.record("unknown route \(route)")
        }
    }
}
// swiftlint:enable cyclomatic_complexity function_body_length
