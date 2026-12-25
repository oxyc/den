import CryptoKit
import Foundation
import Testing
@testable import DenKit

let resetProfileIDs = [
    "00112233445566778899aabbccddeeff",
    "11112222333344445555666677778888",
    "9999aaaabbbbccccddddeeeeffff0000",
]

/// Three live persistent profiles and a household, seeded on a fake den-edge with real sealed rows.
struct ProfileResetWorld {
    let edge = ProfileResetFakeEdge()
    let secure = InMemorySecureStore()
    let url = URL(string: "https://den.test")!
    let householdKey = Data(repeating: 4, count: 32)
    let profiles: [(id: String, key: Data)]
    var household: LibraryWire.Keys { keys(householdKey) }

    init(profileCount: Int = 3, extraRow: (profile: Int, name: String)? = nil) throws {
        let bytes: [UInt8] = [17, 34, 51]
        profiles = Array(zip(resetProfileIDs, bytes).prefix(profileCount)).map {
            ($0, Data(repeating: $1, count: 32))
        }
        for (index, profile) in profiles.enumerated() {
            var rows = try [Self.sealed(name: "prefs", keys: keys(profile.key)),
                            Self.sealed(name: "plugins", keys: keys(profile.key))]
            if let extraRow, extraRow.profile == index {
                let keys = keys(profile.key)
                let unknown = try LibraryWire.seal(Data(#"{"kind":"\#(extraRow.name)"}"#.utf8), name: extraRow.name,
                                                   keys: keys)
                rows.append((unknown.k, unknown.v))
            }
            edge.seed(id: keys(profile.key).id, token: keys(profile.key).token,
                      memberProof: keys(profile.key).member, wireMin: 4, rows: rows)
        }
        let directory = try resetDirectory(profileCount: profileCount)
        let materialized = try SyncCore.profilesMaterialize(directory)
        let plaintext = try #require(LibraryWire.fromBase64url(materialized.plaintext))
        let profilesRow = try LibraryWire.seal(plaintext, name: "profiles", keys: keys(householdKey))
        var rows = try [Self.sealed(name: "prefs", keys: household), Self.sealed(name: "plugins", keys: household),
                        Self.sealed(name: "trust", keys: household)]
        rows.append((profilesRow.k, profilesRow.v))
        edge.seed(id: household.id, token: household.token, memberProof: household.member, wireMin: 5, rows: rows)
        secure.set(householdKey.base64EncodedString(), for: .libraryKey)
    }

    func keys(_ key: Data) -> LibraryWire.Keys { LibraryWire.Keys(libraryKey: SymmetricKey(data: key)) }
    func id(of key: Data) -> String { keys(key).id }

    private static func sealed(name: String, keys: LibraryWire.Keys) throws -> (k: String, v: String) {
        try LibraryWire.seal(WireRow.settings(SettingsRow(schema: 2, name: name, values: [:])), keys: keys)
    }

    func backend() -> ProfileKeyResetBackend {
        ProfileKeyResetBackend(http: edge, edgeURL: url, device: "tv-test", secure: secure)
    }

    func service() -> ProfileKeyResetService {
        ProfileKeyResetService(http: edge, edgeURL: url, householdKey: householdKey, device: "tv-test",
                               secure: secure)
    }

    /// Resumes the journaled reset one effect at a time until `condition` holds for the journal.
    @discardableResult
    func advance(_ executor: ProfileKeyResetExecutor, _ backend: ProfileKeyResetBackend,
                 until condition: (ProfileKeyResetExecutor.Journal) -> Bool) async throws
        -> ProfileKeyResetExecutor.Journal {
        for _ in 0..<80 {
            if let journal = try await backend.loadProfileResetJournal(), condition(journal) { return journal }
            _ = try await executor.resume()
        }
        throw ProfileKeyResetExecutor.ResetError.stalled
    }

    /// Starts a reset and stops it, as a killed process would, at the first journal state satisfying `condition`.
    @discardableResult
    func leaveReset(until condition: (ProfileKeyResetExecutor.Journal) -> Bool) async throws
        -> ProfileKeyResetExecutor.Journal {
        let backend = backend()
        let executor = ProfileKeyResetExecutor(io: backend)
        let observed = try await backend.observeHousehold(key: householdKey)
        _ = try await executor.start(directory: observed.directory, householdKey: householdKey, fence: observed.fence)
        return try await advance(executor, backend, until: condition)
    }

    /// Acquires, moves, commits the lock set by hand so retirement routes can be exercised alone.
    func commitSet(_ client: ProfileResetLockClient, attempt: String, successor: String,
                   memberSuccessors: [ProfileResetLockClient.Member]) async throws {
        let household = ProfileResetLockClient.Library(keys: self.household, wire: 5)
        _ = try await client.acquireHousehold(household, attempt: attempt,
                                              expectedSource: try await client.source(household),
                                              successor: successor, members: memberSuccessors)
        for profile in profiles {
            let keys = keys(profile.key)
            let lib = ProfileResetLockClient.Library(keys: keys, wire: 4)
            let declared = memberSuccessors.first { $0.libraryId == keys.id }!
            _ = try await client.acquireProfile(lib, attempt: attempt, expectedSource: try await client.source(lib),
                                                successor: declared.successor, household: self.household.id)
        }
        let successorKeys = keys(Data(repeating: 99, count: 32))
        edge.mutate { state in
            var library = ProfileResetFakeEdge.Library(token: successorKeys.token, wireMin: 5)
            library.head = 1
            library.rows = [.init(k: "aa", seq: 1, v: "bb")]
            state.libraries[successor] = library
        }
        _ = try await client.commitSuccessor(household, attempt: attempt, successor: successor)
    }

    /// A finished reset: every old library retired, the successor household adopted with its profile libraries
    /// carrying the old rows, each profile rotated exactly once.
    func expectCompleted(newKey: Data? = nil) throws {
        for profile in profiles { #expect(edge.library(id(of: profile.key))?.retired == true) }
        #expect(edge.library(household.id)?.retired == true)
        #expect(secure.read(.profileKeyResetJournal) == .missing)
        guard case .value(let stored) = secure.read(.libraryKey), let adopted = Data(base64Encoded: stored) else {
            Issue.record("no library key after the reset")
            return
        }
        #expect(adopted != householdKey)
        if let newKey { #expect(adopted == newKey) }
        let successor = keys(adopted)
        let library = try #require(edge.library(successor.id))
        #expect(library.wireMin == 5 && !library.retired)
        let profilesKey = LibraryWire.hex(LibraryWire.rowMac("profiles", keys: successor))
        let row = try #require(library.rows.first { $0.k == profilesKey })
        guard case .profileDirectory(let directory) = LibraryWire.openEntry(k: row.k, v: row.v, keys: successor) else {
            Issue.record("the successor household holds no profile directory")
            return
        }
        #expect(directory.liveEntries.map(\.library.keyVersion) == Array(repeating: 2, count: profiles.count))
        let newKeys = directory.liveEntries.map(\.library.key)
        #expect(Set(newKeys).count == profiles.count
                && Set(newKeys).isDisjoint(with: profiles.map(\.key) + [householdKey, adopted]))
        for key in newKeys {
            let moved = edge.library(id(of: key))
            #expect(moved?.wireMin == 4 && moved?.retired == false)
            let names = (moved?.rows ?? []).compactMap { entry -> String? in
                guard case .row(let row) = LibraryWire.openEntry(k: entry.k, v: entry.v, keys: keys(key)) else { return nil }
                return row.name
            }
            #expect(Set(names) == ["set:prefs", "set:plugins"])
        }
        let householdNames = library.rows.compactMap { entry -> String? in
            guard case .row(let row) = LibraryWire.openEntry(k: entry.k, v: entry.v, keys: successor) else { return nil }
            return row.name
        }
        #expect(Set(householdNames) == ["set:prefs", "set:plugins", "set:trust"])
    }
}

func resetDirectory(profileCount: Int = 3) throws -> JSONValue {
    let owner = resetProfileIDs[0]
    let kid = resetProfileIDs[1]
    let adult = resetProfileIDs[2]
    let deleted = "aaaaaaaabbbbccccddddeeeeffff0000"
    let liveEntries = [
        "\"\(owner)\":\(resetEntry(id: owner, role: "owner", keyByte: 17, clock: 1, deleted: false))",
        "\"\(kid)\":\(resetEntry(id: kid, role: "kid", keyByte: 34, clock: 10, deleted: false))",
        "\"\(adult)\":\(resetEntry(id: adult, role: "adult", keyByte: 51, clock: 20, deleted: false))",
    ].prefix(profileCount)
    let allEntries = (Array(liveEntries) + [
        "\"\(deleted)\":\(resetEntry(id: deleted, role: "kid", keyByte: 68, clock: 30, deleted: true))",
    ]).joined(separator: ",\n      ")
    let json = """
    {"format":4,"kind":"profiles","schema":1,"owner":"\(owner)",
     "migration":{"version":1,"attempt":"fedcba9876543210fedcba9876543210",
      "source":{"generation":7,"head":"\(String(repeating: "a", count: 64))"},
      "backup":{"id":"backup-7","digest":"\(String(repeating: "b", count: 64))"},
      "ownerProfile":"\(owner)","ownerHead":"\(String(repeating: "c", count: 64))"},
     "profiles":{
      \(allEntries)}}
    """
    return try JSONValue.parse(Data(json.utf8))
}

private func resetEntry(id: String, role: String, keyByte: UInt8, clock: Int, deleted: Bool) -> String {
    let key = Data(repeating: keyByte, count: 32).base64EncodedString()
    let age = role == "kid" ? "12" : "null"
    let unknown = role == "kid" ? "block" : "allow"
    return """
    {"id":"\(id)","role":"\(role)",
     "display":{"value":{"name":"\(role.capitalized)"},"at":[\(clock),0,"a1b2c3d4e5f60718"]},
     "library":{"value":{"keyVersion":1,"key":"\(key)"},"at":[\(clock),1,"a1b2c3d4e5f60718"]},
     "policy":{"value":{"maximumAge":\(age),"unknownRatings":"\(unknown)"},
               "at":[\(clock),2,"a1b2c3d4e5f60718"]},
     "deleted":{"value":\(deleted),"at":[\(clock),3,"a1b2c3d4e5f60718"]}}
    """
}
