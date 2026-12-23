/// A small FIFO used by renderers that must spread expensive view construction across display frames.
///
/// The queue is UI-framework independent so tvOS, iPhone and iPad can use the same pacing semantics. Enqueuing an
/// element twice only moves no work; callers may freely reconcile visibility on every scroll tick.
public struct FramePacedQueue<Element: Hashable & Sendable>: Sendable {
    public static var defaultBudget: Int { 2 }

    private var queued: [Element] = []
    private var membership: Set<Element> = []

    public init() {}

    public var isEmpty: Bool { queued.isEmpty }
    public var count: Int { queued.count }

    public mutating func enqueue(_ element: Element) {
        guard membership.insert(element).inserted else { return }
        queued.append(element)
    }

    public mutating func enqueue<S: Sequence>(contentsOf elements: S) where S.Element == Element {
        for element in elements { enqueue(element) }
    }

    public mutating func remove(_ element: Element) {
        guard membership.remove(element) != nil else { return }
        queued.removeAll { $0 == element }
    }

    public mutating func removeAll(keepingCapacity: Bool = false) {
        queued.removeAll(keepingCapacity: keepingCapacity)
        membership.removeAll(keepingCapacity: keepingCapacity)
    }

    /// The next frame's work, in insertion order. A non-positive budget intentionally performs no work.
    public mutating func dequeue(budget: Int = Self.defaultBudget) -> [Element] {
        guard budget > 0, !queued.isEmpty else { return [] }
        let count = Swift.min(budget, queued.count)
        let result = Array(queued.prefix(count))
        queued.removeFirst(count)
        for element in result { membership.remove(element) }
        return result
    }

    /// Remove one item. Display-clock adapters use this to enforce a time budget instead of guessing how many
    /// views fit in a frame; keeping the primitive here gives every Apple surface the same FIFO semantics.
    public mutating func dequeueOne() -> Element? {
        guard let element = queued.first else { return nil }
        queued.removeFirst()
        membership.remove(element)
        return element
    }
}
