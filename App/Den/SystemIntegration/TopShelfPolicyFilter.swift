import DenKit
import Foundation

/// Authorization is bounded by the shelf's 24 items and four concurrent requests. URLs deduplicate titles
/// present in both sections. Evidence comes from the existing policy path, with no decision cache added here.
@MainActor
enum TopShelfPolicyFilter {
    static func permitted(_ items: [TopShelfSnapshot.Item],
                          isCurrent: @escaping @MainActor @Sendable () -> Bool,
                          allows: @escaping @MainActor @Sendable (MediaIdentifier) async -> Bool) async -> [URL: Bool]? {
        var identifiers: [URL: MediaIdentifier] = [:]
        for item in items {
            let parts = item.displayURL.pathComponents
            guard parts.count == 3, let type = MediaType(rawValue: parts[1]), let id = Int(parts[2]) else { continue }
            identifiers[item.displayURL] = MediaIdentifier(id, type)
        }
        return await withTaskGroup(of: (URL, Bool).self) { group in
            var pending = identifiers.makeIterator()
            for _ in 0..<min(4, identifiers.count) {
                if let entry = pending.next() {
                    group.addTask { await checked(entry, isCurrent: isCurrent, allows: allows) }
                }
            }
            var answers: [URL: Bool] = [:]
            while let (url, allowed) = await group.next() {
                guard isCurrent(), !Task.isCancelled else { group.cancelAll(); return nil }
                answers[url] = allowed
                if let entry = pending.next() {
                    group.addTask { await checked(entry, isCurrent: isCurrent, allows: allows) }
                }
            }
            return answers
        }
    }
    private static func checked(_ entry: (key: URL, value: MediaIdentifier),
                                isCurrent: @MainActor @Sendable () -> Bool,
                                allows: @MainActor @Sendable (MediaIdentifier) async -> Bool) async -> (URL, Bool) {
        guard isCurrent(), !Task.isCancelled else { return (entry.key, false) }
        return (entry.key, await allows(entry.value))
    }
}
