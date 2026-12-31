import CryptoKit
import DenKit
import Foundation
import Testing
@testable import Den

/// A new TV on a server that only starts libraries for members (`403 new_libraries_closed`): it mints a key, den-edge
/// holds no log for it, and it joins the household's library with a code.
@MainActor
@Suite("Joining from a TV whose own library den-edge won't start")
struct LibraryLogJoinRefusedStartTests {
    @Test("it takes the household's library, with profiles (5) or without (4), and isn't told to update", arguments: [4, 5])
    func test_join(minimum: Int) async throws {
        try await withRetiredSQLiteFixture { try SQLiteTestRoot(prefix: "library-log-join-refused") } operation: { fixture in
        let edge = LogEdge()
        let joined = Data(repeating: 5, count: 32)
        let household = LibraryLogSyncTests.id(joined.base64EncodedString())
        edge.setWireMinimum(household, minimum)
        edge.refuseWireThrough = minimum - 1
        edge.refuseNewLibraries = true
        let keychain = InMemorySecureStore()
        let library = LibraryModel(store: InMemoryLibraryStore())
        let tv = LibraryLogSync(library: library, http: edge,
                                statePath: fixture.root.appending(path: "log.sqlite").path,
                                secure: keychain, defaults: UserDefaults(suiteName: "library-log-\(UUID())")!,
                                wireVersion: 5)
        fixture.observe(tv) { [tv] in await tv.retireTestFixtureWork() }
        var formats: [LibraryFormat] = []
        tv.onFormat = { format, _ in formats.append(format) }
        await library.addToWatchlist(MediaItem(identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
                                               posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil))
        await tv.sync()
        let own = keychain.string(for: .libraryKey)
        #expect(own != nil && formats.last?.startRefused == true)

        #expect(await tv.join(libraryKey: joined))
        #expect(keychain.string(for: .libraryKey) == joined.base64EncodedString())
        #expect(formats.last?.startRefused == false)
        #expect(formats.last?.updateRequired == false)
        let titles = edge.opened(household, keys: LibraryWire.Keys(libraryKey: SymmetricKey(data: joined)))
            .filter { $0.name == "title:movie:550" }
        #expect(titles.count == (minimum == 4 ? 1 : 0), "a household with profiles holds no titles")
        #expect(await library.store.item(MediaIdentifier(550, .movie)) != nil, "the TV keeps what it had")
        #expect(!edge.exists(LibraryLogSyncTests.id(own)))
        }
    }

    @Test("a short-lived client refused for a wire this TV already speaks doesn't make the TV outdated",
          arguments: [(4, false), (5, false), (6, true)])
    func promotedRefusal(minimum: Int, blocks: Bool) async throws {
        try await withRetiredSQLiteFixture { try SQLiteTestRoot(prefix: "library-log-promoted-426") } operation: { fixture in
        let tv = LibraryLogSync(library: LibraryModel(store: InMemoryLibraryStore()), http: LogEdge(),
                                statePath: fixture.root.appending(path: "log.sqlite").path,
                                secure: InMemorySecureStore(), defaults: UserDefaults(suiteName: "library-log-\(UUID())")!,
                                wireVersion: 5)
        fixture.observe(tv) { [tv] in await tv.retireTestFixtureWork() }
        await tv.sync()

        await tv.rememberUpdateRequired(minimum)
        #expect(await tv.openLog()?.updateRequestBlocked == blocks)
        }
    }
}
