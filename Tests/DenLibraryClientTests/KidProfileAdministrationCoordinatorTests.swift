@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Synchronization
import Testing

@MainActor
@Suite("Shared Kid profile administration")
struct KidProfileAdministrationCoordinatorTests {
    @MainActor
    private final class AuthorityState {
        var current = true
    }

    private actor Creation: KidProfileCreating {
        let entry: ProfileDirectory.Entry
        var pending = false
        var upgradeMinimum: Int??
        private(set) var expectedGenerations: [String?] = []
        private(set) var discardCount = 0

        init(entry: ProfileDirectory.Entry) { self.entry = entry }

        func setPending(_ value: Bool) { pending = value }
        func refuseUpgrade(minimum: Int?) { upgradeMinimum = .some(minimum) }

        func status() -> KidProfileCreationEngine.Status? {
            pending ? .init(phase: .reconciling, profileID: entry.id.rawValue,
                            name: entry.display.name, maximumAge: entry.policy.maximumAge ?? 0) : nil
        }

        func create(name: String, avatar: String?, maximumAge: Int,
                    expectedHouseholdGeneration: String?) throws -> ProfileDirectory.Entry {
            if case .some(let minimum) = upgradeMinimum {
                throw LibraryLogClient.LogError.upgradeRequired(minimum: minimum)
            }
            expectedGenerations.append(expectedHouseholdGeneration)
            return entry
        }

        func resume(expectedHouseholdGeneration: String?) -> ProfileDirectory.Entry? {
            expectedGenerations.append(expectedHouseholdGeneration)
            return entry
        }

        func discardSavedAttempt() { discardCount += 1 }
    }

    private actor Policy: KidProfilePolicySetting {
        private(set) var expectedGenerations: [String?] = []
        var upgradeMinimum: Int??

        func refuseUpgrade(minimum: Int?) { upgradeMinimum = .some(minimum) }

        func set(profile: ProfileDirectory.ProfileID, maximumAge: Int?,
                 unknownRatings: ProfileDirectory.UnknownRatings,
                 expectedHouseholdGeneration: String?,
                 isAuthorized: @escaping @MainActor @Sendable () -> Bool) async throws
            -> KidProfilePolicyEngine.Outcome {
            if case .some(let minimum) = upgradeMinimum {
                throw LibraryLogClient.LogError.upgradeRequired(minimum: minimum)
            }
            expectedGenerations.append(expectedHouseholdGeneration)
            guard await isAuthorized() else { throw KidProfilePolicyEngine.PolicyError.superseded }
            return .changed
        }
    }

