import DenKit
import Foundation

/// Shared Apple-client authorization and lifecycle fence around DenKit's Kid directory engines.
///
/// The coordinator never receives the household directory or profile keys. DenKit remains the mutation authority,
/// while each Apple shell supplies a short-lived authority token tied to its current profile/control generation.
@MainActor
public final class KidProfileAdministrationCoordinator {
    public enum AuthorizationRequirement: Equatable, Sendable {
        case freshOwnerPIN
        case unlockedOwnerSettings
        /// A correct Owner PIN entered while a Kid is the active profile, to approve a title for that Kid.
        case ownerPINForKid
    }

    public enum TitleApprovalResult: Equatable, Sendable {
        case approved
        case incorrectPIN
        /// The approval wasn't written; the text is the underlying error, also logged.
        case failed(String)
    }

    public enum AdministrationError: Error, Equatable, Sendable {
        case unauthorized
        case pendingCreation(name: String, maximumAge: Int)
        case superseded
    }

    public struct OwnerAuthority: Sendable, Equatable {
        public let token: String
        public let householdGeneration: String

        public init(token: String, householdGeneration: String) {
            self.token = token
            self.householdGeneration = householdGeneration
        }
    }

    public typealias Authorize = @MainActor @Sendable
        (_ requirement: AuthorizationRequirement, _ ownerPIN: String?) -> OwnerAuthority?
    public typealias IsCurrent = @MainActor @Sendable (_ token: String) -> Bool
    public typealias RememberUpdateRequired = @MainActor @Sendable (_ minimum: Int?) async -> Void

    private let creation: any KidProfileCreating
    private let policy: any KidProfilePolicySetting
    private let approval: KidTitleApprovalEngine?
    private let authorize: Authorize
    private let isCurrent: IsCurrent
    private let rememberUpdateRequired: RememberUpdateRequired

    public convenience init(
        http: any HTTPClient,
        edgeURL: URL,
        householdKey: Data,
        secureStore: any SecureStore,
        authorize: @escaping Authorize,
        isCurrent: @escaping IsCurrent,
        rememberUpdateRequired: @escaping RememberUpdateRequired = { _ in }
    ) throws {
        try self.init(
            creation: KidProfileCreationEngine(
                http: http, edgeURL: edgeURL, householdKey: householdKey, secureStore: secureStore
            ),
            policy: KidProfilePolicyEngine(http: http, edgeURL: edgeURL, householdKey: householdKey),
            approval: KidTitleApprovalEngine(http: http, edgeURL: edgeURL, householdKey: householdKey),
            authorize: authorize,
            isCurrent: isCurrent,
            rememberUpdateRequired: rememberUpdateRequired
        )
    }

    init(creation: any KidProfileCreating, policy: any KidProfilePolicySetting,
         approval: KidTitleApprovalEngine? = nil,
         authorize: @escaping Authorize, isCurrent: @escaping IsCurrent,
         rememberUpdateRequired: @escaping RememberUpdateRequired = { _ in }) {
        self.creation = creation
        self.policy = policy
        self.approval = approval
        self.authorize = authorize
        self.isCurrent = isCurrent
        self.rememberUpdateRequired = rememberUpdateRequired
    }

    /// Starts or resumes the one durable creation journal only after a fresh Owner PIN check. A completed result is
    /// discarded when the caller's profile/control generation changed while the engine was suspended.
    public func createKid(name: String, avatar: String? = nil, maximumAge: Int, ownerPIN: String) async throws
        -> PairedProfileChoice {
        guard let authority = authorize(.freshOwnerPIN, ownerPIN) else {
            throw AdministrationError.unauthorized
        }
        let entry: ProfileDirectory.Entry
        do {
            if let status = try await creation.status() {
                let normalized = name.precomposedStringWithCanonicalMapping
                guard status.name == normalized, status.maximumAge == maximumAge else {
                    throw AdministrationError.pendingCreation(name: status.name, maximumAge: status.maximumAge)
                }
                guard let resumed = try await creation.resume(
                    expectedHouseholdGeneration: authority.householdGeneration
                ) else {
                    throw KidProfileCreationEngine.CreationError.corruptJournal
                }
                entry = resumed
            } else {
                entry = try await creation.create(
                    name: name, avatar: avatar, maximumAge: maximumAge,
                    expectedHouseholdGeneration: authority.householdGeneration
                )
            }
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            if isCurrent(authority.token) { await rememberUpdateRequired(minimum) }
            throw LibraryLogClient.LogError.upgradeRequired(minimum: minimum)
        }
        guard isCurrent(authority.token), let choice = PairedProfileChoice(entry: entry), choice.role == .kid else {
            throw AdministrationError.superseded
        }
        return choice
    }

