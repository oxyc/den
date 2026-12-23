import CryptoKit
import DenKit
import Foundation
import Testing
@testable import Den

/// den-spec recovery §9: a code stays with the library it opens. A move — a reset or a join — takes this TV's rows
/// into the new library but never `set:recovery`, whose entries name the old library.
@MainActor
@Suite("Library log: a move leaves the recovery code behind")
struct LibraryLogRecoveryMoveTests {
    @Test("a key reset and a join never carry set:recovery into the new library", arguments: [true, false])
    func test_moveLeavesRecoveryBehind(_ reset: Bool) async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-recovery-move") }) { fixture in
        let edge = LogEdge()
        let keychain = InMemorySecureStore()
        let library = LibraryModel(store: InMemoryLibraryStore())
        let statePath = fixture.root.appendingPathComponent("source.sqlite").path
        let tv = LibraryLogSync(library: library, http: edge, statePath: statePath, secure: keychain,
                                defaults: UserDefaults(suiteName: "library-log-\(UUID())")!)
        fixture.observe(tv)
        await library.addToWatchlist(MediaItem(identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
                                               posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil))
        await tv.sync()
        let keys = { (key: String?) in LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(base64Encoded: key ?? "") ?? Data())) }
        let old = keys(keychain.string(for: .libraryKey))
        // Another device made a code in the old library; this TV reads it.
        let entry = #"{"state":"live","library":"\#(old.id)","sealed":"AAAA","createdAt":1,"by":"b2"}"#
        let recovery = SettingsRow(schema: 2, name: "recovery", values: [
            String(repeating: "ab", count: 16): WireStamped(.string(entry), at: WireStamp(t: 1, c: 0, d: "b2")),
        ])
        let sealed = try LibraryWire.seal(.settings(recovery), keys: old)
        edge.serve(old.id, k: sealed.k, v: sealed.v)
        await tv.sync()
        let read = try #require(await tv.recoveryKeeper())
        #expect(await read.entries().count == 1, "the TV holds the old library's set:recovery")

        if reset {
            #expect(await tv.rekey())
        } else {
            #expect(await tv.join(libraryKey: Data(repeating: 5, count: 32)))
        }
        let newKey = keychain.string(for: .libraryKey)
        let new = keys(newKey)
        #expect(new.id != old.id)
        #expect(edge.count(new.id) > 0, "this TV's rows went up to the new library")
        // Another TV opening the new library finds no recovery entry in it.
        let other = LibraryLogSync(library: LibraryModel(store: InMemoryLibraryStore()), http: edge,
                                   statePath: fixture.root.appendingPathComponent("destination.sqlite").path,
                                   secure: InMemorySecureStore([.libraryKey: try #require(newKey)]),
                                   defaults: UserDefaults(suiteName: "library-log-\(UUID())")!)
        fixture.observe(other)
        fixture.beforeReleasingOwners = {
            await tv.retireTestFixtureWork()
            await other.retireTestFixtureWork()
        }
        await other.sync()
        let opened = try #require(await other.recoveryKeeper())
        #expect(await opened.entries().isEmpty)
        }
    }
}
