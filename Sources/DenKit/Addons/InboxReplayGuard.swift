import Foundation

/// The ids of sealed inbox messages already applied (den-spec `wire/inbox-v1.md` §3), each kept for the queue's
/// week on den-edge: den-edge handing the same message over twice gets it applied once. An older message fails
/// its age check anyway.
public final class InboxReplayGuard: @unchecked Sendable {
    private let defaults: UserDefaults
    private let lock = NSLock()
    private static let key = "den.inbox.appliedIds"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// True the first time `id` comes, which records it; false for a repeat.
    public func admit(_ id: String, now: Date) -> Bool {
        lock.withLock {
            let cutoff = now.timeIntervalSince1970 - InboxClient.sealWindow
            var applied = (defaults.dictionary(forKey: Self.key) as? [String: Double] ?? [:]).filter { $0.value > cutoff }
            guard applied[id] == nil else { return false }
            applied[id] = now.timeIntervalSince1970
            defaults.set(applied, forKey: Self.key)
            return true
        }
    }
}
