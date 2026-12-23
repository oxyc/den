import DenKit
import DenLibraryClient
import Foundation

@MainActor
protocol ProfilesSetupServicing: AnyObject {
    func createKid(name: String, maximumAge: Int, pin: String) async throws -> PairedProfileChoice?
    func discardSavedKidAttempt(pin: String) async throws -> Bool
}

@MainActor
final class ProfilesSetupService: ProfilesSetupServicing {
    private let administration: KidProfileAdministrationCoordinator

    init(administration: KidProfileAdministrationCoordinator) {
        self.administration = administration
    }

    /// A durable authorized journal resumes without another prompt. Creating a different journal always requires
    /// a fresh Owner PIN at this app boundary.
    func createKid(name: String, maximumAge: Int, pin: String) async throws -> PairedProfileChoice? {
        do {
            return try await administration.createKid(
                name: name, maximumAge: maximumAge, ownerPIN: pin
            )
        } catch KidProfileAdministrationCoordinator.AdministrationError.unauthorized {
            return nil
        }
    }

    func discardSavedKidAttempt(pin: String) async throws -> Bool {
        do {
            try await administration.discardSavedKidAttempt(ownerPIN: pin)
            return true
        } catch KidProfileAdministrationCoordinator.AdministrationError.unauthorized {
            return false
        }
    }
}

extension AppModel {
    struct KidPolicyMutationAuthority: Equatable, Sendable {
        let runtimeAuthorityID: String
        let profile: ProfileDirectory.ProfileID
        let householdGeneration: String
    }

    /// One button press owns one durable policy result. The source runtime is required until the POST answers;
    /// afterward only the exact subject/generation may cross the single replacement caused by reconciling that
    /// changed directory entry. The opaque id prevents another view or attempt from adopting the operation.
    struct KidPolicyOperationAuthority: Equatable, Sendable {
        let id: UUID
        let source: KidPolicyMutationAuthority
        let sourceProfileBoundary: UInt64
        let sourcePINAuthorityGeneration: UInt64
        let sourcePresentationGeneration: UInt64

        func acceptsReadback(
            from current: KidPolicyMutationAuthority?,
            profileBoundary: UInt64,
            pinAuthorityGeneration: UInt64,
            presentationGeneration: UInt64,
            outcome: KidProfilePolicyEngine.Outcome
        ) -> Bool {
            let expectedBoundary = sourceProfileBoundary &+ (outcome == .changed ? 1 : 0)
            let expectedPIN = sourcePINAuthorityGeneration &+ (outcome == .changed ? 1 : 0)
            guard profileBoundary == expectedBoundary,
                  pinAuthorityGeneration == expectedPIN,
                  presentationGeneration == sourcePresentationGeneration,
                  let current,
                  current.profile == source.profile,
                  current.householdGeneration == source.householdGeneration else { return false }
            return outcome == .changed || current.runtimeAuthorityID == source.runtimeAuthorityID
        }
    }

    /// A Kid-policy route exists only while the active persistent Kid is still named by the current authenticated
    /// directory snapshot. The writer repeats this check around its CAS as defense in depth.
    var activeKidPolicyRouteAvailable: Bool {
        activeKidPolicyMutationAuthority != nil
    }

    /// Exact authority captured by a Kid-policy control before it starts work. The runtime id prevents ABA, while
    /// the authenticated directory generation and live Kid entry keep a retained view from lending its writer to a
    /// replacement profile or household.
    var activeKidPolicyMutationAuthority: KidPolicyMutationAuthority? {
        guard activeProfile.mode == .kid, activeProfile.capabilities.syncsLibrary,
              let snapshot = profileLibrarySessions?.currentSnapshot,
              let householdGeneration = snapshot.generation,
              case .valid(let directory) = snapshot.state else { return nil }
        let profile = ProfileDirectory.ProfileID(rawValue: activeProfile.identity.rawValue)
        guard directory.liveEntry(id: profile)?.role == .kid else { return nil }
        return .init(
            runtimeAuthorityID: activeProfile.runtimeAuthorityID,
            profile: profile,
            householdGeneration: householdGeneration
        )
    }

    func ownsKidPolicyMutation(_ authority: KidPolicyMutationAuthority) -> Bool {
        activeKidPolicyMutationAuthority == authority
    }

    func beginKidPolicyOperation(presentationGeneration: UInt64) -> KidPolicyOperationAuthority? {
        guard let source = activeKidPolicyMutationAuthority else { return nil }
        let operation = KidPolicyOperationAuthority(
            id: UUID(), source: source, sourceProfileBoundary: kidPolicyProfileBoundary,
            sourcePINAuthorityGeneration: parentalControls.settingsAuthorityGeneration,
            sourcePresentationGeneration: presentationGeneration
        )
        activeKidPolicyOperation = operation
        return operation
    }

    /// Before the durable request answers, authority is still the exact routed runtime that launched it.
    func ownsKidPolicyWrite(_ operation: KidPolicyOperationAuthority, presentationGeneration: UInt64) -> Bool {
        activeKidPolicyOperation == operation
            && kidPolicyProfileBoundary == operation.sourceProfileBoundary
            && parentalControls.settingsAuthorityGeneration == operation.sourcePINAuthorityGeneration
            && presentationGeneration == operation.sourcePresentationGeneration
            && ownsKidPolicyMutation(operation.source)
    }

    func retireKidPolicyOperation(_ operation: KidPolicyOperationAuthority) {
        if activeKidPolicyOperation == operation { activeKidPolicyOperation = nil }
    }

