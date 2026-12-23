import Foundation

/// Run `transform` over `items` concurrently, returning the non-nil results **in input order**.
///
/// Task groups complete out of order, so every caller that fans out per-item work and needs the results
/// back in order had to hand-roll the same "tag by index → collect → re-sort by index" dance (it appeared
/// ~6×). Dropping that re-sort silently scrambles rows, so it's a bug magnet — this makes the ordering
/// structural. A `nil` result drops that item (the common "skip empties/failures" case).
///
/// `maxConcurrent` bounds how many transforms run at once — a request per item to one server — and the next starts
/// as soon as one finishes.
public func orderedConcurrentMap<T: Sendable, R: Sendable>(
    _ items: [T], maxConcurrent: Int = .max, _ transform: @Sendable @escaping (T) async -> R?
) async -> [R] {
    await withTaskGroup(of: (Int, R?).self) { group in
        var pending = items.enumerated().makeIterator()
        func startNext() {
            guard let (index, item) = pending.next() else { return }
            group.addTask { (index, await transform(item)) }
        }
        for _ in 0..<min(max(1, maxConcurrent), items.count) { startNext() }
        var buffer = [R?](repeating: nil, count: items.count)
        for await (index, result) in group {
            buffer[index] = result
            startNext()
        }
        return buffer.compactMap { $0 }
    }
}
