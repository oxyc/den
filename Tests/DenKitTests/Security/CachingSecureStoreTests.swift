import Foundation
import Synchronization
import Testing
@testable import DenKit

/// The in-memory secret cache in front of the Keychain: one Keychain read for many requests, and a
/// write through it — a key reset, a new API key — seen by the very next read.
@Suite("CachingSecureStore")
struct CachingSecureStoreTests {
    /// A Keychain stand-in that counts its reads and can fail them.
    final class Counting: SecureStore, @unchecked Sendable {
        let values = InMemorySecureStore()
        let reads = Mutex(0)
        let failing = Mutex(false)

        func string(for key: SecretKey) -> String? {
            guard case .value(let value) = read(key) else { return nil }
            return value
        }

        func read(_ key: SecretKey) -> SecureRead {
            reads.withLock { $0 += 1 }
            if failing.withLock({ $0 }) { return .failed }
            return values.read(key)
        }

        @discardableResult
        func set(_ value: String?, for key: SecretKey) -> Bool { values.set(value, for: key) }
        func remove(replacing expected: String, for key: SecretKey) -> SecureRemove {
            values.remove(replacing: expected, for: key)
        }
        func removeAll() { values.removeAll() }
    }

    final class Clock: TimeSource, @unchecked Sendable {
        let date = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        var now: Date { date.withLock { $0 } }
        func advance(_ seconds: TimeInterval) { date.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    @Test("a hundred requests for the TMDB key read the Keychain once")
    func test_manyReadsOneKeychainRead() {
        let keychain = Counting()
        keychain.set("tmdb-key", for: .tmdbAPIKey)
        let store = CachingSecureStore(wrapping: keychain, time: Clock())
        for _ in 0..<100 { #expect(store.string(for: .tmdbAPIKey) == "tmdb-key") }
        #expect(keychain.reads.withLock { $0 } == 1)
    }

    @Test("an absent key is remembered as absent too")
    func test_missingIsRemembered() {
        let keychain = Counting()
        let store = CachingSecureStore(wrapping: keychain, time: Clock())
        for _ in 0..<10 { #expect(store.read(.libraryKey) == .missing) }
        #expect(keychain.reads.withLock { $0 } == 1)
    }

    @Test("a key reset through the store is read at once")
    func test_setInvalidates() {
        let keychain = Counting()
        let store = CachingSecureStore(wrapping: keychain, time: Clock())
        store.set("old", for: .libraryKey)
        #expect(store.read(.libraryKey) == .value("old"))
        store.set("new", for: .libraryKey)
        #expect(store.read(.libraryKey) == .value("new"))
        store.set(nil, for: .libraryKey)
        #expect(store.read(.libraryKey) == .missing)
        #expect(store.insertIfMissing("again", for: .libraryKey) == .inserted)
        #expect(store.read(.libraryKey) == .value("again"))
        #expect(store.remove(replacing: "again", for: .libraryKey) == .removed)
        #expect(store.read(.libraryKey) == .missing)
        store.removeAll()
        #expect(store.read(.libraryKey) == .missing)
    }

    @Test("a write announces which key changed")
    func test_writeAnnounces() async {
        let store = CachingSecureStore(wrapping: Counting(), time: Clock())
        let seen = Mutex<[SecretKey]>([])
        let observer = NotificationCenter.default.addObserver(forName: CachingSecureStore.didChange, object: store,
                                                              queue: nil) { note in
            if let key = note.userInfo?["key"] as? SecretKey { seen.withLock { $0.append(key) } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        store.set("k", for: .omdbAPIKey)
        #expect(seen.withLock { $0 } == [.omdbAPIKey])
    }

    /// Background re-reads, held until the test runs them.
    final class Deferred: @unchecked Sendable {
        let pending = Mutex<[@Sendable () -> Void]>([])
        func schedule(_ work: @escaping @Sendable () -> Void) { pending.withLock { $0.append(work) } }
        func runAll() { for work in pending.withLock({ list in defer { list = [] }; return list }) { work() } }
        var count: Int { pending.withLock { $0.count } }
        var isEmpty: Bool { pending.withLock { $0.isEmpty } }
    }

    @Test("another device's change through iCloud is read in the background once the value is a minute old")
    func test_lifetime() {
        let keychain = Counting()
        let clock = Clock()
        let background = Deferred()
        let store = CachingSecureStore(wrapping: keychain, lifetime: 60, time: clock,
                                       revalidate: { background.schedule($0) })
        keychain.set("mine", for: .libraryKey)
        #expect(store.read(.libraryKey) == .value("mine"))
        keychain.set("theirs", for: .libraryKey)   // written behind the store's back, as iCloud does
        clock.advance(59)
        #expect(store.read(.libraryKey) == .value("mine"))
        #expect(background.isEmpty, "a fresh value is not read again")
        clock.advance(1)
        // The caller is answered at once with what was remembered; the Keychain is read off its thread.
        #expect(store.read(.libraryKey) == .value("mine"))
        #expect(store.read(.libraryKey) == .value("mine"))
        #expect(background.count == 1, "one background read per key at a time")
        #expect(keychain.reads.withLock { $0 } == 1)
        background.runAll()
        #expect(store.read(.libraryKey) == .value("theirs"))
        #expect(keychain.reads.withLock { $0 } == 2)
    }

    @Test("a write while an old value is read again in the background wins over that read")
    func test_writeDuringRevalidation() {
        let keychain = Counting()
        let clock = Clock()
        let background = Deferred()
        let store = CachingSecureStore(wrapping: keychain, lifetime: 60, time: clock,
                                       revalidate: { background.schedule($0) })
        keychain.set("old", for: .libraryKey)
        #expect(store.read(.libraryKey) == .value("old"))
        clock.advance(61)
        #expect(store.read(.libraryKey) == .value("old"))
        store.set("reset", for: .libraryKey)
        #expect(store.read(.libraryKey) == .value("reset"))
        keychain.values.set("stale", for: .libraryKey)   // what the background read will find
        background.runAll()
        #expect(store.read(.libraryKey) == .value("reset"), "the background read began before the write")
    }

    @Test("a background read that fails keeps the value it was meant to refresh, and is tried again")
    func test_failedRevalidationKeepsValue() {
        let keychain = Counting()
        let clock = Clock()
        let background = Deferred()
        let store = CachingSecureStore(wrapping: keychain, lifetime: 60, time: clock,
                                       revalidate: { background.schedule($0) })
        keychain.set("key", for: .tmdbAPIKey)
        #expect(store.read(.tmdbAPIKey) == .value("key"))
        clock.advance(61)
        keychain.failing.withLock { $0 = true }
        #expect(store.read(.tmdbAPIKey) == .value("key"))
        background.runAll()
        #expect(store.read(.tmdbAPIKey) == .value("key"))
        #expect(background.count == 1, "still old, so read again")
    }

    @Test("a failed read is never remembered")
    func test_failureNotRemembered() {
        let keychain = Counting()
        keychain.set("key", for: .tmdbAPIKey)
        keychain.failing.withLock { $0 = true }
        let store = CachingSecureStore(wrapping: keychain, time: Clock())
        #expect(store.read(.tmdbAPIKey) == .failed)
        keychain.failing.withLock { $0 = false }
        #expect(store.read(.tmdbAPIKey) == .value("key"))
    }
}
