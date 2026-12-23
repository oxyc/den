import CryptoKit
import DenKit
import Foundation
import Testing
@testable import Den

/// The record log's library key: one per library, and never a second one by accident (issue #8, N2).
@MainActor
@Suite("Library log sync (P2)")
struct LibraryLogSyncTests {
    private final class UnreadableKeychain: SecureStore, @unchecked Sendable {
        var writes = 0
        func string(for key: SecretKey) -> String? { nil }
        func read(_ key: SecretKey) -> SecureRead { .failed }
        func set(_ value: String?, for key: SecretKey) -> Bool {
            writes += 1
            return true
        }
        func removeAll() {}
    }

    static func id(_ key: String?) -> String {
        LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(base64Encoded: key ?? "") ?? Data())).id
    }

    /// The successor tag a reset to the library `key` opens names (`LibraryLog.successorTag`).
    private static func tag(_ key: String?) -> String { LibraryLog.successorTag(id(key)) }

    /// A TV holding a v4 library on `edge` with Fight Club on its watchlist.
    func tvWithLibrary(_ edge: LogEdge, fixture: SQLiteTestRoot,
                       keychain: any SecureStore = InMemorySecureStore())
        async -> (LibraryLogSync, LibraryModel) {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let tv = LibraryLogSync(library: library, http: edge,
                                statePath: fixture.root.appending(path: "log-\(UUID()).sqlite").path,
                                secure: keychain, defaults: UserDefaults(suiteName: "library-log-\(UUID())")!)
        fixture.observe(tv) { [tv] in await tv.retireTestFixtureWork() }
        await library.addToWatchlist(MediaItem(identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
                                               posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil))
        await tv.sync()
        return (tv, library)
    }

    @Test("a reset on v4 moves every row to a new library, ends the old one, and only then changes the key")
    func test_rekey() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let edge = LogEdge()
        let keychain = WatchedKeychain()
        let (tv, _) = await tvWithLibrary(edge, fixture: fixture, keychain: keychain)
        let old = keychain.string(for: .libraryKey)
        let rows = edge.count(Self.id(old))
        #expect(rows > 0)
        keychain.oldLibraryGone = { edge.successor(Self.id(old)) != nil }

        #expect(await tv.rekey())
        let new = keychain.string(for: .libraryKey)
        #expect(new != nil && new != old)
        #expect(edge.successor(Self.id(old)) == .some(Self.tag(new)), "the old library is retired, naming the new one")
        #expect(edge.count(Self.id(new)) >= rows, "every row went up to the new library")
        let previous = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(base64Encoded: old ?? "") ?? Data()))
        #expect(edge.member(Self.id(new)) == "\(previous.id):\(previous.member)",
                "the new library's first write names the old one, for den-edge's NEW_LIBRARIES=members")
        #expect(keychain.keyWrites == [true], "the key the other TVs follow changed only once the old library was gone")
        #expect(keychain.string(for: .libraryKeyPending) == nil)
        }
    }

    @Test("joining another library merges this TV's rows into it and ends this TV's old library")
    func test_join() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let edge = LogEdge()
        let hostKeychain = InMemorySecureStore()
        _ = await tvWithLibrary(edge, fixture: fixture, keychain: hostKeychain)
        let joined = try #require(hostKeychain.string(for: .libraryKey))
        let keychain = InMemorySecureStore()
        let library = LibraryModel(store: InMemoryLibraryStore())
        let tv = LibraryLogSync(library: library, http: edge,
                                statePath: fixture.root.appending(path: "log-\(UUID()).sqlite").path,
                                secure: keychain, defaults: UserDefaults(suiteName: "library-log-\(UUID())")!)
        fixture.observe(tv) { [tv] in await tv.retireTestFixtureWork() }
        await library.addToWatchlist(MediaItem(identifier: MediaIdentifier(603, .movie), title: "The Matrix", overview: "",
                                               posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil))
        await tv.sync()
        let old = keychain.string(for: .libraryKey)
        let before = edge.count(Self.id(joined))

        let joinedData = try #require(Data(base64Encoded: joined))
        #expect(await tv.join(libraryKey: joinedData))
        #expect(keychain.string(for: .libraryKey) == joined)
        #expect(edge.successor(Self.id(old)) == .some(Self.tag(joined)))
        #expect(edge.count(Self.id(joined)) > before, "this TV's titles went into the joined library")
        #expect(edge.exists(Self.id(joined)))
        }
    }

    @Test("a DELETE that retired the library and then answered 500, or 410 to a replay, still finishes the reset")
    func test_rekey_deleteAnsweredAfterRetiring() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        for status in [500, 410] {
            let edge = LogEdge()
            let keychain = InMemorySecureStore()
            let (tv, _) = await tvWithLibrary(edge, fixture: fixture, keychain: keychain)
            let old = keychain.string(for: .libraryKey)
            edge.failDelete = (status, true)

            #expect(await tv.rekey(), "\(status)")
            let new = keychain.string(for: .libraryKey)
            #expect(new != old && edge.exists(Self.id(new)), "the new library is kept and adopted, not deleted")
            #expect(edge.successor(Self.id(old)) == .some(Self.tag(new)))
            #expect(keychain.string(for: .libraryKeyPending) == nil)
        }
        }
    }

    @Test("a DELETE that failed with the library still there leaves the key and the old library, fenced")
    func test_rekey_deleteFailedBeforeRetiring() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let edge = LogEdge()
        let keychain = InMemorySecureStore()
        let library = LibraryModel(store: InMemoryLibraryStore())
        let tv = LibraryLogSync(library: library, http: edge,
                                statePath: fixture.root.appending(path: "log-\(UUID()).sqlite").path,
                                secure: keychain, defaults: UserDefaults(suiteName: "library-log-\(UUID())")!)
        fixture.observe(tv) { [tv] in await tv.retireTestFixtureWork() }
        await library.addToWatchlist(MediaItem(identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
                                               posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil))
        await tv.sync()
        let old = keychain.string(for: .libraryKey)
        let rows = edge.count(Self.id(old))
        edge.failDelete = (500, false)

        #expect(await tv.rekey() == false)
        #expect(keychain.string(for: .libraryKey) == old)
        #expect(edge.exists(Self.id(old)) && edge.successor(Self.id(old)) == nil)
        #expect(edge.count(Self.id(old)) > rows, "fenced: this TV's device entry written, so a late DELETE is refused")
        #expect(keychain.string(for: .libraryKeyPending) == nil)
        }
    }

    @Test("a failed join leaves this TV's stores without the other library's titles")
    func test_join_failedTouchesNothing() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let edge = LogEdge()
        let hostKeychain = InMemorySecureStore()
        _ = await tvWithLibrary(edge, fixture: fixture, keychain: hostKeychain)
        let joined = try #require(hostKeychain.string(for: .libraryKey))
        let keychain = InMemorySecureStore()
        let library = LibraryModel(store: InMemoryLibraryStore())
        let tv = LibraryLogSync(library: library, http: edge,
                                statePath: fixture.root.appending(path: "log-\(UUID()).sqlite").path,
                                secure: keychain, defaults: UserDefaults(suiteName: "library-log-\(UUID())")!)
        fixture.observe(tv) { [tv] in await tv.retireTestFixtureWork() }
        await library.addToWatchlist(MediaItem(identifier: MediaIdentifier(603, .movie), title: "The Matrix", overview: "",
                                               posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil))
        await tv.sync()
        edge.failDelete = (500, false)

        let joinedData = try #require(Data(base64Encoded: joined))
        #expect(await tv.join(libraryKey: joinedData) == false)
        #expect(await library.store.item(MediaIdentifier(550, .movie)) == nil, "the joined library's title isn't here")
        #expect(await library.store.item(MediaIdentifier(603, .movie)) != nil)
        }
    }

    @Test("a reset whose DELETE answer is lost stays pending, and the next sync finishes it")
    func test_rekey_lostAnswerSettles() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let edge = LogEdge()
        let keychain = InMemorySecureStore()
        let (tv, _) = await tvWithLibrary(edge, fixture: fixture, keychain: keychain)
        let old = keychain.string(for: .libraryKey)
        edge.loseDeleteAnswer = true

        #expect(await tv.rekey() == false)
        #expect(keychain.string(for: .libraryKey) == old, "not adopted while den-edge can't say the move was this one")
        let pending = try #require(LibraryLogSync.pending(keychain))
        #expect(edge.successor(Self.id(old)) != nil)

        edge.unreachable = false
        await tv.sync()
        let new = keychain.string(for: .libraryKey)
        #expect(new != old && edge.successor(Self.id(old)) == .some(Self.tag(new)))
        #expect(pending.from == old && pending.to == new)
        #expect(keychain.string(for: .libraryKeyPending) == nil)
        }
    }

    @Test("a finished move over a library key that changed since is merged into the current library, not adopted")
    func test_pendingMoveMergedIntoChangedKey() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let edge = LogEdge()
        let keychain = InMemorySecureStore()
        let (tv, _) = await tvWithLibrary(edge, fixture: fixture, keychain: keychain)
        edge.loseDeleteAnswer = true
        #expect(await tv.rekey() == false)
        let pending = try #require(LibraryLogSync.pending(keychain))
        let moved = edge.count(Self.id(pending.to))
        #expect(moved > 0)
        edge.unreachable = false

        // Another TV joined a library meanwhile — one holding The Matrix — and iCloud carried its key here.
        let hostKeychain = InMemorySecureStore()
        let hostLibrary = LibraryModel(store: InMemoryLibraryStore())
        let host = LibraryLogSync(library: hostLibrary, http: edge,
                                  statePath: fixture.root.appending(path: "log-\(UUID()).sqlite").path,
                                  secure: hostKeychain, defaults: UserDefaults(suiteName: "library-log-\(UUID())")!)
        fixture.observe(host) { [host] in await host.retireTestFixtureWork() }
        await hostLibrary.addToWatchlist(MediaItem(identifier: MediaIdentifier(603, .movie), title: "The Matrix", overview: "",
                                                   posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil))
        await host.sync()
        let joined = try #require(hostKeychain.string(for: .libraryKey))
        let before = edge.count(Self.id(joined))
        keychain.set(joined, for: .libraryKey)
        await tv.sync()
        #expect(keychain.string(for: .libraryKey) == joined, "not overwritten by the move")
        // The moved library — the only copy of what it carried — is merged into the current one, then ended.
        #expect(edge.count(Self.id(joined)) > before)
        #expect(edge.successor(Self.id(pending.to)) == .some(Self.tag(joined)))
        #expect(keychain.string(for: .libraryKeyPending) == nil, "its key goes only once the merge is done")
        }
    }

    @Test("a pending move whose old library den-edge doesn't have waits, and deletes nothing")
    func test_pendingMoveUndecidedWhileMissing() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let edge = LogEdge()
        let keychain = InMemorySecureStore()
        let (tv, _) = await tvWithLibrary(edge, fixture: fixture, keychain: keychain)
        let new = Data(repeating: 9, count: 32).base64EncodedString()
        _ = await tvWithLibrary(edge, fixture: fixture, keychain: InMemorySecureStore([.libraryKey: new]))
        let missing = Data(repeating: 8, count: 32).base64EncodedString()
        #expect(LibraryLogSync.keep(.init(from: missing, to: new, joining: false), in: keychain))
        await tv.sync()
        #expect(LibraryLogSync.pending(keychain) != nil)
        #expect(edge.exists(Self.id(new)), "never deleted while the old library is undecided")
        }
    }

    @Test("a 410 naming no successor (a den-edge before tags) keeps the new key, held and readable, and adopts nothing")
    func test_rekey_heldOnUnnamedMove() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let edge = LogEdge()
        edge.legacy = true
        let keychain = InMemorySecureStore()
        let (tv, _) = await tvWithLibrary(edge, fixture: fixture, keychain: keychain)
        let old = keychain.string(for: .libraryKey)
        edge.failDelete = (500, true)

        #expect(await tv.rekey() == false)
        #expect(keychain.string(for: .libraryKey) == old, "not adopted: den-edge can't say whose move it was")
        let held = try #require(LibraryLogSync.held(keychain)?.first)
        #expect(tv.heldMove && held.from == old)
        #expect(LibraryLogSync.pending(keychain) == nil, "kept apart, so it doesn't block a later move")
        // The only key to the library is kept, and opens it.
        #expect(Data(base64Encoded: held.to)?.count == 32)
        #expect(edge.count(Self.id(held.to)) > 0)

        // Later syncs still can't prove it: nothing changes on its own.
        await tv.sync()
        #expect(keychain.string(for: .libraryKey) == old)
        #expect(LibraryLogSync.held(keychain) == [held])
        #expect(edge.exists(Self.id(held.to)))
        #expect(LibraryFormatStatus(resetUnknown: tv.heldMove).notice == LibraryFormatStatus.resetUnknownNotice)
        }
    }

    @Test("a reset cut short before the DELETE is undone: the old library stays, the new one goes")
    func test_pendingResetUndone() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let edge = LogEdge()
        let keychain = InMemorySecureStore()
        let (tv, _) = await tvWithLibrary(edge, fixture: fixture, keychain: keychain)
        let old = try #require(keychain.string(for: .libraryKey))
        // A crash mid-copy: the move pending, and a partial new library on den-edge.
        let new = Data(repeating: 4, count: 32).base64EncodedString()
        _ = await tvWithLibrary(edge, fixture: fixture, keychain: InMemorySecureStore([.libraryKey: new]))
        #expect(edge.exists(Self.id(new)))
        #expect(LibraryLogSync.keep(.init(from: old, to: new, joining: false), in: keychain))

        await tv.sync()
        #expect(keychain.string(for: .libraryKey) == old)
        #expect(edge.exists(Self.id(old)))
        #expect(!edge.exists(Self.id(new)))
        #expect(keychain.string(for: .libraryKeyPending) == nil)
        }
    }

    @Test("a TV whose library moved on another device says so, and joins without carrying anything")
    func test_movedLibrary() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let edge = LogEdge()
        let keychain = InMemorySecureStore()
        let (tv, _) = await tvWithLibrary(edge, fixture: fixture, keychain: keychain)
        var formats: [LibraryFormat] = []
        tv.onFormat = { format, _ in formats.append(format) }
        let old = keychain.string(for: .libraryKey)
        let joined = Data(repeating: 6, count: 32).base64EncodedString()
        edge.retire(Self.id(old), successor: Self.id(joined))

        await tv.sync()
        #expect(formats.last?.moved == true)
        #expect(LibraryFormatStatus(format: formats.last).notice == LibraryFormatStatus.movedNotice)
        let joinedData = try #require(Data(base64Encoded: joined))
        #expect(await tv.join(libraryKey: joinedData))
        #expect(keychain.string(for: .libraryKey) == joined)
        }
    }

    @Test("a TV with no library takes the joined one; an unreadable Keychain switches nothing")
    func test_join_freshOrUnreadable() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let keychain = InMemorySecureStore()
        let joined = Data(repeating: 5, count: 32)
        #expect(await sync(keychain, fixture: fixture, http: LogEdge()).join(libraryKey: joined))
        #expect(keychain.string(for: .libraryKey) == joined.base64EncodedString())
        let unreadable = UnreadableKeychain()
        #expect(await sync(unreadable, fixture: fixture).join(libraryKey: joined) == false)
        #expect(unreadable.writes == 0)
        }
    }

    @Test("with no library yet there is nothing to rekey")
    func test_rekey_noLibrary() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        #expect(await sync(InMemorySecureStore(), fixture: fixture).rekey() == false)
        }
    }

    private func sync(_ secure: any SecureStore, fixture: SQLiteTestRoot, http: any HTTPClient = LogEdge(),
                      statePath: String? = nil,
                      defaults: UserDefaults = UserDefaults(suiteName: "library-log-\(UUID())")!) -> LibraryLogSync {
        let sync = LibraryLogSync(
            library: LibraryModel(store: InMemoryLibraryStore()), http: http,
            statePath: statePath ?? fixture.root.appending(path: "log-\(UUID()).sqlite").path,
            secure: secure, defaults: defaults
        )
        fixture.observe(sync) { [sync] in await sync.retireTestFixtureWork() }
        return sync
    }

    @Test("a TV that remembers its library waits for the key even after Caches is purged")
    func test_libraryKey_notMintedAfterCachesPurge() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let defaults = UserDefaults(suiteName: "library-log-\(UUID())")!
        defaults.set("0123456789abcdef0123456789abcdef", forKey: "den.libraryLog.libraryID")
        let keychain = InMemorySecureStore()
        #expect(await sync(keychain, fixture: fixture, defaults: defaults).resolveLibraryKey() == nil)
        #expect(keychain.string(for: .libraryKey) == nil)
        }
    }

    @Test("a first library key is minted once, and every instance reads the same one")
    func test_libraryKey_mintedOnce() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let keychain = InMemorySecureStore()
        let first = try #require(await sync(keychain, fixture: fixture).resolveLibraryKey())
        #expect(await sync(keychain, fixture: fixture).resolveLibraryKey() == first)
        #expect(keychain.string(for: .libraryKey) == first)
        #expect(Data(base64Encoded: first)?.count == 32)
        }
    }

    @Test("a TV that has synced and lost its key waits rather than forking the library")
    func test_libraryKey_notMintedOnASyncedTV() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let statePath = fixture.root.appending(path: "log.sqlite").path
        try Data().write(to: URL(fileURLWithPath: statePath))
        let keychain = InMemorySecureStore()
        #expect(await sync(keychain, fixture: fixture, statePath: statePath).resolveLibraryKey() == nil)
        #expect(keychain.string(for: .libraryKey) == nil)
        }
    }

    @Test("a failed Keychain read never mints a key over the shared one")
    func test_libraryKey_notMintedOnFailedRead() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-log-sync") }) { fixture in
        let keychain = UnreadableKeychain()
        #expect(await sync(keychain, fixture: fixture).resolveLibraryKey() == nil)
        #expect(keychain.writes == 0)
        }
    }

    @Test("episode progress round-trips between two TVs' stores, un-watches and dismissals included")
    func test_episodeProgress_roundTrips() {
        let series = MediaIdentifier(95396, .tv)
        func store(_ seconds: Double) -> EpisodeProgressStore {
            EpisodeProgressStore(defaults: UserDefaults(suiteName: "episodes-\(UUID())")!,
                                 now: { Date(timeIntervalSince1970: 1_789_000_000 + seconds) })
        }
        let (tvA, tvB) = (store(10), store(20))
        tvA.record(series: series, season: 1, episode: 2, fraction: 1, timeSeconds: 3000)
        tvA.dismiss(series)
        #expect(tvB.mergeFromLog(episodes: tvA.logStates(), extras: tvA.logExtras()))
        #expect(tvB.isWatched(series: series, season: 1, episode: 2))
        #expect(!tvB.mergeFromLog(episodes: tvA.logStates(), extras: tvA.logExtras()), "merging again changes nothing")

        tvB.markEpisode(series: series, season: 1, episode: 2, watched: false)   // later than A's play
        #expect(tvA.mergeFromLog(episodes: tvB.logStates(), extras: tvB.logExtras()))
        #expect(!tvA.isWatched(series: series, season: 1, episode: 2))
        #expect(tvA.logExtras()[series]?.dismissedAt == Date(timeIntervalSince1970: 1_789_000_010))
    }

    /// The wire carries progress, seconds and un-watch stamps — never display text (`spec/wire/library-v2.md`
    /// §3, "What rows don't carry"). So a mark that reaches another device, or is restored onto this one after
    /// a reinstall, arrives nameless — and Continue Watching drops a title-less mark. The position is sitting
    /// safe in the log while the row shows nothing, which is exactly how a half-watched series "disappears"
    /// after reinstalling, and why the TV and the web can show entirely different lists: the web names its
    /// marks from TMDB and the TV did not.
    ///
    /// The middle assertion is the bug, kept deliberately: it is what the store does before the repair runs.
    @Test("a restored mark gets its name back, so Continue Watching can show it again")
    func test_restoredMark_isNamedSoItCanBeShown() async {
        let series = MediaIdentifier(95396, .tv)
        func store(_ seconds: Double) -> EpisodeProgressStore {
            EpisodeProgressStore(defaults: UserDefaults(suiteName: "episodes-\(UUID())")!,
                                 now: { Date(timeIntervalSince1970: 1_789_000_000 + seconds) })
        }
        let played = store(10)
        played.record(series: series, season: 2, episode: 3, fraction: 0.4,
                      seriesItem: MediaItem(identifier: series, title: "Veronika", overview: "",
                                            posterPath: "/veronika.jpg", backdropPath: nil,
                                            voteAverage: 7.6, releaseDate: nil),
                      timeSeconds: 900)
        #expect(played.continueWatching().first?.series.title == "Veronika")

        let fresh = store(20)
        #expect(fresh.mergeFromLog(episodes: played.logStates(), extras: played.logExtras()))
        #expect(fresh.continueWatching().isEmpty, "the progress crossed the wire; the name did not")

        // Built inline rather than through a local helper: the resolver is `@Sendable`, so capturing a
        // main-actor-isolated function here would not compile.
        fresh.resolveDisplay = { id in
            MediaItem(identifier: id, title: "Veronika", overview: "", posterPath: "/veronika.jpg",
                      backdropPath: nil, voteAverage: 7.6, releaseDate: nil)
        }
        await fresh.hydrateMissingContinueDisplay()
        let entry = fresh.continueWatching().first
        #expect(entry?.series.title == "Veronika")
        #expect(entry?.coord == EpisodeCoord(season: 2, episode: 3))
        #expect(entry?.resumeSeconds == 900, "and it resumes where it was left, not at the start")
    }

    /// A progress tick carries whatever `seriesItem` the playing view holds, and a deep-linked or
    /// remote-started play holds none — so rebuilding the mark from the argument alone blanked the display of
    /// a mark that already had one, and the series fell out of Continue Watching mid-episode.
    @Test("a later tick without display keeps the name the mark already had")
    func test_progressTick_keepsExistingDisplay() {
        let series = MediaIdentifier(95396, .tv)
        let progress = EpisodeProgressStore(defaults: UserDefaults(suiteName: "episodes-\(UUID())")!)
        progress.record(series: series, season: 2, episode: 3, fraction: 0.2,
                        seriesItem: MediaItem(identifier: series, title: "Veronika", overview: "",
                                              posterPath: "/veronika.jpg", backdropPath: nil,
                                              voteAverage: 7.6, releaseDate: nil),
                        timeSeconds: 400)
        progress.record(series: series, season: 2, episode: 3, fraction: 0.5, timeSeconds: 1000)
        let entry = progress.continueWatching().first
        #expect(entry?.series.title == "Veronika")
        #expect(entry?.series.posterPath == "/veronika.jpg")
        #expect(entry?.resumeSeconds == 1000)
    }
}
