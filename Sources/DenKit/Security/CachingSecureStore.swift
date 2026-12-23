import Foundation
import Synchronization

/// A `SecureStore` that remembers what it read, so a secret asked for on every request (the TMDB key, the library
/// key behind every den-edge member header) costs one Keychain read, not one per request.
///
/// Every write through this store — a set, a delete, an insert, a replace, `removeAll` — drops what it remembered for
/// that key before it returns, so a key reset or a new API key takes effect on the very next read. What another device
/// changes through iCloud Keychain never passes through here: a remembered value is therefore read again once it is
/// `lifetime` old — in the background (`revalidate`), while the read that found it old is answered with it. A Keychain
/// read takes ~15 ms on an Apple TV, and the readers are the main thread's: the inbox poll, every TMDB request's
/// member header. Only the first read of a key waits for the Keychain. A failed read is never remembered.
///
/// Values stay in memory only and are never logged.
public final class CachingSecureStore: SecureStore, @unchecked Sendable {
    public var coordinationNamespace: String { inner.coordinationNamespace }
    /// Posted after every write through a caching store, with the key in `userInfo["key"]` (a `SecretKey`).
    public static let didChange = Notification.Name("CachingSecureStore.didChange")

    private struct Remembered {
        var read: SecureRead
        var at: Date
    }

    private struct State {
        var remembered: [SecretKey: Remembered] = [:]
        /// Bumped by every write to a key, so a read that raced a write never stores what it read before it.
        var generation: [SecretKey: UInt64] = [:]
        /// Keys whose old value is being read again in the background: one such read per key at a time.
        var revalidating: Set<SecretKey> = []
    }

    private let inner: any SecureStore
    private let lifetime: TimeInterval
    private let time: any TimeSource
    private let revalidate: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let state = Mutex(State())

    /// `revalidate` runs the background re-read of an old value; tests pass one that runs it in place.
    public init(wrapping inner: any SecureStore, lifetime: TimeInterval = 60,
                time: any TimeSource = SystemTimeSource(),
                revalidate: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = {
                    DispatchQueue.global(qos: .utility).async(execute: $0)
                }) {
        self.inner = inner
        self.lifetime = lifetime
        self.time = time
        self.revalidate = revalidate
    }

    public func string(for key: SecretKey) -> String? {
        guard case .value(let value) = read(key) else { return nil }
        return value
    }

    public func read(_ key: SecretKey) -> SecureRead {
        let now = time.now
        var generation: UInt64 = 0
        let (cached, stale) = state.withLock { state -> (SecureRead?, Bool) in
            generation = state.generation[key, default: 0]
            let entry = state.remembered[key]
            let age = entry.map { now.timeIntervalSince($0.at) }
            let fresh = age.map { $0 >= 0 && $0 < lifetime } ?? false
            // Old: answered as remembered, and read again in the background unless that is under way.
            return (entry?.read, entry != nil && !fresh && state.revalidating.insert(key).inserted)
        }
        if let cached {
            if stale { revalidate { [self, generation] in reread(key, generation: generation) } }
            return cached
        }
        return reread(key, generation: generation)
    }

    /// Read `key` from the Keychain and remember it, unless a write to it landed meanwhile.
    @discardableResult
    private func reread(_ key: SecretKey, generation: UInt64) -> SecureRead {
        let read = inner.read(key)
        state.withLock { state in
            state.revalidating.remove(key)
            guard read != .failed, state.generation[key, default: 0] == generation else { return }
            state.remembered[key] = Remembered(read: read, at: time.now)
        }
        return read
    }

    @discardableResult
    public func set(_ value: String?, for key: SecretKey) -> Bool {
        writing(key) { inner.set(value, for: key) }
    }

    public func insertIfMissing(_ value: String, for key: SecretKey) -> SecureInsert {
        writing(key) { inner.insertIfMissing(value, for: key) }
    }

    public func replace(_ value: String, replacing expected: String, for key: SecretKey) -> SecureReplace {
        writing(key) { inner.replace(value, replacing: expected, for: key) }
    }

    public func remove(replacing expected: String, for key: SecretKey) -> SecureRemove {
        writing(key) { inner.remove(replacing: expected, for: key) }
    }

    public func removeAll() {
        let keys = SecretKey.allCases
        keys.forEach(forget)
        inner.removeAll()
        keys.forEach(forget)
        for key in keys { announce(key) }
    }

    /// Forgotten before the write, so no read made while it runs is remembered, and again after it, so none that
    /// finished between the two outlives it either.
    private func writing<Result>(_ key: SecretKey, _ write: () -> Result) -> Result {
        forget(key)
        let result = write()
        forget(key)
        announce(key)
        return result
    }

    private func forget(_ key: SecretKey) {
        state.withLock { state in
            state.remembered[key] = nil
            state.generation[key, default: 0] &+= 1
        }
    }

    private func announce(_ key: SecretKey) {
        NotificationCenter.default.post(name: Self.didChange, object: self, userInfo: ["key": key])
    }
}
