import DenKit
import UIKit

/// The items a `FocusMemoryRowController` shows: the list as last passed in, the same with repeats dropped (a
/// diffable snapshot traps on a repeated identifier, which would take the whole app down for one bad row), and the
/// snapshot built from them. Under one `generation` a list that only grew at its end has just its new items checked
/// and added; anything else is rebuilt.
///
/// A repeat is two items with the same `key`, which is the item itself unless the row names a narrower identity: a
/// poster row keys by `MediaIdentifier`, so one title that arrives twice with different fields shows once.
struct FocusMemoryItems<Item: Hashable & Sendable> {
    enum Change: Equatable {
        case unchanged
        case appended
        /// Rebuilt; `previous` is what was shown before.
        case replaced(previous: [Item])
    }

    /// The list as last passed in, before de-duplication: the same array handed back compares equal by identity.
    private(set) var raw: [Item] = []
    private(set) var items: [Item] = []
    private(set) var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
    private var shown: Set<AnyHashable> = []
    private var generation: Int?
    var key: (Item) -> AnyHashable = { AnyHashable($0) }

    /// `generation`, when given, promises that while it stays the same the list only ever grows at its end.
    /// `sameIdentity` is false for a deliberate switch of what the list is (`contentIdentity`).
    mutating func update(_ rawItems: [Item], generation: Int?, sameIdentity: Bool) -> Change {
        if let generation, generation == self.generation, sameIdentity, rawItems.count >= raw.count {
            return append(rawItems)
        }
        self.generation = generation
        // An unchanged list does nothing: a parent re-render from unrelated state must not re-diff (or before that
        // de-duplicate, which hashes every item) a whole grid.
        guard rawItems != raw || !sameIdentity else { return .unchanged }
        raw = rawItems
        var seen = Set<AnyHashable>()
        let previous = items
        items = rawItems.filter { seen.insert(key($0)).inserted }
        Self.reportRepeats(rawItems.count - items.count)
        shown = seen
        snapshot = NSDiffableDataSourceSnapshot()
        snapshot.appendSections([0])
        snapshot.appendItems(items)
        return .replaced(previous: previous)
    }

    private mutating func append(_ rawItems: [Item]) -> Change {
        let start = raw.count
        guard rawItems.count > start else { return .unchanged }
        raw = rawItems
        let tail = rawItems[start...]
        let fresh = tail.filter { shown.insert(key($0)).inserted }
        Self.reportRepeats(tail.count - fresh.count)
        guard !fresh.isEmpty else { return .unchanged }
        items.append(contentsOf: fresh)
        snapshot.appendItems(fresh)
        return .appended
    }

    /// The source that produced the repeats is the real defect, so dropping them is said out loud.
    private static func reportRepeats(_ count: Int) {
        guard count > 0 else { return }
        DenLog.shared.error(.ui, "row: dropped \(count) duplicate item(s) from its list")
    }
}
