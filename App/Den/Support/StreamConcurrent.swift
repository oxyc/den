import Foundation

/// Fan `transform` out over `items` concurrently and hand each non-nil result to `onEach` **on the main
/// actor, as it resolves** — the streaming complement to `orderedConcurrentMap`.
///
/// This is the "fast-first" primitive: instead of awaiting a whole batch of rows before painting any,
/// paint the known-fast spine yourself, then stream the rest through this so each appears the moment it's
/// ready. Results arrive in **completion order** (fastest first), not input order.
///
/// **Decision rule (so multi-row loaders stay consistent):** this is the DEFAULT for loading a set of rows
/// — the spine paints, peers stream in (Home core / Browse / Detail all do this). Reach for
/// `orderedConcurrentMap` (await the whole batch) instead ONLY when there's a real tradeoff:
///   • a later row **depends on** an earlier row's result (e.g. Home's "You Might Also Like" dedupes against
///     its "Because you watched" rows — it can't be computed until those finish), or
///   • a **strict order** must hold and can't be a caller-side insert.
/// `onEach` runs on the main actor, so the caller controls placement (append, or insert at a fixed slot).
@MainActor
func streamConcurrent<T: Sendable, R: Sendable>(
    _ items: [T],
    _ transform: @Sendable @escaping (T) async -> R?,
    onEach: @MainActor (R) -> Void
) async {
    await withTaskGroup(of: R?.self) { group in
        for item in items { group.addTask { await transform(item) } }
        for await result in group {
            if let result { onEach(result) }
        }
    }
}
