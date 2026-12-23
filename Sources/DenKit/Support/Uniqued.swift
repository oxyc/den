import Foundation

public extension Sequence {
    /// The elements in order, with later duplicates (by `key`) dropped — the
    /// `var seen = Set(); filter { seen.insert(key($0)).inserted }` idiom written once, with the
    /// dedup key made explicit at the call site.
    func uniqued<Key: Hashable>(by key: (Element) -> Key) -> [Element] {
        var seen = Set<Key>()
        return filter { seen.insert(key($0)).inserted }
    }
}

public extension Sequence where Element: Hashable {
    /// The elements in order, with later duplicates dropped.
    func uniqued() -> [Element] { uniqued(by: { $0 }) }
}
