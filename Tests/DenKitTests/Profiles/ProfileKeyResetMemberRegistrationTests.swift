import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// The parts of a compound reset that depend on den-edge's member registration and new-library rules: a library
/// vouches for its successor only once it is a registered member, registration is refused under the lock, and a
/// reset's declared successors are exempt from the new-library throttle.
@Suite("Profile key reset member registration, throttle exemption and retired answers")
struct ProfileKeyResetMemberRegistrationTests {
    private let attempt = String(repeating: "5", count: 32)

    private func index(of prefix: String, in requests: [String], after: Int = -1) -> Int? {
        requests.indices.first { $0 > after && requests[$0] == prefix }
    }

    /// A first write to a library that does not exist yet, naming `holder`'s member proof as a TV does.
    private func createLibrary(_ world: ProfileResetWorld, id: String, holder: LibraryWire.Keys) async throws -> Int {
        var request = URLRequest(url: world.url.appending(path: "lib/\(id)/batch"))
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"writes":[{"k":"aa","base":0,"v":"bb"}]}"#.utf8)
        request.setValue("token-\(id)", forHTTPHeaderField: "x-den-library-token")
        request.setValue("4", forHTTPHeaderField: "x-den-wire")
        request.setValue("\(holder.id):\(holder.member)", forHTTPHeaderField: "x-den-library-member")
        let (_, response) = try await world.edge.data(for: request)
        return response.statusCode
    }

    // MARK: Registration

    @Test("the household is registered before its source is observed, each profile just before its lock")
    func registrationOrder() async throws {
        let world = try ProfileResetWorld()
        try await world.service().reset()
        try world.expectCompleted()

        let requests = world.edge.requests
        #expect(world.edge.count("register") == 4, "the household and every profile library, once")
        let household = world.household.id
        let registered = try #require(index(of: "register:\(household)", in: requests))
        #expect(registered < (try #require(index(of: "source:\(household)", in: requests))),
                "registering moves the source, so it is observed after")
        #expect(registered < (try #require(index(of: "acquire:\(household)", in: requests))))
        for profile in world.profiles {
            let id = world.id(of: profile.key)
            let register = try #require(index(of: "register:\(id)", in: requests))
            #expect(register < (try #require(index(of: "source:\(id)", in: requests, after: register - 1))))
            #expect(register < (try #require(index(of: "acquire:\(id)", in: requests))),
                    "registration is refused once the library is locked")
            #expect(requests.filter { $0 == "register:\(id)" }.count == 1)
        }
    }

    @Test("a reset's successors start although the address's new-library budget is smaller than the reset")
    func declaredSuccessorsAreExempt() async throws {
        let world = try ProfileResetWorld()
        world.edge.mutate { $0.newPerWindow = 1 }
        try await world.service().reset()
        try world.expectCompleted()
        #expect(world.edge.state.withLock { $0.created } == 0, "none of the four successors was counted")
    }

    @Test("a successor named by a library that never registered is refused, and a registered one is throttled")
    func ordinaryCreationStaysGuarded() async throws {
        let world = try ProfileResetWorld()
        let holder = world.household
        let stranger = String(repeating: "e", count: 32)
        #expect(try await createLibrary(world, id: stranger, holder: holder) == 403, "not registered yet")
        try await world.backend().registerMember(.init(keys: holder, wire: 5))
        for count in 0..<3 {
            let id = String(repeating: String(count), count: 32)
            #expect(try await createLibrary(world, id: id, holder: holder) == 200, "within the budget")
        }
        #expect(try await createLibrary(world, id: stranger, holder: holder) == 429, "no lock declared it")
    }

    @Test("registering is idempotent and refused once the library is locked by a reset")
    func registrationRefusedUnderLock() async throws {
        let world = try ProfileResetWorld()
        let backend = world.backend()
        let member = ProfileResetLockClient.Library(keys: world.keys(world.profiles[0].key), wire: 4)
        try await backend.registerMember(member)
        try await backend.registerMember(member)
        #expect(world.edge.library(member.keys.id)?.registered == true)

        let locked = try ProfileResetWorld()
        let client = ProfileResetLockClient(http: locked.edge, baseURL: locked.url)
        let successors = locked.profiles.map {
            ProfileResetLockClient.Member(libraryId: locked.id(of: $0.key), successor: String(repeating: "7", count: 32))
        }.sorted { $0.libraryId < $1.libraryId }
        try await locked.commitSet(client, attempt: attempt, successor: String(repeating: "8", count: 32),
                                   memberSuccessors: successors)
        let target = ProfileResetLockClient.Library(keys: locked.keys(locked.profiles[0].key), wire: 4)
        await #expect(throws: ProfileKeyResetExecutor.PermanentFailure("409:migration_in_progress")) {
            try await locked.backend().registerMember(target)
        }
        await #expect(throws: ProfileKeyResetExecutor.PermanentFailure("409:migration_in_progress")) {
            _ = try await locked.backend().observeHousehold(key: locked.householdKey)
        }
    }

    // MARK: Real den-edge answers

    @Test("an abort with no lock held is 404 not_found, and means released")
    func abortWithoutLock() async throws {
        let world = try ProfileResetWorld()
        let client = ProfileResetLockClient(http: world.edge, baseURL: world.url)
        let household = ProfileResetLockClient.Library(keys: world.household, wire: 5)
        do {
            _ = try await client.abort(household, attempt: attempt)
            Issue.record("an abort with no lock should be refused")
        } catch ProfilesRuntime.ClientError.refused(let status, let code) {
            #expect(status == 404 && code == "not_found")
        }
        let released = try await world.backend().abortProfileReset(
            .init(attempt: attempt, oldKey: world.householdKey, locks: nil))
        #expect(released == .released)
    }

    @Test("a repeated acquire on a retired household is 410 library_moved, even with a stored answer")
    func acquireAfterRetirement() async throws {
        let world = try ProfileResetWorld()
        let client = ProfileResetLockClient(http: world.edge, baseURL: world.url)
        let household = ProfileResetLockClient.Library(keys: world.household, wire: 5)
        let successors = world.profiles.map {
            ProfileResetLockClient.Member(libraryId: world.id(of: $0.key), successor: String(repeating: "7", count: 32))
        }.sorted { $0.libraryId < $1.libraryId }
        let source = try await client.source(household)
        _ = try await client.acquireHousehold(household, attempt: attempt, expectedSource: source,
                                              successor: String(repeating: "8", count: 32), members: successors)
        world.edge.mutate { $0.libraries[world.household.id]?.retired = true }
        do {
            _ = try await client.acquireHousehold(household, attempt: attempt, expectedSource: source,
                                                  successor: String(repeating: "8", count: 32), members: successors)
            Issue.record("a retired household should refuse the repeat")
        } catch ProfilesRuntime.ClientError.refused(let status, let code) {
            #expect(status == 410 && code == "library_moved")
        }
        let takeover = String(repeating: "a", count: 32)
        do {
            _ = try await client.recover(household, attempt: takeover, expectedSource: source, successorToken: nil)
            Issue.record("a retired household should refuse a takeover")
        } catch ProfilesRuntime.ClientError.refused(let status, _) {
            #expect(status == 410)
        }
    }

    @Test("a repeated recovery on a retired household is settled by lookup; a stranger is told to defer")
    func recoveryAfterRetirement() async throws {
        let world = try ProfileResetWorld()
        let journal = try await world.leaveReset { $0.householdCommitted && !$0.profiles.contains(where: \.oldRetired) }
        world.secure.set(nil, for: .profileKeyResetJournal)
        let fixed = String(repeating: "c", count: 32)
        func service(attempt: String) -> ProfileKeyResetService {
            ProfileKeyResetService(backend: world.backend(), householdKey: world.householdKey,
                                   randomAttempt: { attempt })
        }
        #expect(try await service(attempt: fixed).recover(successorKey: journal.newHouseholdKey)
            == .retired(adopted: true))
        #expect(world.edge.library(world.household.id)?.retired == true)

        #expect(try await service(attempt: fixed).recover(successorKey: journal.newHouseholdKey)
            == .retired(adopted: true), "the recovery owner's repeat reads completed/retired")
        await #expect(throws: ProfileKeyResetService.Failure.anotherDeviceMustFinish) {
            _ = try await service(attempt: String(repeating: "d", count: 32))
                .recover(successorKey: journal.newHouseholdKey)
        }
    }
}
