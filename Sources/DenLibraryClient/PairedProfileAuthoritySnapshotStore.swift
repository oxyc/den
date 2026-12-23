import CryptoKit
import DenKit
import Foundation

/// The last profile authority that completed both authenticated household passes.
///
/// This is an optimistic *presentation* receipt, not live control authority. The payload is AEAD-sealed with the
/// household library key and is accepted only beside the exact sealed directory/generation restored by LibraryLog.
/// A caller must keep every mutation and transport capability disabled until a fresh reached-head pass confirms it.
final class PairedProfileAuthoritySnapshotStore {
    struct Snapshot: Equatable {
        let generation: String
        let profileID: ProfileDirectory.ProfileID
        let directory: ProfileDirectory
        /// nil is unrestricted; a set is the Kid's exact durable approvals at the authenticated head.
        let approved: Set<MediaIdentifier>?
        let interfaceLanguage: InterfaceLanguage
    }

    private struct Payload: Codable {
        let version: Int
        let namespace: String
        let generation: String
        let profileID: String
        let directory: JSONValue
        let approved: [MediaIdentifier]?
        let interfaceLanguage: InterfaceLanguage
    }

    private struct Envelope: Codable {
        let version: Int
        let k: String
        let v: String
    }

    private static let version = 2
    private static let sealName = "local:profile-authority:v2"
    private let namespace: String
    private let keys: LibraryWire.Keys
    private let file: URL
    private let legacyFile: URL

    init(stateDirectory: URL, householdKey: Data) {
        keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        namespace = keys.id
        file = stateDirectory.appendingPathComponent("profile-authority-v2.json")
        legacyFile = stateDirectory.appendingPathComponent("profile-authority-v1.json")
    }

    func load() -> Snapshot? {
        guard let bytes = try? Data(contentsOf: file),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: bytes),
              envelope.version == Self.version,
              let expectedKey = try? LibraryWire.seal(Data(), name: Self.sealName, keys: keys).k,
              envelope.k == expectedKey,
              let opened = try? LibraryWire.open(k: envelope.k, v: envelope.v, keys: keys),
              let payload = try? JSONDecoder().decode(Payload.self, from: opened),
              payload.version == Self.version, payload.namespace == namespace,
              !payload.generation.isEmpty,
              let directory = try? ProfileDirectory.read(payload.directory) else { return nil }
        let id = ProfileDirectory.ProfileID(rawValue: payload.profileID)
        guard let entry = directory.liveEntry(id: id), PairedProfileChoice(entry: entry) != nil else { return nil }
        let approved = payload.approved.map(Set.init)
        guard (entry.role == .kid) == (approved != nil) else { return nil }
        return Snapshot(generation: payload.generation, profileID: id, directory: directory, approved: approved,
                        interfaceLanguage: payload.interfaceLanguage)
    }

    func save(directory: ProfileDirectory, generation: String?, profileID: ProfileDirectory.ProfileID,
              approved: Set<MediaIdentifier>?, interfaceLanguage: InterfaceLanguage) throws {
        guard let generation, !generation.isEmpty,
              let entry = directory.liveEntry(id: profileID), PairedProfileChoice(entry: entry) != nil,
              (entry.role == .kid) == (approved != nil) else { return }
        let payload = Payload(
            version: Self.version, namespace: namespace, generation: generation,
            profileID: profileID.rawValue, directory: directory.canonicalDocument,
            approved: approved?.sorted { lhs, rhs in
                lhs.mediaType.rawValue != rhs.mediaType.rawValue
                    ? lhs.mediaType.rawValue < rhs.mediaType.rawValue : lhs.id.rawValue < rhs.id.rawValue
            }, interfaceLanguage: interfaceLanguage
        )
        let sealed = try LibraryWire.seal(
            JSONEncoder().encode(payload), name: Self.sealName, keys: keys
        )
        let data = try JSONEncoder().encode(Envelope(version: Self.version, k: sealed.k, v: sealed.v))
        try data.write(to: file, options: .atomic)
        try? FileManager.default.removeItem(at: legacyFile)
    }

    func updateInterfaceLanguage(_ interfaceLanguage: InterfaceLanguage) throws {
        guard let snapshot = load(), snapshot.interfaceLanguage != interfaceLanguage else { return }
        try save(directory: snapshot.directory, generation: snapshot.generation, profileID: snapshot.profileID,
                 approved: snapshot.approved, interfaceLanguage: interfaceLanguage)
    }

    func clear() {
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: legacyFile)
    }
}
