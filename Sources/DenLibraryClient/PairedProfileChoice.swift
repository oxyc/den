import DenKit
import Foundation

/// A display-only persistent profile from an authenticated household directory.
///
/// Profile library keys and key versions deliberately do not cross this projection. A caller must return the id to
/// its paired session, which resolves the current authenticated entry again before opening activity.
public struct PairedProfileChoice: Identifiable, Sendable, Equatable {
    public enum Role: String, Sendable, Equatable {
        case owner
        case kid
        case visitor
    }

    public struct Policy: Sendable, Equatable {
        public let maximumAge: Int?
        public let unknownRatings: ProfileDirectory.UnknownRatings
    }

    public let id: ProfileDirectory.ProfileID
    public let role: Role
    public let name: String
    public let avatar: String?
    public let policy: Policy
    public let visitorNamespace: UUID?

    init?(entry: ProfileDirectory.Entry) {
        guard !entry.isDeleted else { return nil }
        let role: Role
        switch entry.role {
        case .owner: role = .owner
        case .kid: role = .kid
        case .adult: return nil
        }
        id = entry.id
        self.role = role
        name = entry.display.name
        avatar = entry.display.avatar
        policy = Policy(maximumAge: entry.policy.maximumAge, unknownRatings: entry.policy.unknownRatings)
        visitorNamespace = nil
    }

    static func visitor(id: UUID, owner: ProfileDirectory.Entry) -> Self {
        Self(
            id: ProfileDirectory.ProfileID(rawValue: id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")),
            role: .visitor,
            name: "Visitor",
            avatar: nil,
            policy: Policy(maximumAge: owner.policy.maximumAge, unknownRatings: owner.policy.unknownRatings),
            visitorNamespace: id
        )
    }

    private init(id: ProfileDirectory.ProfileID, role: Role, name: String, avatar: String?, policy: Policy,
                 visitorNamespace: UUID?) {
        self.id = id
        self.role = role
        self.name = name
        self.avatar = avatar
        self.policy = policy
        self.visitorNamespace = visitorNamespace
    }

    static func choices(in directory: ProfileDirectory) -> [Self] {
        let supported = directory.liveEntries.compactMap(Self.init)
        return supported.sorted { lhs, rhs in
            if lhs.role != rhs.role { return lhs.role == .owner }
            return lhs.id < rhs.id
        }
    }
}
