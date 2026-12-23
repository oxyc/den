#if DEN_LIVE_ICLOUD
import CloudKit
import Foundation

/// The CloudKit transport for library sync (SYNC-03), compiled **only** under `DEN_LIVE_ICLOUD`
/// (the free personal-team build has no iCloud entitlement, and touching `CKContainer` without one
/// traps — so this whole file is gated out there). Records live in the user's **private** database
/// in a custom zone (for change-tracking); each `LibraryRecord` is stored as a JSON `payload` and
/// reconciled on pull by `LibrarySyncEngine` via the existing field-LWW `LibraryReconciler`.
///
/// Untested pending paid signing + a second device — enable the capability + container in Xcode and
/// build with `DEN_LIVE_ICLOUD` to bring it live (see README sync setup).
public actor CloudKitSyncBackend: RecordSyncBackend {
    private let database: CKDatabase
    private let zoneID: CKRecordZone.ID
    private let defaults: UserDefaults
    private var zoneEnsured = false

    private static let recordType = "LibraryRecord"
    private static let payloadKey = "payload"
    private static let tokenDefaultsKey = "den.cloudkit.libraryChangeToken"

    public init(containerIdentifier: String? = nil, defaults: UserDefaults = .standard) {
        let container = containerIdentifier.map { CKContainer(identifier: $0) } ?? .default()
        self.database = container.privateCloudDatabase
        self.zoneID = CKRecordZone.ID(zoneName: "DenLibrary", ownerName: CKCurrentUserDefaultName)
        self.defaults = defaults
    }

    public func push(_ record: LibraryRecord) async throws {
        try await ensureZone()
        let recordID = CKRecord.ID(recordName: Self.recordName(record.id), zoneID: zoneID)
        let ckRecord = CKRecord(recordType: Self.recordType, recordID: recordID)
        ckRecord[Self.payloadKey] = try JSONEncoder().encode(record) as any CKRecordValue
        _ = try await database.modifyRecords(saving: [ckRecord], deleting: [])
    }

    public func pullChanges() async throws -> [LibraryRecord] {
        try await ensureZone()
        var records: [LibraryRecord] = []
        // Drain every page — a zone with more changes than one batch sets `moreComing`; stopping
        // after the first page would silently defer the rest to the next sync cycle.
        while true {
            let result = try await database.recordZoneChanges(inZoneWith: zoneID, since: loadToken())
            for (_, modification) in result.modificationResultsByID {
                guard case .success(let change) = modification,
                      let data = change.record[Self.payloadKey] as? Data,
                      let record = try? JSONDecoder().decode(LibraryRecord.self, from: data) else { continue }
                records.append(record)
            }
            saveToken(result.changeToken)
            if !result.moreComing { break }
        }
        return records
    }

    private func ensureZone() async throws {
        guard !zoneEnsured else { return }
        _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
        zoneEnsured = true
    }

    private static func recordName(_ id: MediaIdentifier) -> String {
        "\(id.mediaType.rawValue)-\(id.id.rawValue)"
    }

    private func loadToken() -> CKServerChangeToken? {
        guard let data = defaults.data(forKey: Self.tokenDefaultsKey) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
    }

    private func saveToken(_ token: CKServerChangeToken?) {
        guard let token,
              let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
        else { return }
        defaults.set(data, forKey: Self.tokenDefaultsKey)
    }
}
#endif