    /// Changes only an existing live Kid through DenKit's den-core-backed CAS engine. tvOS may pass nil after its
    /// Owner-unlocked Settings gate; mobile supplies the PIN directly. Both paths are decided by the shell's same
    /// authority callback and fenced to its exact generation.
    public func setKidPolicy(
        profile: ProfileDirectory.ProfileID,
        maximumAge: Int?,
        unknownRatings: ProfileDirectory.UnknownRatings,
        ownerPIN: String? = nil,
        isAuthorized callerIsAuthorized: @escaping @MainActor @Sendable () -> Bool = { true }
    ) async throws -> KidProfilePolicyEngine.Outcome {
        guard let authority = authorize(.unlockedOwnerSettings, ownerPIN) else {
            throw AdministrationError.unauthorized
        }
        let isAuthorized: @MainActor @Sendable () -> Bool = {
            callerIsAuthorized() && self.isCurrent(authority.token)
        }
        guard isAuthorized() else { throw AdministrationError.superseded }
        let outcome: KidProfilePolicyEngine.Outcome
        do {
            outcome = try await policy.set(
                profile: profile, maximumAge: maximumAge, unknownRatings: unknownRatings,
                expectedHouseholdGeneration: authority.householdGeneration,
                isAuthorized: isAuthorized
            )
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            if isCurrent(authority.token) { await rememberUpdateRequired(minimum) }
            throw LibraryLogClient.LogError.upgradeRequired(minimum: minimum)
        }
        guard isAuthorized() else { throw AdministrationError.superseded }
        return outcome
    }

    /// What every app does when a Kid's policy blocks a title and the Owner enters their PIN: write a normal Owner
    /// approval of that title for that Kid, the synced approval both apps' admission already honours.
    public func approveTitle(for kid: ProfileDirectory.ProfileID, title: MediaIdentifier,
                             ownerPIN: String) async -> TitleApprovalResult {
        guard let authority = authorize(.ownerPINForKid, ownerPIN) else { return .incorrectPIN }
        let isAuthorized: @MainActor @Sendable () -> Bool = { self.isCurrent(authority.token) }
        do {
            guard let approval else { throw KidTitleApprovalEngine.ApprovalError.noHousehold }
            _ = try await approval.approve(
                kid: kid, title: title, expectedHouseholdGeneration: authority.householdGeneration,
                isAuthorized: isAuthorized
            )
            guard isAuthorized() else { throw AdministrationError.superseded }
            return .approved
        } catch {
            if case LibraryLogClient.LogError.upgradeRequired(let minimum) = error, isAuthorized() {
                await rememberUpdateRequired(minimum)
            }
            DenLog.shared.error(.library, "kid title approval: not written: \(DenLog.errorClass(error))")
            return .failed(String(describing: error))
        }
    }

    public func discardSavedKidAttempt(ownerPIN: String) async throws {
        guard let authority = authorize(.freshOwnerPIN, ownerPIN) else {
            throw AdministrationError.unauthorized
        }
        guard isCurrent(authority.token) else { throw AdministrationError.superseded }
        try await creation.discardSavedAttempt()
    }
}

protocol KidProfileCreating: Sendable {
    func status() async throws -> KidProfileCreationEngine.Status?
    func create(name: String, avatar: String?, maximumAge: Int,
                expectedHouseholdGeneration: String?) async throws -> ProfileDirectory.Entry
    func resume(expectedHouseholdGeneration: String?) async throws -> ProfileDirectory.Entry?
    func discardSavedAttempt() async throws
}

extension KidProfileCreationEngine: KidProfileCreating {}

protocol KidProfilePolicySetting: Sendable {
    func set(profile: ProfileDirectory.ProfileID, maximumAge: Int?,
             unknownRatings: ProfileDirectory.UnknownRatings,
             expectedHouseholdGeneration: String?,
             isAuthorized: @escaping @MainActor @Sendable () -> Bool) async throws
        -> KidProfilePolicyEngine.Outcome
}

extension KidProfilePolicyEngine: KidProfilePolicySetting {}
