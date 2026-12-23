import CryptoKit
import DenKit
import Foundation
import Synchronization
import Testing
@testable import Den

/// Nothing competes for the CPU unless it has to. A reconciliation poll pass that found nothing syncs
/// nothing; a write to UserDefaults that no setting is read from reads no settings; a secret asked for on every
/// request is read from the Keychain once.
@MainActor
@Suite("Quiet background work", .serialized)
struct QuietBackgroundTests {
    /// The Keychain, counting its reads.
    final class CountingKeychain: SecureStore, @unchecked Sendable {
        let inner = InMemorySecureStore()
        let reads = Mutex(0)
        func string(for key: SecretKey) -> String? {
            reads.withLock { $0 += 1 }
            return inner.string(for: key)
        }
        @discardableResult
        func set(_ value: String?, for key: SecretKey) -> Bool { inner.set(value, for: key) }
        func removeAll() { inner.removeAll() }
    }

    /// The settings bridge, counting its reads.
    final class CountingSettings: SettingsSyncing, @unchecked Sendable {
        let reads = Mutex(0)
        func settings() -> [String: [String: ConfigValue?]] {
            reads.withLock { $0 += 1 }
            return ["prefs": ["den.hideAnime": .bool(true)]]
        }
        func apply(_ changes: [String: [String: ConfigValue?]]) async {}
    }

    final class Clock {
        var now = ContinuousClock.now
    }

    private func path(_ fixture: SQLiteTestRoot) -> String {
        fixture.root.appendingPathComponent("quiet.sqlite").path
    }

    private func tv(_ edge: LogEdge, fixture: SQLiteTestRoot, secure: any SecureStore,
                    settings: (any SettingsSyncing)? = nil,
                    notificationDefaults: UserDefaults? = nil) async -> (LibraryLogSync, Clock) {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let sync = LibraryLogSync(library: library, settings: settings, http: edge, statePath: path(fixture), secure: secure,
                                  defaults: UserDefaults(suiteName: "quiet-\(UUID())")!,
                                  notificationDefaults: notificationDefaults)
        fixture.observe(sync) { [sync] in await sync.retireTestFixtureWork() }
        let clock = Clock()
        sync.clock = { clock.now }
        await library.addToWatchlist(MediaItem(identifier: MediaIdentifier(550, .movie), title: "Fight Club",
                                               overview: "", posterPath: nil, backdropPath: nil, voteAverage: 0,
                                               releaseDate: nil))
        return (sync, clock)
    }

    @Test("a quiet poll pass is due no sync, reads no Keychain, and writes nothing")
    func test_quietPassSyncsNothing() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "quiet-background") }) { fixture in
        let edge = LogEdge()
        let keychain = CountingKeychain()
        let (sync, clock) = await tv(edge, fixture: fixture, secure: keychain)
        #expect(sync.reconciliationDue(playing: false), "before any sync, one is due")
        await sync.sync()
        // The first push started the library; its pull found no log yet, so one more sync reads it to the head.
        #expect(sync.leftWork)
        await sync.sync()
        #expect(!sync.leftWork)

        let reads = keychain.reads.withLock { $0 }
        // An hour of 25-second passes, each a held read that found nothing.
        for _ in 0..<144 {
            clock.now += .seconds(25)
            if sync.reconciliationDue(playing: true) { Issue.record("a quiet pass under the player asked for a sync") }
        }
        #expect(keychain.reads.withLock { $0 } == reads, "asking costs no Keychain read")
        #expect(!sync.reconciliationDue(playing: true), "under the player, time alone brings nothing due")
        #expect(sync.reconciliationDue(playing: false), "an hour without a sync: the quiet interval is due")

        await sync.sync()
        clock.now += LibraryLogSync.quietInterval - .seconds(1)
        #expect(!sync.reconciliationDue(playing: false))
        clock.now += .seconds(1)
        #expect(sync.reconciliationDue(playing: false))
        }
    }

    @Test("a sync that couldn't finish leaves the next pass due, under the player too")
    func test_leftWorkIsDue() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "quiet-background") }) { fixture in
        let edge = LogEdge()
        let (sync, _) = await tv(edge, fixture: fixture, secure: InMemorySecureStore())
        await sync.sync()
        await sync.sync()   // the first started the library; this one reads it to the head
        #expect(!sync.reconciliationDue(playing: true))
        edge.unreachable = true
        await sync.sync()
        #expect(sync.leftWork)
        #expect(sync.reconciliationDue(playing: true), "a failed pull is retried on the next pass")
        edge.unreachable = false
        await sync.sync()
        #expect(!sync.reconciliationDue(playing: true))
        }
    }

    /// Waits until the sync has asked the settings `count` times; notifications are delivered in order, so every
    /// write made before the one that reaches it has been looked at by then.
    private func settingsChecks(_ sync: LibraryLogSync, reach count: Int) async {
        for _ in 0..<1000 where sync.settingsChecks < count { await Task.yield() }
    }

    @Test("a write to a key no setting is read from reads no settings; a synced preference does")
    func test_unrelatedWritesReadNoSettings() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "quiet-background") }) { fixture in
        let defaults = UserDefaults(suiteName: "quiet-prefs-\(UUID())")!
        let settings = CountingSettings()
        let keychain = CountingKeychain()
        let (sync, _) = await tv(LogEdge(), fixture: fixture, secure: keychain, settings: settings,
                                 notificationDefaults: defaults)
        // The first write sets the baseline, and is checked in full.
        defaults.set(true, forKey: "den.hideAnime")
        await settingsChecks(sync, reach: 1)
        #expect(sync.settingsChecks == 1)

        for n in 0..<50 {   // the crash heartbeat, an episode mark, a cache note…
            defaults.set(n, forKey: "den.someCache.\(n % 3)")
            defaults.set(Data([UInt8(n)]), forKey: "den.episodeProgress.v3")
        }
        defaults.set(false, forKey: "den.hideAnime")
        await settingsChecks(sync, reach: 2)
        #expect(sync.settingsChecks == 2, "a hundred unrelated writes asked nothing; the preference asked once")
        }
    }

    @Test("a synced key written through the secret store reads the settings; another secret does not")
    func test_secretWrites() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "quiet-background") }) { fixture in
        let store = CachingSecureStore(wrapping: InMemorySecureStore())
        let (sync, _) = await tv(LogEdge(), fixture: fixture, secure: store, settings: CountingSettings(),
                                 notificationDefaults: UserDefaults(suiteName: "quiet-secret-\(UUID())")!)
        let before = sync.settingsChecks
        store.set("not synced", for: .companionInboxKey)
        store.set("omdb-key", for: .omdbAPIKey)
        await settingsChecks(sync, reach: before + 1)
        #expect(sync.settingsChecks == before + 1)
        }
    }

    @Test("every TMDB request's member header derives the library's keys once per key value")
    func test_libraryKeysDerivedOnce() {
        let first = Data(repeating: 1, count: 32).base64EncodedString()
        let second = Data(repeating: 2, count: 32).base64EncodedString()
        let keys = LibraryWire.Keys.derived(fromBase64: first)
        #expect(keys?.id == LibraryWire.Keys.derived(fromBase64: first)?.id)
        #expect(keys?.member == LibraryWire.Keys(libraryKey: .init(data: Data(repeating: 1, count: 32))).member)
        #expect(LibraryWire.Keys.derived(fromBase64: second)?.id != keys?.id, "a reset key derives its own")
        #expect(LibraryWire.Keys.derived(fromBase64: "short") == nil)
    }
}
