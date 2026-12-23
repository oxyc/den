@preconcurrency import AVFoundation
import Foundation

/// Two-phase final teardown shared by iOS and tvOS Aether hosts. The owner must first pause and disconnect its
/// progress stream on MainActor. This queue then performs AVFoundation's potentially blocking nil-item barrier
/// on one utility queue before returning to MainActor for engine-owned bookkeeping.
public final class AVPlayerRetirementQueue: @unchecked Sendable {
    public static let shared = AVPlayerRetirementQueue()
    private let queue: DispatchQueue
    private let delay: TimeInterval
    private let lock = NSLock()
    private var pending = Set<UUID>()

    public init(delay: TimeInterval = 0.45,
                queue: DispatchQueue = DispatchQueue(
                    label: "fi.oxy.den.avplayer-retirement", qos: .utility
                )) {
        self.delay = max(0, delay)
        self.queue = queue
    }

    public func retire(id: UUID, player: AVPlayer?,
                       finalize: @escaping @MainActor @Sendable () -> Void) {
        retire(id: id, detach: { player?.replaceCurrentItem(with: nil) }, finalize: finalize)
    }

    public func retire(id: UUID, detach: @escaping @Sendable () -> Void,
                       finalize: @escaping @MainActor @Sendable () -> Void) {
        let admitted = lock.withLock { pending.insert(id).inserted }
        guard admitted else { return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            dispatchPrecondition(condition: .notOnQueue(.main))
            detach()
            Task { @MainActor [weak self] in
                finalize()
                guard let self else { return }
                self.lock.withLock { _ = self.pending.remove(id) }
            }
        }
    }

    public func isPending(_ id: UUID) -> Bool {
        lock.withLock { pending.contains(id) }
    }
}
