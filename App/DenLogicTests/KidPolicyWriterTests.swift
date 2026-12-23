import DenKit
import Foundation
import Testing
@testable import Den

/// The Age limit screen's write: wrong PIN refused and nothing written, the right PIN changes the policy.
@MainActor
@Suite("Kid Age limit write")
struct KidPolicyWriterTests {
    @MainActor
    private final class AuthorityState {
        var current = true
    }

    private struct Policy: Equatable {
        let maximumAge: Int?
        let unknownRatings: ProfileDirectory.UnknownRatings
    }

    private actor Directory: KidPolicyWriting {
        private(set) var policy = Policy(maximumAge: 12, unknownRatings: .block)
        private(set) var writes = 0

        func set(profile: ProfileDirectory.ProfileID, maximumAge: Int?,
                 unknownRatings: ProfileDirectory.UnknownRatings,
                 isAuthorized: @escaping @MainActor @Sendable () -> Bool) async throws
            -> KidProfilePolicyEngine.Outcome {
            guard await isAuthorized() else { throw KidPolicyWriter.WriteError.superseded }
            let next = Policy(maximumAge: maximumAge, unknownRatings: unknownRatings)
            guard next != policy else { return .unchanged }
            policy = next
            writes += 1
            return .changed
        }
    }

    private actor HeldDirectory: KidPolicyWriting {
        private var arrivalWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        private var arrived = false
        private(set) var policy = Policy(maximumAge: 12, unknownRatings: .block)
        private(set) var writes = 0

        func set(profile: ProfileDirectory.ProfileID, maximumAge: Int?,
                 unknownRatings: ProfileDirectory.UnknownRatings,
                 isAuthorized: @escaping @MainActor @Sendable () -> Bool) async throws
            -> KidProfilePolicyEngine.Outcome {
            arrived = true
            arrivalWaiter?.resume()
            arrivalWaiter = nil
            await withCheckedContinuation { releaseWaiter = $0 }
            guard await isAuthorized() else { throw KidPolicyWriter.WriteError.superseded }
            policy = Policy(maximumAge: maximumAge, unknownRatings: unknownRatings)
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

    private actor Readbacks {
        private(set) var count = 0
        var hasNone: Bool { count < 1 }
        func accept() -> Bool { count += 1; return true }
    }

    private let kid = ProfileDirectory.ProfileID(rawValue: String(repeating: "b", count: 32))

    private func operation() -> AppModel.KidPolicyOperationAuthority {
        .init(
            id: UUID(),
            source: .init(
                runtimeAuthorityID: "kid-runtime", profile: kid, householdGeneration: "generation-1"
            ),
            sourceProfileBoundary: 0,
            sourcePINAuthorityGeneration: 1,
            sourcePresentationGeneration: 1
        )
    }

    private func controls() -> ParentalControls {
        let controls = ParentalControls(secure: InMemorySecureStore(),
                                        defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        controls.setPIN("1234")
        return controls
    }

    @Test("a wrong Owner PIN opens nothing and the policy is not written; the right one changes it")
    func pinGatesTheWrite() async throws {
        let controls = controls()
        let directory = Directory()
        let writer = KidPolicyWriter(controls: controls, engine: directory)

        // Settings stay locked behind a wrong PIN, and the write refuses on its own besides.
        #expect(!controls.unlockSettings(pin: "0000"))
        await #expect(throws: KidPolicyWriter.WriteError.locked) {
            try await writer.set(
                profile: kid, maximumAge: 8, unknownRatings: .block, isAuthorized: { true }
            )
        }
        #expect(await directory.writes == 0)
        #expect(await directory.policy.maximumAge == 12)

        #expect(controls.unlockSettings(pin: "1234"))
        #expect(try await writer.set(
            profile: kid, maximumAge: 8, unknownRatings: .block, isAuthorized: { true }
        ) == .changed)
        #expect(await directory.policy == Policy(maximumAge: 8, unknownRatings: .block))
        #expect(try await writer.set(
            profile: kid, maximumAge: nil, unknownRatings: .allow, isAuthorized: { true }
        ) == .changed)
        #expect(await directory.policy == Policy(maximumAge: nil, unknownRatings: .allow))

        // A profile change relocks: the next write needs the PIN again.
        controls.relockSettings()
        await #expect(throws: KidPolicyWriter.WriteError.locked) {
            try await writer.set(
                profile: kid, maximumAge: 6, unknownRatings: .block, isAuthorized: { true }
            )
        }
        #expect(await directory.writes == 2)
    }

    @Test("retired mutation cannot commit or publish stale UI; current mutation reads back")
    func mutationOwnsCommitAndReadback() async throws {
        let controls = controls()
        #expect(controls.unlockSettings(pin: "1234"))

        let retiredDirectory = HeldDirectory()
        let retiredReadbacks = Readbacks()
        let retired = KidPolicyMutation()
        let retiredAuthority = AuthorityState()
        let retiredStart = retired.start(
            writer: KidPolicyWriter(controls: controls, engine: retiredDirectory),
            operation: operation(),
            request: .init(profile: kid, maximumAge: 8, unknownRatings: .block),
            isCurrent: { retiredAuthority.current },
            readback: { _ in await retiredReadbacks.accept() }
        )
        let retiredTask = try #require(retiredStart)
        await retiredDirectory.arrival()
        retiredAuthority.current = false
        retired.retire()
        retiredTask.cancel()
        await retiredDirectory.release()
        await retiredTask.value

        #expect(await retiredDirectory.writes == 0)
        #expect(await retiredDirectory.policy == Policy(maximumAge: 12, unknownRatings: .block))
        #expect(await retiredReadbacks.hasNone)
        #expect(!retired.saving)
        #expect(retired.message == nil, "a retired task cannot publish its failure notice")

        let currentDirectory = HeldDirectory()
        let currentReadbacks = Readbacks()
        let current = KidPolicyMutation()
        let currentStart = current.start(
            writer: KidPolicyWriter(controls: controls, engine: currentDirectory),
            operation: operation(),
            request: .init(profile: kid, maximumAge: 8, unknownRatings: .block),
            isCurrent: { true },
            readback: { _ in await currentReadbacks.accept() }
        )
        let currentTask = try #require(currentStart)
        await currentDirectory.arrival()
        await currentDirectory.release()
        await currentTask.value

        #expect(await currentDirectory.writes == 1)
        #expect(await currentDirectory.policy == Policy(maximumAge: 8, unknownRatings: .block))
        #expect(await currentReadbacks.count == 1)
        #expect(!current.saving)
        #expect(current.message == nil)
    }

    @Test("readback may cross the write's replacement but a conflicting replacement publishes nothing")
    func mutationConvergenceOwnership() async throws {
        let controls = controls()
        #expect(controls.unlockSettings(pin: "1234"))

        let successfulAuthority = AuthorityState()
        let successful = KidPolicyMutation()
        let successfulStart = successful.start(
            writer: KidPolicyWriter(controls: controls, engine: Directory()),
            operation: operation(),
            request: .init(profile: kid, maximumAge: 8, unknownRatings: .block),
            isCurrent: { successfulAuthority.current },
            readback: { _ in
                successfulAuthority.current = false // sync installed the exact replacement runtime
                return true
            }
        )
        let successfulTask = try #require(successfulStart)
        await successfulTask.value
        #expect(!successful.saving)
        #expect(successful.message == nil)

        let conflictingAuthority = AuthorityState()
        let conflicting = KidPolicyMutation()
        let conflictingStart = conflicting.start(
            writer: KidPolicyWriter(controls: controls, engine: Directory()),
            operation: operation(),
            request: .init(profile: kid, maximumAge: 6, unknownRatings: .block),
            isCurrent: { conflictingAuthority.current },
            readback: { _ in
                conflictingAuthority.current = false // unrelated replacement/ABA cannot validate the readback
                return false
            }
        )
        let conflictingTask = try #require(conflictingStart)
        await conflictingTask.value
        #expect(!conflicting.saving)
        #expect(conflicting.message == nil, "a superseded attempt cannot publish its readback failure")
    }
}
