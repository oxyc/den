import CryptoKit
import DenKit
import Foundation
import Testing
@testable import Den

/// Moves den-edge couldn't settle on its own (den-spec library-v4 §12): a held move, kept apart from
/// the pending one and taken up only by hand, and a stranded move's merge whose ending answer was lost.
@MainActor
@Suite("Library log sync: held and stranded moves")
struct LibraryLogSyncHeldTests {
    private static func id(_ key: String?) -> String {
        LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(base64Encoded: key ?? "") ?? Data())).id
    }

    private static func tag(_ key: String?) -> String { LibraryLog.successorTag(id(key)) }

    /// A TV holding a v4 library on `edge` with `title` (id `tmdb`) on its watchlist.
    private func tv(_ edge: LogEdge, _ keychain: InMemorySecureStore, fixture: SQLiteTestRoot, tmdb: Int = 550,
                    title: String = "Fight Club") async -> LibraryLogSync {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let tv = LibraryLogSync(library: library, http: edge,
                                statePath: fixture.root.appending(path: "log-\(UUID()).sqlite").path,
                                secure: keychain, defaults: UserDefaults(suiteName: "library-log-\(UUID())")!)
        fixture.observe(tv) { [tv] in await tv.retireTestFixtureWork() }
        await library.addToWatchlist(MediaItem(identifier: MediaIdentifier(tmdb, .movie), title: title, overview: "",
                                               posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil))
        await tv.sync()
        return tv
    }

    /// A reset on a den-edge before successor tags: its `410` names none, so the move is held.
    private func heldReset(_ edge: LogEdge, _ keychain: InMemorySecureStore, fixture: SQLiteTestRoot) async throws
        -> (LibraryLogSync, LibraryLogSync.PendingMove) {
        edge.legacy = true
        let tv = await tv(edge, keychain, fixture: fixture)
        edge.failDelete = (500, true)
        #expect(await tv.rekey() == false)
        edge.legacy = false
        return (tv, try #require(LibraryLogSync.held(keychain)?.first))
    }

    @Test("a stranded merge whose DELETE answer was lost is found done by the 410 naming the current library")
    func test_strandedMerge_lostAnswer() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-held") }) { fixture in
        let edge = LogEdge()
        let keychain = InMemorySecureStore()
        let tv = await tv(edge, keychain, fixture: fixture)
        edge.loseDeleteAnswer = true
        #expect(await tv.rekey() == false)
        let pending = try #require(LibraryLogSync.pending(keychain))
        edge.unreachable = false

        let hostKeychain = InMemorySecureStore()
        _ = await self.tv(edge, hostKeychain, fixture: fixture, tmdb: 603, title: "The Matrix")
        let current = try #require(hostKeychain.string(for: .libraryKey))
        keychain.set(current, for: .libraryKey)
        // The merge's DELETE retires the moved library, naming the current one, and its answer is lost.
        edge.loseDeleteAnswer = true
        await tv.sync()
        #expect(edge.successor(Self.id(pending.to)) == .some(Self.tag(current)))
        #expect(LibraryLogSync.pending(keychain) == pending, "kept while the merge's ending is unknown")

        edge.unreachable = false
        await tv.sync()
        #expect(LibraryLogSync.pending(keychain) == nil, "the 410 names the current library: the merge is done")
        #expect(keychain.string(for: .libraryKey) == current)
        #expect(await tv.rekey(), "nothing pending blocks a later move")
        }
    }

    @Test("\"Use the new key\" on a held reset adopts its key when the library hasn't changed since")
    func test_adoptHeld() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-held") }) { fixture in
        let edge = LogEdge()
        let keychain = InMemorySecureStore()
        let (tv, held) = try await heldReset(edge, keychain, fixture: fixture)
        #expect(keychain.string(for: .libraryKey) == held.from)

        #expect(await tv.adoptHeld())
        #expect(keychain.string(for: .libraryKey) == held.to)
        #expect(LibraryLogSync.held(keychain) == [] && !tv.heldMove)
        #expect(edge.exists(Self.id(held.to)))
        }
    }

    @Test("a held reset blocks no later move, and taken up after a key change is merged, its key kept until then")
    func test_heldDoesNotBlock_thenMerged() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-held") }) { fixture in
        let edge = LogEdge()
        let keychain = InMemorySecureStore()
        let (tv, held) = try await heldReset(edge, keychain, fixture: fixture)
        // A title only the held library has, so the merge below shows in the current library's count.
        _ = await self.tv(edge, InMemorySecureStore([.libraryKey: held.to]), fixture: fixture,
                          tmdb: 27205, title: "Inception")

        // Joining another library still works, and so does a reset from it.
        let hostKeychain = InMemorySecureStore()
        _ = await self.tv(edge, hostKeychain, fixture: fixture, tmdb: 603, title: "The Matrix")
        let joined = try #require(hostKeychain.string(for: .libraryKey))
        #expect(await tv.join(libraryKey: try #require(Data(base64Encoded: joined))))
        #expect(await tv.rekey())
        let current = try #require(keychain.string(for: .libraryKey))
        #expect(current != joined && current != held.to)
        #expect(LibraryLogSync.held(keychain) == [held], "the held key is never dropped by a later move")

        let before = edge.count(Self.id(current))
        #expect(await tv.adoptHeld())
        #expect(keychain.string(for: .libraryKey) == current, "the current library isn't overwritten")
        #expect(edge.count(Self.id(current)) > before, "the held library's rows were merged into it")
        #expect(edge.successor(Self.id(held.to)) == .some(Self.tag(current)))
        #expect(LibraryLogSync.held(keychain) == [] && !tv.heldMove)
        }
    }
}
