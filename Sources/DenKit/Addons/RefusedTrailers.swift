import Foundation

/// Trailer URLs whose player item failed this session, so a player handed the same candidate list again (a
/// remembered trailer answer, a billboard slide coming round) skips straight to the ones that may play instead of
/// asking a refused one first every time.
///
/// Keyed by the exact URL: Reel's media capabilities are minted per answer, so a fresh answer names a refused
/// video under a new URL, and Reel itself orders that video last once it has refused it. A failure that was only a
/// network blip is therefore forgotten as soon as the trailer is resolved again. Memory only.
public final class RefusedTrailers: @unchecked Sendable {
    public static let shared = RefusedTrailers()

    private let lock = NSLock()
    private var refused: Set<URL> = []
    /// A session browses a few hundred titles at most; past this the set is cleared rather than grown.
    private static let limit = 512

    public init() {}

    /// Remember that `url` failed to play.
    public func record(_ url: URL) {
        lock.withLock {
            if refused.count >= Self.limit { refused.removeAll() }
            refused.insert(url)
        }
    }

    /// `candidates` without the ones that already failed, in order.
    public func playable(_ candidates: [URL]) -> [URL] {
        lock.withLock { candidates.filter { !refused.contains($0) } }
    }
}
