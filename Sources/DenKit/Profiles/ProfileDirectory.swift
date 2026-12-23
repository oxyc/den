import Foundation

/// A read-only projection of the owner-managed profiles-v1 household document.
///
/// Construction always crosses den-core's canonical validation boundary. In particular, this type never accepts
/// an uncommitted constructor document, a duplicate live key, a resurrected tombstone, or a malformed policy. It
/// intentionally exposes no directory writer: creating, changing or deleting a profile remains a separately gated
/// lifecycle operation.
public struct ProfileDirectory: Sendable, Equatable {
    public struct ProfileID: RawRepresentable, Hashable, Sendable, Codable, Comparable {
        public let rawValue: String

        public init(rawValue: String) { self.rawValue = rawValue }

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public enum Role: String, Sendable, Codable {
        case owner
        case kid
        case adult
    }

    public enum UnknownRatings: String, Sendable, Codable {
        case allow
        case block
    }

    public struct Display: Sendable, Equatable {
        public let name: String
        public let avatar: String?
    }

    public struct Library: Sendable, Equatable {
        public let keyVersion: Int
        /// The random 32-byte library key. It is deliberately absent from display-facing profile choices.
        public let key: Data
    }

    public struct Policy: Sendable, Equatable {
        public let maximumAge: Int?
        public let unknownRatings: UnknownRatings
    }

    public struct Entry: Sendable, Equatable {
        public let id: ProfileID
        public let role: Role
        public let display: Display
        public let library: Library
        /// Owner-managed for Kid. This projection has no policy writer and can only carry the validated value.
        public let policy: Policy
        public let isDeleted: Bool
    }

    public enum ReadError: Error, Equatable {
        case invalidCanonicalProjection
    }

    public let ownerID: ProfileID
    /// Includes tombstones so callers can finish retirement without treating a deleted id as reusable.
    public let entries: [ProfileID: Entry]
    /// The den-core-canonical document, including extension fields this projection does not interpret. A future
    /// lifecycle writer must pass this value back to den-core rather than rebuilding a lossy directory from entries.
    public let canonicalDocument: JSONValue

    public var owner: Entry { entries[ownerID]! }
    public var liveEntries: [Entry] {
        entries.values.filter { !$0.isDeleted }.sorted { $0.id < $1.id }
    }

    public func liveEntry(id: ProfileID) -> Entry? {
        entries[id].flatMap { $0.isDeleted ? nil : $0 }
    }

    /// Read one directory already opened from the household's authenticated `profiles` row. Stored directories
    /// must carry committed migration evidence; an in-memory constructor without it fails closed here.
    public static func read(_ document: JSONValue) throws -> Self {
        let canonical = try SyncCore.profilesValidate(document)
        let wire: WireDirectory
        do {
            wire = try JSONDecoder().decode(WireDirectory.self, from: JSONEncoder().encode(canonical))
        } catch {
            throw ReadError.invalidCanonicalProjection
        }
        var entries: [ProfileID: Entry] = [:]
        for (rawID, value) in wire.profiles {
            guard let key = Data(base64Encoded: value.library.value.key), key.count == 32 else {
                throw ReadError.invalidCanonicalProjection
            }
            let id = ProfileID(rawValue: rawID)
            entries[id] = Entry(
                id: id,
                role: value.role,
                display: Display(name: value.display.value.name, avatar: value.display.value.avatar),
                library: Library(keyVersion: value.library.value.keyVersion, key: key),
                policy: Policy(maximumAge: value.policy.value.maximumAge,
                               unknownRatings: value.policy.value.unknownRatings),
                isDeleted: value.deleted.value
            )
        }
        let ownerID = ProfileID(rawValue: wire.owner)
        guard entries[ownerID]?.role == .owner, entries[ownerID]?.isDeleted == false else {
            throw ReadError.invalidCanonicalProjection
        }
        return Self(ownerID: ownerID, entries: entries, canonicalDocument: canonical)
    }
}

private extension ProfileDirectory {
    struct WireDirectory: Decodable {
        let owner: String
        let profiles: [String: WireEntry]
    }

    struct WireEntry: Decodable {
        struct Stamped<Value: Decodable>: Decodable { let value: Value }
        struct WireDisplay: Decodable { let name: String; let avatar: String? }
        struct WireLibrary: Decodable { let keyVersion: Int; let key: String }
        struct WirePolicy: Decodable { let maximumAge: Int?; let unknownRatings: UnknownRatings }

        let role: Role
        let display: Stamped<WireDisplay>
        let library: Stamped<WireLibrary>
        let policy: Stamped<WirePolicy>
        let deleted: Stamped<Bool>
    }
}
