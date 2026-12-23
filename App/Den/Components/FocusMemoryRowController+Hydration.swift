import DenKit
import SwiftUI
import UIKit

/// One display clock and one construction budget for the whole screen. A clock per row lets every visible shelf
/// spend the full allowance in the same frame; thirteen rows then turn a nominal 7 ms budget into a long frame.
@MainActor
final class CardHydrationClock {
    static let shared = CardHydrationClock()
    static let frameBudget: CFTimeInterval = 0.007

    private var jobs: [ObjectIdentifier: () -> Bool] = [:]
    private var order: [ObjectIdentifier] = []
    private var cursor = 0
    private var displayLink: CADisplayLink?

    func schedule(_ owner: AnyObject, work: @escaping () -> Bool) {
        let id = ObjectIdentifier(owner)
        if jobs[id] == nil { order.append(id) }
        jobs[id] = work
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(runFrame))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func cancel(_ owner: AnyObject) {
        remove(ObjectIdentifier(owner))
        if order.isEmpty { stop() }
    }

    @objc private func runFrame() {
        let deadline = CACurrentMediaTime() + Self.frameBudget
        while !order.isEmpty, CACurrentMediaTime() < deadline {
            if cursor >= order.count { cursor = 0 }
            let id = order[cursor]
            guard let job = jobs[id] else { remove(id); continue }
            if job() {
                cursor = (cursor + 1) % order.count
            } else {
                remove(id)
            }
        }
        if order.isEmpty { stop() }
    }

    private func remove(_ id: ObjectIdentifier) {
        jobs[id] = nil
        guard let index = order.firstIndex(of: id) else { return }
        order.remove(at: index)
        if index < cursor { cursor -= 1 }
        if cursor >= order.count { cursor = 0 }
    }

    private func stop() {
        displayLink?.invalidate()
        displayLink = nil
        cursor = 0
    }
}

extension FocusMemoryRowController {
    // MARK: DIY off-screen unloading and frame-paced construction

    func findEnclosingScroll() -> UIScrollView? {
        var candidate: UIView? = view.superview
        while let current = candidate {
            if let scroll = current as? UIScrollView { return scroll }
            candidate = current.superview
        }
        return nil
    }

    /// Observe the outer ScrollView's contentOffset — a content-sized grid doesn't scroll itself, so its own
    /// delegate never fires; this is how it learns which cells are on screen. Runs one hydration pass immediately.
    func setupHydrationObserver() {
        guard unloadOffscreen, scrollObservation == nil, let scroll = findEnclosingScroll() else { return }
        enclosingScroll = scroll
        let hydrate: @MainActor () -> Void = { [weak self] in self?.updateHydration() }
        scrollObservation = scroll.observe(\.contentOffset, options: [.new]) { _, _ in MainActor.assumeIsolated(hydrate) }
        updateHydration()
    }

    /// Reconcile real cards to the viewport plus a warm margin, removing hosts immediately and pacing additions.
    func updateHydration() {
        guard unloadOffscreen, let scroll = enclosingScroll ?? findEnclosingScroll() else { return }
        enclosingScroll = scroll
        let offset = scroll.contentOffset.y
        guard abs(offset - lastHydrationOffset) >= (itemHeight + spacing) / 2 else { return }
        lastHydrationOffset = offset
        let viewport = collectionView.convert(scroll.bounds, from: scroll)
        let expanded = viewport.insetBy(dx: 0, dy: -(itemHeight + spacing) * 2)
        let attrs = collectionView.collectionViewLayout.layoutAttributesForElements(in: expanded) ?? []
        let count = collectionView.numberOfItems(inSection: 0)
        if let onReachEnd, FocusMemoryPaging.reachedEnd(nearViewport: attrs.map(\.indexPath.item), count: count) {
            onReachEnd()
        }
        var nowHydrated = Set(attrs.compactMap { dataSource.itemIdentifier(for: $0.indexPath) })
        if let target = lastFocusedIndexPath, let item = dataSource.itemIdentifier(for: target) {
            nowHydrated.insert(item)
        }
        let left = hydratedItems.subtracting(nowHydrated)
        hydratedItems = nowHydrated
        for item in left {
            hydrationQueue.remove(item)
            cell(for: item)?.host(AnyView(Color.clear), parent: self, isReal: false)
        }
        let ordered = attrs.sorted { $0.frame.minY == $1.frame.minY
            ? $0.frame.minX < $1.frame.minX : $0.frame.minY < $1.frame.minY }
        for item in ordered.compactMap({ dataSource.itemIdentifier(for: $0.indexPath) })
            where nowHydrated.contains(item) {
            requestHydration(of: item)
        }
    }

    func requestHydration(of item: Item) {
        guard cell(for: item)?.hostsRealContent != true else { return }
        hydrationQueue.enqueue(item)
        guard viewIfLoaded?.window != nil else { return }
        CardHydrationClock.shared.schedule(self) { [weak self] in self?.hydrateOneItem() ?? false }
    }

    /// Performs at most one expensive host construction. The screen-wide clock decides whether another row (or
    /// this one) may start another within the same frame.
    func hydrateOneItem() -> Bool {
        guard let item = hydrationQueue.dequeueOne() else { return false }
        if let cell = cell(for: item), !cell.hostsRealContent,
           !unloadOffscreen || hydratedItems.contains(item) {
            cell.host(AnyView(FocusObserving(focus: cell.focus) { focused in self.content(item, focused) }),
                      parent: self, isReal: true)
        }
        return !hydrationQueue.isEmpty
    }

    func stopHydrationClock() {
        CardHydrationClock.shared.cancel(self)
    }

    func isOnScreen(_ indexPath: IndexPath) -> Bool {
        guard let scroll = enclosingScroll ?? findEnclosingScroll() else { return indexPath.item < 18 }
        let viewport = collectionView.convert(scroll.bounds, from: scroll)
        return collectionView.collectionViewLayout.layoutAttributesForItem(at: indexPath)?.frame
            .intersects(viewport) ?? false
    }

    func cell(for item: Item) -> FocusMemoryCell? {
        dataSource.indexPath(for: item).flatMap { collectionView.cellForItem(at: $0) as? FocusMemoryCell }
    }
}
