import Compression
import CryptoKit
import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Profile-aware key reset guard")
struct ProfileAwareKeyResetTests {
    @Test("legacy reset refuses a committed directory before copying or retiring anything")
    func resetIsRefused() async throws {
        let suite = "profile-reset-\(UUID())"
        try await withRetiredSQLiteFixture({
            try SQLiteTestRoot(prefix: "profile-reset") {
                UserDefaults.standard.removePersistentDomain(forName: suite)
            }
        }) { fixture in
        let edge = LogEdge()
        let keychain = InMemorySecureStore()
        let library = LibraryModel(store: InMemoryLibraryStore())
        let statePath = fixture.root.appendingPathComponent("log.sqlite").path
        let defaults = UserDefaults(suiteName: suite)!
        let sync = LibraryLogSync(library: library, http: edge, statePath: statePath,
                                  secure: keychain, defaults: defaults)
        fixture.observe(sync)
        fixture.beforeReleasingOwners = { [sync] in await sync.retireTestFixtureWork() }
        await library.addToWatchlist(MediaItem(identifier: MediaIdentifier(550, .movie), title: "Fight Club",
                                               overview: "", posterPath: nil, backdropPath: nil,
                                               voteAverage: 0, releaseDate: nil))
        await sync.sync()
        let old = try #require(keychain.string(for: .libraryKey))
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: try #require(Data(base64Encoded: old))))
        let profiles = try profileDirectoryRow(keys: keys)
        edge.serve(keys.id, k: profiles.k, v: profiles.v)

        #expect(!(await sync.rekey()))
        #expect(keychain.string(for: .libraryKey) == old)
        #expect(edge.exists(keys.id))
        #expect(edge.successor(keys.id) == nil)
        guard case .valid = await sync.currentProfileDirectorySnapshot().state else {
            Issue.record("the authenticated directory should remain active after reset is refused")
            return
        }
        }
    }

    @Test("legacy reset refuses an authenticated but invalid profile directory")
    func invalidDirectoryRefusesReset() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "profile-invalid-reset") }) { fixture in
        let edge = LogEdge()
        let keychain = InMemorySecureStore()
        let statePath = fixture.root.appendingPathComponent("log.sqlite").path
        let sync = LibraryLogSync(library: LibraryModel(store: InMemoryLibraryStore()), http: edge,
                                  statePath: statePath, secure: keychain,
                                  defaults: UserDefaults(suiteName: "profile-reset-\(UUID())")!)
        fixture.observe(sync)
        fixture.beforeReleasingOwners = { [sync] in await sync.retireTestFixtureWork() }
        await sync.sync()
        let old = try #require(keychain.string(for: .libraryKey))
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: try #require(Data(base64Encoded: old))))
        let invalid = try LibraryWire.seal(Data(#"{"format":4,"kind":"profiles","schema":1}"#.utf8),
                                           name: "profiles", keys: keys)
        edge.serve(keys.id, k: invalid.k, v: invalid.v)

        #expect(!(await sync.rekey()))
        #expect(keychain.string(for: .libraryKey) == old)
        #expect(edge.exists(keys.id))
        #expect(edge.successor(keys.id) == nil)
        #expect(!edge.wroteBatch(toOtherThan: keys.id))
        #expect(await sync.currentProfileDirectorySnapshot().state == .invalid)
        }
    }

    @Test("a profile directory appearing after reset preflight prevents any destination write")
    func directoryRaceRefusesReset() async throws {
        for invalid in [false, true] {
            try await withRetiredSQLiteFixture({
                try SQLiteTestRoot(prefix: "profile-reset-race")
            }) { fixture in
            let edge = LogEdge()
            let keychain = InMemorySecureStore()
            let statePath = fixture.root.appendingPathComponent("log.sqlite").path
            let sync = LibraryLogSync(library: LibraryModel(store: InMemoryLibraryStore()), http: edge,
                                      statePath: statePath, secure: keychain,
                                      defaults: UserDefaults(suiteName: "profile-reset-race-\(UUID())")!)
            fixture.observe(sync)
            fixture.beforeReleasingOwners = { [sync] in await sync.retireTestFixtureWork() }
            await sync.sync()
            let old = try #require(keychain.string(for: .libraryKey))
            let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: try #require(Data(base64Encoded: old))))
            let profiles = try invalid
                ? LibraryWire.seal(Data(#"{"format":4,"kind":"profiles","schema":1}"#.utf8),
                                   name: "profiles", keys: keys)
                : profileDirectoryRow(keys: keys)
            edge.serveOnOtherLibraryRead(keys.id, k: profiles.k, v: profiles.v)

            #expect(!(await sync.rekey()), "invalid: \(invalid)")
            #expect(keychain.string(for: .libraryKey) == old, "invalid: \(invalid)")
            #expect(edge.exists(keys.id), "invalid: \(invalid)")
            #expect(edge.successor(keys.id) == nil, "invalid: \(invalid)")
            #expect(!edge.wroteBatch(toOtherThan: keys.id), "invalid: \(invalid)")
            }
        }
    }

    private func profileDirectoryRow(keys: LibraryWire.Keys) throws -> (k: String, v: String) {
        let owner = "00112233445566778899aabbccddeeff"
        let kid = "11112222333344445555666677778888"
        let document = """
        {"format":4,"kind":"profiles","schema":1,"owner":"\(owner)",
         "migration":{"version":1,"attempt":"0123456789abcdef0123456789abcdef",
          "source":{"generation":7,"head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          "backup":{"id":"backup-7","digest":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
          "ownerProfile":"\(owner)","ownerHead":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},
         "profiles":{"\(owner)":\(entry(.init(id: owner, role: "owner", name: "Owner",
          key: "ERERERERERERERERERERERERERERERERERERERERERE=", age: "null", unknown: "allow", clock: 1))),
          "\(kid)":\(entry(.init(id: kid, role: "kid", name: "Kid",
          key: "IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI=", age: "12", unknown: "block", clock: 10)))}}
        """
        let source = Data(document.utf8)
        var compressed = [UInt8](repeating: 0, count: max(4096, source.count * 2))
        let written = source.withUnsafeBytes { bytes in
            compression_encode_buffer(&compressed, compressed.count,
                                      bytes.bindMemory(to: UInt8.self).baseAddress!, source.count,
                                      nil, COMPRESSION_ZLIB)
        }
        guard written > 0 else { throw FixtureError.compression }
        return try LibraryWire.seal(Data([0]) + compressed.prefix(written), name: "profiles", keys: keys)
    }

    private struct Entry {
        let id: String
        let role: String
        let name: String
        let key: String
        let age: String
        let unknown: String
        let clock: Int
    }

    private func entry(_ value: Entry) -> String {
        """
        {"id":"\(value.id)","role":"\(value.role)",
         "display":{"value":{"name":"\(value.name)"},"at":[\(value.clock),0,"a1b2c3d4e5f60718"]},
         "library":{"value":{"keyVersion":1,"key":"\(value.key)"},"at":[\(value.clock),1,"a1b2c3d4e5f60718"]},
         "policy":{"value":{"maximumAge":\(value.age),"unknownRatings":"\(value.unknown)"},
                   "at":[\(value.clock),2,"a1b2c3d4e5f60718"]},
         "deleted":{"value":false,"at":[\(value.clock),3,"a1b2c3d4e5f60718"]}}
        """
    }

    private enum FixtureError: Error { case compression }
}
