import Foundation
import Synchronization

/// Whether a requested source rebuild actually ran. This is deliberately separate from `AddonAnswer`, which
/// describes source coverage inside the returned list: a complete old list can still come from a refused rebuild.
public enum StreamRefreshAdmission: Sendable, Equatable {
    case notRequested
    case admitted
    case limited
}

/// The plain-URL cache fill offered after an admitted fresh answer. It carries no address or install capability
/// outside DenKit; an authority owner decides whether it may start and cancels it on replacement.
public struct AddonStreamCacheWarm: Sendable {
    fileprivate let operations: [@Sendable () async -> Void]

    init(operation: @escaping @Sendable () async -> Void) { operations = [operation] }
    init(_ warms: [AddonStreamCacheWarm]) { operations = warms.flatMap(\.operations) }

    fileprivate func run() async {
        await withTaskGroup(of: Void.self) { group in
            for operation in operations {
                group.addTask {
                    guard !Task.isCancelled else { return }
                    await operation()
                }
            }
        }
    }
}

/// Owns at most one bounded cache warm for one exact profile/capability scope. A late old-scope result cannot start
/// after `activate(_:)`, and cancellation tears down its child HTTP requests rather than leaving detached work.
public final class AddonStreamCacheWarmOwner: @unchecked Sendable {
    private struct State {
        var scope: String
        var generation = UUID()
        var task: Task<Void, Never>?
    }

    private let state: Mutex<State>

    public init(scope: String) { state = Mutex(State(scope: scope, task: nil)) }

    public func activate(_ scope: String) {
        let retired = state.withLock { state -> Task<Void, Never>? in
            guard state.scope != scope else { return nil }
            state.scope = scope
            state.generation = UUID()
            defer { state.task = nil }
            return state.task
        }
        retired?.cancel()
    }

    public func start(_ warm: AddonStreamCacheWarm?, scope: String) {
        guard let warm else { return }
        let generation = UUID()
        let replaced = state.withLock { state -> Task<Void, Never>? in
            guard state.scope == scope else { return nil }
            state.generation = generation
            defer { state.task = nil }
            return state.task
        }
        replaced?.cancel()
        guard state.withLock({ $0.scope == scope && $0.generation == generation }) else { return }
        let (registration, registered) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task(priority: .utility) { [weak self] in
            var registrations = registration.makeAsyncIterator()
            guard await registrations.next() == true, !Task.isCancelled,
                  self?.ownsWarm(scope: scope, generation: generation) == true else { return }
            await warm.run()
        }
        let rejected = state.withLock { state -> Bool in
            guard state.scope == scope, state.generation == generation else { return true }
            state.task = task
            return false
        }
        registered.yield(!rejected)
        registered.finish()
        if rejected { task.cancel() }
    }

    public func cancel() {
        let task = state.withLock { state -> Task<Void, Never>? in
            state.generation = UUID()
            defer { state.task = nil }
            return state.task
        }
        task?.cancel()
    }

    private func ownsWarm(scope: String, generation: UUID) -> Bool {
        state.withLock {
            $0.scope == scope && $0.generation == generation && $0.task != nil
        }
    }

    deinit { state.withLock { $0.task }?.cancel() }
}

/// An addon's stream answer plus its own account of its health.
public struct AddonStreamsResult: Sendable {
    public let streams: [AddonStream]
    /// The raw `X-Den-Degraded` header token, evaluated neutrally by den-core's `source_outcome`.
    public let degradedReason: String?
    /// Which addon this came from, so a message can name it rather than saying "your plugins".
    public let address: String
    /// The addon's account of the list (`den`); nil from an addon that doesn't send one.
    public let answer: AddonAnswer?
    /// Whether this response came from an admitted rebuild. Independent of `answer` and its source coverage.
    public let refreshAdmission: StreamRefreshAdmission
    /// Offered only after an admitted rebuild; the caller must place it under an authority owner.
    public let cacheWarm: AddonStreamCacheWarm?
    public let unavailabilityReason: StreamUnavailabilityReason?
    /// Non-nil only when the caller validated this exact configured producer as combined Hearth.
    let hearthManifestURL: URL?

    public init(streams: [AddonStream], address: String, answer: AddonAnswer? = nil,
                refreshAdmission: StreamRefreshAdmission = .notRequested,
                cacheWarm: AddonStreamCacheWarm? = nil, degradedReason: String? = nil,
                unavailabilityReason: StreamUnavailabilityReason? = nil,
                hearthManifestURL: URL? = nil) {
        self.streams = streams
        self.degradedReason = degradedReason
        self.address = address
        self.answer = answer
        self.refreshAdmission = refreshAdmission
        self.cacheWarm = cacheWarm
        self.unavailabilityReason = unavailabilityReason
        self.hearthManifestURL = hearthManifestURL
    }
}