    /// A successful mutation is not reflected in the controls until the same exact authority reads its requested
    /// value back from the authenticated directory. Applying a relaxed value to the active presentation remains the
    /// separate one-use reconciliation work tracked by #862.
    func hasKidPolicyReadback(
        _ operation: KidPolicyOperationAuthority,
        outcome: KidProfilePolicyEngine.Outcome,
        presentationGeneration: UInt64,
        maximumAge: Int?,
        unknownRatings: ProfileDirectory.UnknownRatings
    ) -> Bool {
        guard activeKidPolicyOperation == operation,
              operation.acceptsReadback(
                  from: activeKidPolicyMutationAuthority,
                  profileBoundary: kidPolicyProfileBoundary,
                  pinAuthorityGeneration: parentalControls.settingsAuthorityGeneration,
                  presentationGeneration: presentationGeneration,
                  outcome: outcome
              ),
              let snapshot = profileLibrarySessions?.currentSnapshot,
              snapshot.generation == operation.source.householdGeneration,
              case .valid(let directory) = snapshot.state,
              let entry = directory.liveEntry(id: operation.source.profile), entry.role == .kid else { return false }
        return entry.policy.maximumAge == maximumAge && entry.policy.unknownRatings == unknownRatings
    }

    /// Whether a title the active Kid's policy withholds offers the Owner PIN: a persistent Kid is active and the
    /// household has an Owner PIN, as in Den Web. The household ceiling (no profile policy) never offers it.
    var offersOwnerTitleApproval: Bool { activeKidPolicyRouteAvailable && parentalControls.hasPIN }

    /// The blocked-title PIN prompt: a correct Owner PIN writes a normal Owner approval of this title for the active
    /// Kid (`KidProfileAdministrationCoordinator.approveTitle`), then the household is read again so the approval
    /// admits the title here as it does on every other device.
    func approveBlockedTitle(
        _ id: MediaIdentifier, pin: String
    ) async -> KidProfileAdministrationCoordinator.TitleApprovalResult {
        guard let kid = activeKidPolicyMutationAuthority?.profile,
              let coordinator = makeKidAdministrationCoordinator() else { return .failed("no active Kid profile") }
        let result = await coordinator.approveTitle(for: kid, title: id, ownerPIN: pin)
        if result == .approved { await profileCoordinator?.syncPersistentState() }
        return result
    }

    func makeProfilesSetupService() -> (any ProfilesSetupServicing)? {
        guard activeProfile.mode == .owner, let administration = makeKidAdministrationCoordinator() else { return nil }
        return ProfilesSetupService(administration: administration)
    }

    func makeKidAdministrationCoordinator() -> KidProfileAdministrationCoordinator? {
        let stored: String
        switch AppSecrets.secureStore.read(.libraryKey) {
        case .value(let value): stored = value
        case .missing:
            DenLog.shared.error(.app, "profiles unavailable: no library key in the Keychain")
            return nil
        case .failed:
            DenLog.shared.error(.app, "profiles unavailable: the library key couldn't be read from the Keychain")
            return nil
        }
        guard let key = Data(base64Encoded: stored), key.count == 32 else {
            DenLog.shared.error(.app, "profiles unavailable: the stored library key isn't 32 bytes of base64")
            return nil
        }
        do {
            return try KidProfileAdministrationCoordinator(
                http: http, edgeURL: DenEdge.baseURL(), householdKey: key,
                secureStore: AppSecrets.secureStore,
                authorize: { [weak self] requirement, pin in
                    self?.profileAdministrationToken(requirement: requirement, pin: pin)
                },
                isCurrent: { [weak self] token in
                    self?.currentProfileAdministrationToken == token
                },
                rememberUpdateRequired: { [weak self] minimum in
                    await self?.profileLibrarySessions?.rememberUpdateRequired(minimum)
                }
            )
        } catch {
            DenLog.shared.error(.app, "profiles unavailable: the Kid creation engine failed to start: \(error)")
            return nil
        }
    }

    private func profileAdministrationToken(
        requirement: KidProfileAdministrationCoordinator.AuthorizationRequirement,
        pin: String?
    ) -> KidProfileAdministrationCoordinator.OwnerAuthority? {
        switch requirement {
        case .freshOwnerPIN:
            guard activeProfile.mode == .owner, parentalControls.hasPIN,
                  pin.map(parentalControls.verify) == true else { return nil }
        case .unlockedOwnerSettings:
            if let pin {
                guard parentalControls.hasPIN, parentalControls.verify(pin) else { return nil }
            } else if parentalControls.hasPIN && !parentalControls.settingsUnlocked {
                return nil
            }
        case .ownerPINForKid:
            guard activeProfile.mode == .kid, parentalControls.hasPIN,
                  pin.map(parentalControls.verify) == true else { return nil }
        }
        guard let token = currentProfileAdministrationToken,
              let householdGeneration = profileLibrarySessions?.currentSnapshot.generation else { return nil }
        return .init(token: token, householdGeneration: householdGeneration)
    }

    private var currentProfileAdministrationToken: String? {
        guard activeProfile.capabilities.syncsLibrary,
              let snapshot = profileLibrarySessions?.currentSnapshot,
              case .valid(let directory) = snapshot.state,
              directory.liveEntry(id: .init(rawValue: activeProfile.identity.rawValue)) != nil else { return nil }
        return "\(snapshot.generation ?? "-"):\(activeProfile.identity.rawValue)"
    }
}
