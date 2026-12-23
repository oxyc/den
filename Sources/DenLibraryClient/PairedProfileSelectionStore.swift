import DenKit
import Foundation

/// Durable, household-local persistent-profile selection.
///
/// The caller supplies the already household-namespaced state directory. The marker contains only a non-secret
/// profile id and is resolved against a freshly authenticated directory before it can become usable.
@MainActor
public final class PairedProfileSelectionStore {
    public enum State: Sendable, Equatable {
        case missing
        case selected(PairedProfileChoice)
        case visitor(UUID)
        case invalid
        case unavailable
    }

    public enum SaveError: Error, Equatable {
        case unsupportedProfile
    }

    private struct PersistentMarker: Codable {
        let version: Int
        let mode: String
        let profileId: String
    }

    private struct VisitorMarker: Codable {
        let version: Int
        let mode: String
        let visitorNamespace: String
    }

    struct Retirement: Equatable {
        let version: Int
        let visitorNamespace: UUID
        let targetProfileId: String
        let receipt: UUID
    }

    enum RetirementState: Equatable {
        case missing
        case pending(Retirement)
        case invalid
        case unavailable
    }

    private static let activeKey = "active"
    private static let retirementKey = "visitor-retirement"
    private let table: KeyValueTable

    public init(stateDirectory: URL) throws {
        table = try KeyValueTable(
            path: stateDirectory.appendingPathComponent("profile-selection.sqlite").path,
            table: "profile_selection"
        )
    }

    init(table: KeyValueTable) {
        self.table = table
    }

    /// Missing is distinct from malformed or unreadable storage so recovery never silently chooses Owner.
    public func selection(in directory: ProfileDirectory) -> State {
        let rows: [String: Data]
        do {
            rows = try table.readAll()
        } catch {
            return .unavailable
        }
        guard let data = rows[Self.activeKey] else { return .missing }
        switch Self.decode(data) {
        case .persistent(let profileID):
            guard let entry = directory.liveEntry(id: profileID),
                  let choice = PairedProfileChoice(entry: entry) else { return .invalid }
            return .selected(choice)
        case .visitor(let id): return .visitor(id)
        case nil: return .invalid
        }
    }

    /// Saves only an id that the current canonical directory exposes as Owner or Kid.
    public func save(_ id: ProfileDirectory.ProfileID, in directory: ProfileDirectory) throws {
        guard let entry = directory.liveEntry(id: id), PairedProfileChoice(entry: entry) != nil else {
            throw SaveError.unsupportedProfile
        }
        let marker = PersistentMarker(version: 1, mode: "persistent", profileId: id.rawValue)
        try table.apply(
            put: [(Self.activeKey, try JSONEncoder().encode(marker))], delete: [Self.retirementKey]
        )
    }

    /// Commits the replacement marker while retaining the Visitor retirement receipt. The caller clears that
    /// receipt only after exact namespace deletion, so process death can finish or roll back the same transaction.
    func saveRetirementTarget(_ id: ProfileDirectory.ProfileID, in directory: ProfileDirectory) throws {
        guard let entry = directory.liveEntry(id: id), PairedProfileChoice(entry: entry) != nil else {
            throw SaveError.unsupportedProfile
        }
        let marker = PersistentMarker(version: 1, mode: "persistent", profileId: id.rawValue)
        try table.apply(put: [(Self.activeKey, try JSONEncoder().encode(marker))])
    }

    public func saveVisitor(_ id: UUID) throws {
        let marker = VisitorMarker(
            version: 1, mode: "visitor", visitorNamespace: id.uuidString.lowercased()
        )
        try table.apply(
            put: [(Self.activeKey, try JSONEncoder().encode(marker))], delete: [Self.retirementKey]
        )
    }

    func beginRetiringVisitor(_ visitor: UUID, target: ProfileDirectory.ProfileID, receipt: UUID) throws {
        let retirement = Retirement(
            version: 1, visitorNamespace: visitor, targetProfileId: target.rawValue, receipt: receipt
        )
        let data = try JSONSerialization.data(withJSONObject: [
            "version": retirement.version,
            "visitorNamespace": retirement.visitorNamespace.uuidString.lowercased(),
            "targetProfileId": retirement.targetProfileId,
            "receipt": retirement.receipt.uuidString.lowercased(),
        ])
        try table.apply(put: [(Self.retirementKey, data)])
    }

    func retirement() -> RetirementState {
        let rows: [String: Data]
        do {
            rows = try table.readAll()
        } catch {
            return .unavailable
        }
        guard let data = rows[Self.retirementKey] else { return .missing }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let values = object as? [String: Any],
              Set(values.keys) == ["version", "visitorNamespace", "targetProfileId", "receipt"],
              let version = values["version"] as? Int, version == 1,
              let rawVisitor = values["visitorNamespace"] as? String,
              rawVisitor == rawVisitor.lowercased(), let visitor = UUID(uuidString: rawVisitor),
              let target = values["targetProfileId"] as? String, Self.isCanonicalProfileID(target),
              let rawReceipt = values["receipt"] as? String,
              rawReceipt == rawReceipt.lowercased(), let receipt = UUID(uuidString: rawReceipt)
        else { return .invalid }
        return .pending(Retirement(
            version: version, visitorNamespace: visitor, targetProfileId: target, receipt: receipt
        ))
    }

    func clearRetirement() throws {
        try table.apply(put: [], delete: [Self.retirementKey])
    }

    public func clear() throws {
        try table.apply(put: [], delete: [Self.activeKey, Self.retirementKey])
    }

    private enum DecodedMarker {
        case persistent(ProfileDirectory.ProfileID)
        case visitor(UUID)
    }

    private static func decode(_ data: Data) -> DecodedMarker? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let values = object as? [String: Any],
              let version = values["version"] as? Int, version == 1,
              let mode = values["mode"] as? String else { return nil }
        switch mode {
        case "persistent":
            guard Set(values.keys) == ["version", "mode", "profileId"],
                  let profileID = values["profileId"] as? String,
                  profileID.utf8.count == 32,
                  profileID.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) })
            else { return nil }
            return .persistent(ProfileDirectory.ProfileID(rawValue: profileID))
        case "visitor":
            guard Set(values.keys) == ["version", "mode", "visitorNamespace"],
                  let rawID = values["visitorNamespace"] as? String,
                  rawID == rawID.lowercased(), let id = UUID(uuidString: rawID) else { return nil }
            return .visitor(id)
        default:
            return nil
        }
    }

    private static func isCanonicalProfileID(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }
}
