import DenKit

/// Whether a paired client may expose and mutate activity in the household log.
///
/// A profile directory never implies Owner. Profile selection must explicitly open a profile library in a later
/// slice; malformed or unauthenticated control state is equally fail-closed.
public enum HouseholdLibraryActivityPolicy: Equatable, Sendable {
    case awaitingAuthenticatedControl
    case legacyHousehold
    case profileSelectionRequired
    case invalidProfileDirectory

    public init(authenticated snapshot: ProfileDirectorySnapshot?) {
        self.init(authenticatedTopology: snapshot.map { snapshot in
            switch snapshot.state {
            case .absent: .absent
            case .valid: .valid
            case .invalid: .invalid
            }
        })
    }

    init(authenticatedTopology: HouseholdProfileTopology?) {
        switch authenticatedTopology {
        case nil: self = .awaitingAuthenticatedControl
        case .absent: self = .legacyHousehold
        case .valid: self = .profileSelectionRequired
        case .invalid: self = .invalidProfileDirectory
        }
    }
}

enum HouseholdProfileTopology: Sendable { case absent, valid, invalid }
