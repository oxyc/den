import Foundation

/// The pace of a foreground poll over a den-edge read that may be held until something changes — the library's
/// `/changes?wait=` and the inbox's `POST /inbox/drain?wait=` (den-spec library-v2 §2, inbox-v1 §3).
///
/// A held answer is followed by the next poll at once, so a change made on another device arrives within moments.
/// An answer that came back early and empty was not held — den-edge predates `wait`, or a cap on held requests was
/// reached — and is followed by the poll's old cadence instead, so the loop never spins. A failed request is never
/// a held answer, however long it took: it waits a whole `interval`.
public struct HeldPoll: Sendable {
    /// What one poll found. Each poll says which it was; elapsed time only tells a held `quiet` from an early one.
    public enum Outcome: Sendable, Equatable {
        /// Something arrived: the next poll follows `spacing` after this one was asked.
        case changed
        /// An empty answer to a request that asked to be held: held when it took at least `heldAfter` (the next poll
        /// follows at once), early otherwise (the old cadence).
        case quiet
        /// An empty answer known not to have been held, however long it took — nothing was asked (no log or link, a
        /// paused queue), the library is missing or moved, or the read asked for no hold. The old cadence.
        case unheld
        /// The request failed: unreachable, timed out, refused or unreadable. A whole `interval` from its end.
        case failed
        /// The task was cancelled or its owner replaced: the loop ends, and nothing follows the poll.
        case cancelled
    }

    /// Seconds a poll asks den-edge to hold it (its maximum).
    public static let wait = 25
    /// The request timeout a held poll needs: the hold plus room for the answer.
    public static let timeout: TimeInterval = TimeInterval(wait + 10)

    /// The cadence when nothing is held: what the poll was before it could be.
    public let interval: Duration
    /// The least time between two polls after a change, so a change that keeps answering at once (a sync that
    /// could not run, a message that keeps arriving) costs a request a second, not a busy loop.
    public let spacing: Duration
    /// An empty answer that took at least this long was held.
    public let heldAfter: Duration

    public init(interval: Duration, spacing: Duration = .seconds(1), heldAfter: Duration = .seconds(HeldPoll.wait / 2)) {
        self.interval = interval
        self.spacing = spacing
        self.heldAfter = heldAfter
    }

    /// How long to wait before the next poll, after one that ended in `outcome` and took `elapsed`.
    public func delay(after outcome: Outcome, took elapsed: Duration) -> Duration {
        switch outcome {
        case .changed: max(.zero, spacing - elapsed)
        case .quiet where elapsed >= heldAfter: .zero
        case .quiet, .unheld: max(.zero, interval - elapsed)
        case .failed, .cancelled: interval
        }
    }

    /// Poll until the task is cancelled or a poll answers `.cancelled`. `poll` is one held read, which says what it
    /// found; `then` is what follows it, given that answer. Only the read is timed: a slow `then` must not pass for a
    /// held answer. Runs on the caller's actor, so the closures may touch its state.
    public func run(isolation: isolated (any Actor)? = #isolation,
                    time: any TimeSource = SystemTimeSource(),
                    sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                    poll: () async -> Outcome, then: (Outcome) async -> Void = { _ in }) async {
        while !Task.isCancelled {
            let started = time.now
            let outcome = await poll()
            let pause = delay(after: outcome, took: .seconds(time.now.timeIntervalSince(started)))
            guard outcome != .cancelled, !Task.isCancelled else { return }
            await then(outcome)
            guard pause > .zero else { continue }
            do { try await sleep(pause) } catch { return }
        }
    }

    /// Several held reads as one poll — a household's log and its profile's. The first change answers at once and
    /// cancels the others, which are drained before this returns. Otherwise every read is let finish, each bounded by
    /// its own request timeout, so one log's early or failed answer never cuts another's healthy hold short; the
    /// answer is then the least healthy of them: cancelled, else failed, else a quiet answer that may have been
    /// held, else unheld.
    public static func together(_ reads: [@Sendable () async -> Outcome]) async -> Outcome {
        await withTaskGroup(of: Outcome.self) { group in
            for read in reads { group.addTask(operation: read) }
            var answers: [Outcome] = []
            while let answer = await group.next() {
                guard answer != .changed else {
                    group.cancelAll()
                    while await group.next() != nil {}
                    return .changed
                }
                answers.append(answer)
            }
            if Task.isCancelled { return .cancelled }
            return [Outcome.cancelled, .failed, .quiet].first(where: answers.contains) ?? .unheld
        }
    }
}
