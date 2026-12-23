import AVFoundation
import DenKit
import DenLibraryClient
import Nuke
import Observation
import SwiftUI

/// One process-wide admission window for Home poster work. Nuke still coalesces identical URL requests, while a
/// shared prefetcher prevents every rail from independently admitting eight more decodes during one scroll frame.
struct MobilePosterAdmissionWindow {
    private(set) var activeCount = 0

    mutating func replace(with count: Int) {
        activeCount = count
    }

    mutating func clear() { activeCount = 0 }
}

struct MobilePosterAdmissionPool<Request> {
    private struct Entry { let request: Request; let id: String }
    private var entriesByOwner: [UUID: [Entry]] = [:]
    private var ownerOrder: [UUID] = []

    @discardableResult
    mutating func replace(owner: UUID, requests: [Request], ids: [String]) -> Bool {
        let entries = zip(requests, ids).map { Entry(request: $0, id: $1) }
        // Cell `onAppear`/visibility callbacks arrive in batches. Re-submitting an identical window must not
        // move this rail ahead of every other visible rail: doing so changed the process-wide admitted set and
        // cancelled useful URLSession work even though this rail had not moved at all.
        if entriesByOwner[owner]?.map(\.id) == entries.map(\.id) { return false }
        entriesByOwner[owner] = entries
        if !ownerOrder.contains(owner) { ownerOrder.append(owner) }
        return true
    }

    mutating func remove(owner: UUID) {
        entriesByOwner[owner] = nil
        ownerOrder.removeAll { $0 == owner }
    }

    mutating func clear() {
        entriesByOwner = [:]
        ownerOrder = []
    }

    func admitted(limit: Int) -> (requests: [Request], ids: [String]) {
        var seen = Set<String>()
        var requests: [Request] = []
        var ids: [String] = []
        for owner in ownerOrder.reversed() {
            for entry in entriesByOwner[owner] ?? [] where seen.insert(entry.id).inserted {
                requests.append(entry.request)
                ids.append(entry.id)
                if requests.count == limit { return (requests, ids) }
            }
        }
        return (requests, ids)
    }
}

enum MobilePosterHydrationWindow {
    static func target(visible: Set<Int>, itemCount: Int) -> Set<Int> {
        guard !visible.isEmpty, itemCount > 0 else { return [] }
        let live = Set(visible.filter { (0..<itemCount).contains($0) }.sorted().suffix(16))
        var admitted = live
        // Preserve every genuinely visible card, then favor the most recently reached (highest) viewport when
        // SwiftUI transiently reports disjoint old/new indices during a jump. Never create a min...max explosion.
        for index in live.sorted(by: >) {
            for candidate in max(0, index - 2)..<min(itemCount, index + 7) where admitted.count < 16 {
                admitted.insert(candidate)
            }
        }
        return admitted
    }
}

@MainActor
final class MobilePosterAdmissionCoordinator<Request> {
    private var active: [String: Request] = [:]
    private let start: ([Request]) -> Void
    private let cancel: ([Request]) -> Void

    init(start: @escaping ([Request]) -> Void, cancel: @escaping ([Request]) -> Void) {
        self.start = start
        self.cancel = cancel
    }

    @discardableResult
    func admit(_ requests: [Request], ids: [String]) -> Bool {
        let next = Dictionary(zip(ids, requests), uniquingKeysWith: { first, _ in first })
        let removed = active.keys.filter { next[$0] == nil }.compactMap { active[$0] }
        let added = next.keys.filter { active[$0] == nil }.compactMap { next[$0] }
        guard !removed.isEmpty || !added.isEmpty else { return false }
        if !removed.isEmpty { cancel(removed) }
        active = next
        if !added.isEmpty { start(added) }
        return true
    }

    func stop() {
        let requests = Array(active.values)
        active = [:]
        if !requests.isEmpty { cancel(requests) }
    }
}

@MainActor
enum MobileHomePosterAdmission {
    // Match tvOS: warm protocol-cached response bytes near the viewport. Decoding into memory here competes with
    // visible cards, and a prefetched unmounted card may be evicted before it is ever shown.
    static let prefetcher = ImagePrefetcher(destination: .diskCache, maxConcurrentRequestCount: 4)
    static var window = MobilePosterAdmissionWindow()
    static let deferredReconciliation = MobileDeferredAction()
    static let coordinator = MobilePosterAdmissionCoordinator<ImageRequest>(
        start: { prefetcher.startPrefetching(with: $0) },
        cancel: { prefetcher.stopPrefetching(with: $0) }
    )
    static var pool = MobilePosterAdmissionPool<ImageRequest>()

    static func admit(_ requests: [ImageRequest], owner: UUID) {
        let ids = requests.map { request in
            (request.imageId ?? request.urlRequest?.url?.absoluteString ?? "")
                + "|" + request.processors.map { $0.identifier }.joined(separator: ",")
        }
        guard pool.replace(owner: owner, requests: requests, ids: ids) else { return }
        scheduleReconciliation()
    }

    static func remove(owner: UUID) {
        pool.remove(owner: owner)
        scheduleReconciliation()
    }

    /// Visibility callbacks for several cards and rails land in the same display frame. Reconciling each callback
    /// immediately caused hundreds of almost-identical prefetch windows, cancelling requests that the next
    /// callback re-admitted. Fold the frame's callbacks into one stable process-wide window.
    private static func scheduleReconciliation() {
        deferredReconciliation.schedule(after: .milliseconds(20), reconcile)
    }

    private static func reconcile() {
        // New rails enter at the end of the stable owner order; identical visibility callbacks never jump an old
        // rail ahead and evict another visible rail's useful requests.
        let admitted = pool.admitted(limit: 24)
        guard !admitted.requests.isEmpty else {
            coordinator.stop()
            window.clear()
            return
        }
        let span = Perf.begin("home: poster admission")
        guard coordinator.admit(admitted.requests, ids: admitted.ids) else {
            Perf.discard(span)
            return
        }
        window.replace(with: admitted.requests.count)
        Perf.end(span, "\(admitted.requests.count) response(s)")
    }

    static func stop() {
        deferredReconciliation.cancel()
        pool.clear()
        window.clear()
        coordinator.stop()
    }
}