    @Test("bodyless creation 426 is promoted before the administration result escapes")
    func creationUpgradePromotion() async throws {
        let creation = Creation(entry: kidEntry())
        await creation.refuseUpgrade(minimum: nil)
        let observed = Mutex<Int??>(nil)
        let coordinator = KidProfileAdministrationCoordinator(
            creation: creation, policy: Policy(),
            authorize: { _, _ in .init(token: "authority", householdGeneration: "generation-7") },
            isCurrent: { _ in true },
            rememberUpdateRequired: { minimum in observed.withLock { $0 = .some(minimum) } }
        )

        await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: nil)) {
            try await coordinator.createKid(name: "Kid", maximumAge: 10, ownerPIN: "1234")
        }
        #expect(observed.withLock { $0 } != nil)
    }

    @Test("policy 426 retains its minimum and promotes the shared household authority")
    func policyUpgradePromotion() async throws {
        let policy = Policy()
        await policy.refuseUpgrade(minimum: 6)
        let observed = Mutex<Int??>(nil)
        let coordinator = KidProfileAdministrationCoordinator(
            creation: Creation(entry: kidEntry()), policy: policy,
            authorize: { _, _ in .init(token: "authority", householdGeneration: "generation-7") },
            isCurrent: { _ in true },
            rememberUpdateRequired: { minimum in observed.withLock { $0 = .some(minimum) } }
        )

        await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: 6)) {
            try await coordinator.setKidPolicy(
                profile: kidEntry().id, maximumAge: 8, unknownRatings: .block
            )
        }
        #expect(observed.withLock { $0 } == .some(6))
    }

    /// Holds immediately before the durable mutation and deliberately ignores task cancellation. Only the exact
    /// authority callback can prevent a retired caller from committing after the hold is released.
    private actor HeldPolicy: KidProfilePolicySetting {
        private var arrivalWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        private var arrived = false
        private(set) var writes = 0

        func set(profile: ProfileDirectory.ProfileID, maximumAge: Int?,
                 unknownRatings: ProfileDirectory.UnknownRatings,
                 expectedHouseholdGeneration: String?,
                 isAuthorized: @escaping @MainActor @Sendable () -> Bool) async throws
            -> KidProfilePolicyEngine.Outcome {
            arrived = true
            arrivalWaiter?.resume()
            arrivalWaiter = nil
            await withCheckedContinuation { releaseWaiter = $0 }
            guard await isAuthorized() else { throw KidProfilePolicyEngine.PolicyError.superseded }
            writes += 1
            return .changed
        }

        func arrival() async {
            if arrived { return }
            await withCheckedContinuation { arrivalWaiter = $0 }
        }

        func release() {
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }

    @Test("fresh PIN authority and household generation fence reach Kid creation")
    func creationAuthority() async throws {
        let creation = Creation(entry: kidEntry())
        let policy = Policy()
        let coordinator = KidProfileAdministrationCoordinator(
            creation: creation, policy: policy,
            authorize: { requirement, pin in
                guard requirement == .freshOwnerPIN, pin == "1234" else { return nil }
                return .init(token: "authority-1", householdGeneration: "generation-7")
            },
            isCurrent: { $0 == "authority-1" }
        )

        await #expect(throws: KidProfileAdministrationCoordinator.AdministrationError.unauthorized) {
            try await coordinator.createKid(name: "Kid", maximumAge: 10, ownerPIN: "0000")
        }
        let created = try await coordinator.createKid(name: "Kid", maximumAge: 10, ownerPIN: "1234")
        #expect(created.id == kidEntry().id)
        #expect(await creation.expectedGenerations == ["generation-7"])
    }

    @Test("a durable attempt cannot be relabelled by edited form values")
    func pendingCreationKeepsExactInput() async throws {
        let creation = Creation(entry: kidEntry())
        await creation.setPending(true)
        let coordinator = KidProfileAdministrationCoordinator(
            creation: creation, policy: Policy(),
            authorize: { _, _ in .init(token: "authority-1", householdGeneration: "generation-7") },
            isCurrent: { _ in true }
        )

        await #expect(throws: KidProfileAdministrationCoordinator.AdministrationError.pendingCreation(
            name: "Kid", maximumAge: 10
        )) {
            try await coordinator.createKid(name: "A different Kid", maximumAge: 14, ownerPIN: "1234")
        }
        #expect(await creation.expectedGenerations.isEmpty)
    }

    @Test("a late policy result is rejected after its caller authority changes")
    func policyGenerationFence() async throws {
        let creation = Creation(entry: kidEntry())
        let policy = Policy()
        let coordinator = KidProfileAdministrationCoordinator(
            creation: creation, policy: policy,
            authorize: { _, _ in .init(token: "old", householdGeneration: "generation-9") },
            isCurrent: { _ in false }
        )

        await #expect(throws: KidProfileAdministrationCoordinator.AdministrationError.superseded) {
            try await coordinator.setKidPolicy(
                profile: kidEntry().id, maximumAge: 8, unknownRatings: .block
            )
        }
        #expect(await policy.expectedGenerations.isEmpty)
    }

    @Test("replacement before a cancellation-resistant CAS cannot mutate the retired Kid")
    func policyAuthorityReachesCommitBoundary() async throws {
        let creation = Creation(entry: kidEntry())
        let policy = HeldPolicy()
        let authority = AuthorityState()
        let coordinator = KidProfileAdministrationCoordinator(
            creation: creation, policy: policy,
            authorize: { _, _ in .init(token: "kid-a-runtime", householdGeneration: "generation-9") },
            isCurrent: { authority.current && $0 == "kid-a-runtime" }
        )

        let write = Task {
            try await coordinator.setKidPolicy(
                profile: kidEntry().id, maximumAge: 8, unknownRatings: .block
            )
        }
        await policy.arrival()
        authority.current = false // profile/runtime replacement, including Kid -> Owner -> Kid ABA
        write.cancel()   // HeldPolicy intentionally ignores cancellation.
        await policy.release()

        await #expect(throws: KidProfilePolicyEngine.PolicyError.superseded) {
            try await write.value
        }
        #expect(await policy.writes == 0)
    }

    private func kidEntry() -> ProfileDirectory.Entry {
        .init(
            id: .init(rawValue: "11112222333344445555666677778888"), role: .kid,
            display: .init(name: "Kid", avatar: nil),
            library: .init(keyVersion: 1, key: Data(repeating: 7, count: 32)),
            policy: .init(maximumAge: 10, unknownRatings: .block), isDeleted: false
        )
    }
}
