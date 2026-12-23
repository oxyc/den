import Foundation
import Synchronization

/// Synchronous waiter ownership lets a cancellation handler decide immediately whether it is the last consumer.
/// Actor-hop cancellation races can otherwise let the shared operation publish before the refcount is updated.
final class NewEpisodeFlightOwnership: Sendable {
    private let waiters = Mutex(1)

    func retain() { waiters.withLock { $0 += 1 } }
    var count: Int { waiters.withLock { $0 } }

    /// Returns true only when this cancellation released the final waiter.
    func abandon() -> Bool {
        waiters.withLock {
            guard $0 > 0 else { return false }
            $0 -= 1
            return $0 == 0
        }
    }
}

/// Coalesces every platform trigger around the complete production pass (Atlas, progress, source search and
/// publication), not only around the persisted monitor mutation. A replacement authority cancels the old pass;
/// callers must still fence their own UI publication because transports may ignore cooperative cancellation.
public actor NewEpisodeTriggerCoordinator {
    private struct Flight {
        let id: UUID
        let authority: String
        let task: Task<[NewEpisode], Never>
        let ownership: NewEpisodeFlightOwnership
    }

    private var flight: Flight?

    public init() {}

    public func run(authority: String,
                    operation: @escaping @Sendable () async -> [NewEpisode]) async -> [NewEpisode] {
        if let active = flight, active.authority == authority, !active.task.isCancelled {
            active.ownership.retain()
            return await wait(for: active)
        }
        if let replaced = flight {
            replaced.task.cancel()
        }
        let id = UUID()
        let task = Task { await operation() }
        let active = Flight(id: id, authority: authority, task: task, ownership: NewEpisodeFlightOwnership())
        flight = active
        return await wait(for: active)
    }

    public func cancel() { flight?.task.cancel() }

    private func wait(for active: Flight) async -> [NewEpisode] {
        await withTaskCancellationHandler(operation: {
            let answer = await active.task.value
            finish(active.id)
            return Task.isCancelled || active.task.isCancelled ? [] : answer
        }, onCancel: {
            if active.ownership.abandon() { active.task.cancel() }
        })
    }

    private func finish(_ id: UUID) {
        if flight?.id == id { flight = nil }
    }
}
