import DenKit
import Foundation
import Testing
@testable import Den

/// A new TV on a server that only starts libraries for members (`403 new_libraries_closed`): it mints a key, den-edge
/// holds no log for it, and it joins the household's library with a code.
@MainActor
@Suite("Joining from a TV whose own library den-edge won't start")
struct LibraryLogJoinRefusedStartTests {
    @Test("it takes a profile household's library, and isn't told to update")
    func test_join_profileHousehold() async throws {
        try await withRetiredSQLiteFixture { try SQLiteTestRoot(prefix: "library-log-join-refused") } operation: { fixture in
        let edge = LogEdge()
        let joined = Data(repeating: 5, count: 32)
        let household = LibraryLogSyncTests.id(joined.base64EncodedString())
        edge.setWireMinimum(household, 5)
        edge.refuseWireThrough = 4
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
        #expect(edge.count(household) > 0, "what the TV saved before joining goes with it")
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
