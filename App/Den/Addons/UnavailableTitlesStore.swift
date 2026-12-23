import DenKit
import Foundation
import Observation

/// Remembers movies confirmed to have **no stream**, so discovery hides them on the next
/// load instead of just fading them. Each record carries a timestamp; after 24h it's
/// stale → the title reappears and gets re-checked. Persisted (id → epoch seconds) so the
/// filter is synchronous at list-build time (the hashed availability disk cache can't be
/// enumerated by id).
@MainActor
@Observable
final class UnavailableTitlesStore {
    private let defaults: UserDefaults
    private static let key = "den.unavailableTitles"
    private static let ttl: TimeInterval = 86_400   // 24h recheck

    private var records: [String: Double]
    /// Cheap identity for screen-filter memoization. Only a semantic availability change advances it.
    private(set) var revision = 0
    /// The write a burst of marks shares: a row of posters checked together is one write of the store, not one each.
    @ObservationIgnored private var pendingWrite: Task<Void, Never>?
    private static let writeDelay = Duration.seconds(2)

    init(defaults: UserDefaults = .standard, now: Date = Date()) {
        self.defaults = defaults
        // Read defensively — UserDefaults returns NSNumber, so an `as? [String: Double]`
        // whole-dictionary cast can fail; map each value instead.
        let stored = (defaults.dictionary(forKey: Self.key) ?? [:]).compactMapValues { $0 as? Double }
        records = Self.live(stored, at: now)
        if records.count != stored.count { write() }
    }

    var isEmpty: Bool { records.isEmpty }

    /// (Re)anchor the 24h window — used on a fresh check.
    func markUnavailable(_ id: MediaIdentifier, now: Date = Date()) {
        records = Self.live(records, at: now)
        records[Self.key(id)] = now.timeIntervalSince1970
        revision &+= 1
        persist()
    }

    /// Record only if absent (keeps the existing window) — used when availability came
    /// from the cache, so a title cached unavailable before this store existed still hides.
    func markIfMissing(_ id: MediaIdentifier, now: Date = Date()) {
        let key = Self.key(id)
        guard records[key] == nil else { return }
        records = Self.live(records, at: now)
        records[key] = now.timeIntervalSince1970
        revision &+= 1
        persist()
    }

    func clear(_ id: MediaIdentifier) {
        if records.removeValue(forKey: Self.key(id)) != nil { revision &+= 1; persist() }
    }

    func clearAll() {
        pendingWrite?.cancel()
        pendingWrite = nil
        records.removeAll()
        revision &+= 1
        defaults.removeObject(forKey: Self.key)
    }

    /// Write what a pending burst holds now.
    func flush() {
        guard let pendingWrite else { return }
        pendingWrite.cancel()
        write()
    }

    /// True only if recorded **and** still within the 24h window (stale records → false,
    /// so the title shows again and is re-checked).
    func isUnavailable(_ id: MediaIdentifier, now: Date = Date()) -> Bool {
        guard let checkedAt = records[Self.key(id)] else { return false }
        return now.timeIntervalSince1970 - checkedAt <= Self.ttl
    }

    /// The records still within their window: one past it says nothing any more, and kept it only grew the store.
    private static func live(_ records: [String: Double], at now: Date) -> [String: Double] {
        records.filter { now.timeIntervalSince1970 - $0.value <= ttl }
    }

    private func persist() {
        guard pendingWrite == nil else { return }
        pendingWrite = Task { [weak self] in
            try? await Task.sleep(for: Self.writeDelay)
            guard !Task.isCancelled else { return }
            self?.write()
        }
    }

    private func write() {
        pendingWrite = nil
        defaults.set(records, forKey: Self.key)
    }

    private static func key(_ id: MediaIdentifier) -> String { "\(id.mediaType.rawValue)-\(id.id.rawValue)" }
}
