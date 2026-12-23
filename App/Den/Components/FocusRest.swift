import Foundation

/// How long focus has to stay on a card before the speculative work for it starts, and that work itself.
enum FocusRest {
    /// `FocusMemoryRow` reports a card as rested on (`onFocusItem`) once focus has stayed on it this long.
    static let debounce: Duration = .milliseconds(400)
    /// A trailer is resolved only for a card focus has stayed on this long. Each resolve has den-reel look the
    /// trailer up and start downloading it (~400 ms of server work per title), so it must not run for cards focus
    /// only passes through. On the Apple TV, moving along a row one press at a time lands a new card every
    /// 0.6–0.8 s, which got past the 400 ms debounce and resolved a trailer for every card. One second is longer
    /// than that, and the same rest the episode list waits before asking for an episode's sources.
    static let trailerDwell: Duration = .seconds(1)

    /// Run from `onFocusItem`, so `debounce` after focus landed. The detail prefetch starts at once, and the trailer
    /// prewarm waits for the rest of `trailerDwell`. Both run inside the caller's task, so when the row cancels it
    /// (focus moved on), a trailer whose wait hasn't finished is never asked for. A resolve that has started is left
    /// to finish: the detail page that may open next joins it (`TrailerCache`).
    @MainActor
    static func warm(
        trailer: (@MainActor @Sendable () async -> Void)?,
        detail: @MainActor () async -> Void,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        await withDiscardingTaskGroup { group in
            if let trailer {
                group.addTask {
                    do { try await sleep(trailerDwell - debounce) } catch { return }
                    guard !Task.isCancelled else { return }
                    await trailer()
                }
            }
            await detail()
        }
    }
}
