import DenKit
import Nuke
import SwiftUI
import UIKit

/// The UIKit half of `FocusMemoryRow`: the layout, the hosting cell, and the controller that
/// remembers which item last held focus. Split from the representable purely for file size.
final class FocusMemoryRowController<Item: Hashable & Sendable, Content: View>: UIViewController,
                                                                                 UICollectionViewDelegate,
                                                                                 UICollectionViewDataSourcePrefetching {
    private let itemWidth: CGFloat
    let itemHeight: CGFloat
    let spacing: CGFloat
    private let sideInset: CGFloat
    private let axis: Axis
    private let fillsHeight: Bool
    private let topInset: CGFloat
    private var accessibilityID: (Item) -> String
    private var onSelect: (Item) -> Void
    var onReachEnd: (() -> Void)?
    /// What VoiceOver speaks for a cell. Set by the representable (a property, not an init arg, to stay
    /// under the parameter-count limit). nil = unlabelled, which is only right for artwork with no text
    /// to speak — every content surface should pass one.
    var cellAccessibilityLabel: ((Item) -> String)?
    /// Set by the representable each update — reports vertical contentOffset so the host can collapse a
    /// scroll-away header from this grid's own scroll.
    var onScroll: ((CGFloat) -> Void)?
    /// Set by the representable; maps an item to its poster URL for off-screen prefetching.
    var prefetchURL: ((Item) -> URL?)?
    /// Set by the representable; called (debounced) when focus rests on an item, to warm what opening it needs.
    /// It runs at utility priority and is cancelled when focus moves on, within the row or out of it.
    var onFocusItem: ((Item) async -> Void)?
    /// Set by the representable; when true (content-sized grids only) off-screen cells host an empty box.
    var unloadOffscreen = false
    /// Set by the representable; the long-press menu for an item (nil = none).
    var menu: ((Item) -> UIMenu?)?
    /// Set by the representable; called when Left is pressed on a card in the first column, so the host can
    /// send focus where the focus engine can't find it on its own — tvOS moves focus only to something that
    /// overlaps vertically, and a rail that scrolled away with the page overlaps nothing.
    var onLeadingEscape: (() -> Void)?
    /// Current caller-supplied facet/category identity. Applied alongside the next item update.
    var contentIdentity: String?
    /// Items currently hosting the real card (on/near screen). Everything else hosts an empty box.
    var hydratedItems: Set<Item> = []
    /// Real cards waiting to be upgraded from their hostless cells. DenKit owns ordering/deduplication; this
    /// adapter only supplies the display clock and UIKit content.
    var hydrationQueue = FramePacedQueue<Item>()
    var scrollObservation: NSKeyValueObservation?
    weak var enclosingScroll: UIScrollView?
    /// Last offset a hydration pass ran at — throttles the KVO (which fires many times a second, inline with
    /// the scroll) to once per half-row of movement.
    var lastHydrationOffset = -CGFloat.greatestFiniteMagnitude
    // The visible card has a resize processor in its memory-cache key. Prefetch only the HTTP response bytes:
    // decoding an unprocessed variant here wastes CPU/memory and cannot satisfy that visible request.
    private let prefetcher = ImagePrefetcher(destination: .diskCache)
    var content: (Item, Bool) -> Content

    var collectionView: UICollectionView!
    var dataSource: UICollectionViewDiffableDataSource<Int, Item>!
    /// The items last applied to the data source. Mirrors what a `snapshot()` would report, without the O(n)
    /// copy — `update` runs on every parent re-render, so that copy was pure waste.
    private var applied = FocusMemoryItems<Item>()
    /// What tells two items apart, so a repeat shows once (`FocusMemoryItems.key`). Set by the representable when
    /// the controller is made, before any items are applied.
    var itemKey: (Item) -> AnyHashable {
        get { applied.key }
        set { applied.key = newValue }
    }
    /// Identity last applied with the items. Unlike item comparison, this distinguishes a deliberate filter
    /// switch from a page append whose first item is unchanged.
    private var appliedContentIdentity: String?
    private var appliedFocusRestorationRequest: Int?
    /// Remembered across a navigation pop so focus returns to the exact card, not the first.
    var lastFocusedIndexPath: IndexPath?
    /// A Select from this row is stronger restoration evidence than whichever row tvOS briefly focuses
    /// while popping the destination. Without this latch, that transient focus overwrites the shared row
    /// coordinator before `viewDidAppear`, and a lower grid incorrectly yields to the first shelf above it.
    private var restoresSelectionOnNextAppearance = false
    /// Debounce for `onFocusItem` — cancelled and rescheduled as focus moves, so only a card the
    /// user actually rests on fires the prefetch (not every cell scrolled past).
    private var focusPrefetchTask: Task<Void, Never>?

    init(itemWidth: CGFloat, itemHeight: CGFloat, spacing: CGFloat, sideInset: CGFloat, axis: Axis,
         fillsHeight: Bool, topInset: CGFloat, accessibilityID: @escaping (Item) -> String,
         onSelect: @escaping (Item) -> Void,
         onReachEnd: (() -> Void)?, content: @escaping (Item, Bool) -> Content) {
        self.itemWidth = itemWidth
        self.itemHeight = itemHeight
        self.spacing = spacing
        self.sideInset = sideInset
        self.axis = axis
        self.fillsHeight = fillsHeight
        self.topInset = topInset
        self.accessibilityID = accessibilityID
        self.onSelect = onSelect
        self.onReachEnd = onReachEnd
        self.content = content
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // Pull the approaching off-screen posters into Nuke's cache so those cells appear already-loaded.
    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        let urls = indexPaths.compactMap { dataSource.itemIdentifier(for: $0).flatMap { prefetchURL?($0) } }
        if !urls.isEmpty { prefetcher.startPrefetching(with: urls) }
    }
    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        let urls = indexPaths.compactMap { dataSource.itemIdentifier(for: $0).flatMap { prefetchURL?($0) } }
        if !urls.isEmpty { prefetcher.stopPrefetching(with: urls) }
    }

    /// Whether an index path still addresses a live item. The remembered focus index can outlive its
    /// item — a shorter refresh, an Explore category switch, a trimmed page — and scrolling to or
    /// focusing an out-of-range path throws NSInternalInconsistencyException. Every consumer of the
    /// remembered index gates on this so a stale index degrades to "no restore" instead of a crash.
    private func isLive(_ indexPath: IndexPath) -> Bool {
        guard dataSource != nil, indexPath.section == 0 else { return false }
        // `numberOfItems(inSection:)` is O(1); `snapshot()` copies the whole item structure, and this is
        // consulted by the focus engine every time focus enters the row.
        return indexPath.item >= 0 && indexPath.item < collectionView.numberOfItems(inSection: 0)
    }

    /// The remembered focus target, but only if it still points at a live item.
    private var validFocusTarget: IndexPath? {
        guard let target = lastFocusedIndexPath, isLive(target) else { return nil }
        return target
    }

    /// The focus system this row belongs to, or nil while its view is off screen: asked about something with no
    /// window, UIKit falls back to the screen's, which tvOS 27 refuses with an exception (a scheduled restore
    /// can outlive a tab switch).
    private var focusSystem: UIFocusSystem? {
        view.window.flatMap { UIFocusSystem.focusSystem(for: $0) }
    }

    /// Whether a text field currently holds focus — the Search tab's search bar. Focus memory must stand
    /// down there: this grid is rebuilt whenever the query's results change, and stealing focus back to a
    /// poster mid-edit takes the field (and any dictation running in it) with it.
    private var textInputHasFocus: Bool {
        guard let focused = focusSystem?.focusedItem else { return false }
        var candidate = (focused as? UIView) ?? (focused as? UIViewController)?.view
        while let current = candidate {
            if current is UITextInput || current is UISearchBar { return true }
            candidate = current.superview
        }
        return false
    }

    // When this row reappears (e.g. a detail/person page popped), re-assert focus on the card
    // we left — SwiftUI's NavigationStack otherwise drops focus on the first card.
    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        if let pending = RowFocusCoordinator.shared.pendingTarget { return [pending] }
        if let indexPath = validFocusTarget {
            // If the remembered card is off-screen (focus was scrolled past the first screen), its cell
            // isn't laid out yet, so cellForItem returns nil and focus would fall to the first card. Scroll
            // it into view FIRST so the cell exists, then hand focus to it.
            if collectionView?.cellForItem(at: indexPath) == nil {
                let position: UICollectionView.ScrollPosition = axis == .vertical
                    ? .centeredVertically : .centeredHorizontally
                collectionView?.scrollToItem(at: indexPath, at: position, animated: false)
                collectionView?.layoutIfNeeded()
            }
            if let cell = collectionView?.cellForItem(at: indexPath) { return [cell] }
        }
        return super.preferredFocusEnvironments
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // SwiftUI's hosting controllers default focus-restoration off; re-enable it up the chain
        // (helps where this row is the screen's restoration target, e.g. Home).
        var ancestor: UIViewController? = parent
        while let current = ancestor {
            current.restoresFocusAfterTransition = true
            ancestor = current.parent
        }
        setupHydrationObserver()   // DIY unload: track the enclosing scroll so off-screen cells go empty
        if unloadOffscreen {
            lastHydrationOffset = -.greatestFiniteMagnitude
            updateHydration()
        } else {
            for indexPath in collectionView.indexPathsForVisibleItems.sorted() {
                if let item = dataSource.itemIdentifier(for: indexPath) { requestHydration(of: item) }
            }
        }
        // Capture the target now — SwiftUI focuses the first card just after this, which would
        // otherwise overwrite it via didUpdateFocus. Re-assert on the next runloop, once focus
        // is back inside this collection so setNeedsFocusUpdate takes effect.
        // Only the row that was focused LAST across the whole screen re-asserts — otherwise every visible
        // row fights for focus on a pop and the topmost one wins (focus lands on the wrong row).
        // …and never out of a text field the user is typing into. A rebuilt grid appearing under the Search
        // tab's field would otherwise pull focus off it; on tvOS that cancels an in-progress dictation.
        let ownsRestore = restoresSelectionOnNextAppearance
            || RowFocusCoordinator.shared.lastFocusedRow === self
        guard let target = validFocusTarget, ownsRestore,
              !textInputHasFocus else { return }
        restoreRememberedFocus(target)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopHydrationClock()
        hydrationQueue.removeAll(keepingCapacity: true)
        // Hidden tabs retain their collection layout and focus memory, but no SwiftUI card trees or image tasks.
        for cell in collectionView.visibleCells.compactMap({ $0 as? FocusMemoryCell }) where cell.hostsRealContent {
            cell.host(AnyView(Color.clear), parent: self, isReal: false)
        }
    }

    /// A screen-level path transition handles pops where SwiftUI does not repeat `viewDidAppear`.
    func updateFocusRestorationRequest(_ restoration: (request: Int, target: Item)?) {
        guard let restoration, appliedFocusRestorationRequest != restoration.request,
              let item = applied.items.firstIndex(of: restoration.target) else { return }
        appliedFocusRestorationRequest = restoration.request
        let target = IndexPath(item: item, section: 0)
        lastFocusedIndexPath = target
        restoreRememberedFocus(target, attemptsRemaining: 5)
    }

    private func restoreRememberedFocus(_ target: IndexPath, attemptsRemaining: Int = 1,
                                        generation: Int? = nil) {
        let delay = attemptsRemaining > 1 ? 0.15 : 0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            // The list can shrink before this runloop; never scroll to an out-of-range path.
            guard let self, self.isLive(target) else { return }
            let position: UICollectionView.ScrollPosition = self.axis == .vertical
                ? .centeredVertically : .centeredHorizontally
            self.collectionView.scrollToItem(at: target, at: position, animated: false)
            self.collectionView.layoutIfNeeded()
            self.lastFocusedIndexPath = target
            guard let cell = self.collectionView.cellForItem(at: target) else { return }
            if let outer = self.enclosingScroll ?? self.findEnclosingScroll() {
                outer.scrollRectToVisible(cell.convert(cell.bounds, to: outer), animated: false)
                outer.layoutIfNeeded()
            }
            guard let focusSystem = self.focusSystem else { return }   // off screen since it was scheduled
            let coordinator = RowFocusCoordinator.shared
            let activeGeneration = generation ?? coordinator.beginRestoration(to: cell)
            guard coordinator.restorationGeneration == activeGeneration else { return }
            coordinator.pendingTarget = cell
            // UIKit accepts a programmatic request only from an environment containing current focus. Ask
            // the active row (often Continue Watching after a pop); its preferred target redirects here.
            let active = (coordinator.lastFocusedRow as? UIViewController)
                .flatMap { $0.viewIfLoaded?.window != nil ? $0 : nil }
            focusSystem.requestFocusUpdate(to: active ?? self)
            focusSystem.updateFocusIfNeeded()
            if !cell.isFocused, attemptsRemaining > 1 {
                self.restoreRememberedFocus(target, attemptsRemaining: attemptsRemaining - 1,
                                            generation: activeGeneration)
            }   // the target stays pending, landed or not: `RowFocusCoordinator.hold`
            if cell.isFocused { self.restoresSelectionOnNextAppearance = false }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        let layout = EdgeRetainingFlowLayout()
        layout.itemSize = CGSize(width: itemWidth, height: itemHeight)
        layout.minimumLineSpacing = spacing
        if axis == .vertical {
            // Wrapping grid: the flow layout fits as many columns as the width allows.
            layout.scrollDirection = .vertical
            layout.minimumInteritemSpacing = spacing
            // A clipped self-scrolling grid needs extra top room so the first row's focus lift +
            // shadow isn't cut at the clip edge.
            layout.sectionInset = UIEdgeInsets(top: topInset, left: sideInset,
                                               bottom: fillsHeight ? 0 : 40, right: sideInset)
        } else {
            layout.scrollDirection = .horizontal
            layout.sectionInset = UIEdgeInsets(top: 0, left: sideInset, bottom: 0, right: sideInset)
        }

        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.showsVerticalScrollIndicator = false
        // A content-sized vertical grid is inside a SwiftUI ScrollView, which owns the scroll;
        // disabling its own scroll avoids a nested-scroll fight (focus still drives the outer one).
        // A `fillsHeight` grid owns its scroll (so it recycles) — for long/infinite lists.
        collectionView.isScrollEnabled = axis == .horizontal || fillsHeight
        // A self-scrolling grid must clip: its cells scroll under the pinned header/tabs above it,
        // so they mustn't bleed over them. A content-sized row doesn't clip, so the focus lift can
        // overflow (its outer SwiftUI ScrollView does the clipping).
        collectionView.clipsToBounds = fillsHeight
        // Fill 100% of the viewport (no overscan/safe-area margin) so the grid is edge-to-edge once the
        // chrome scrolls away; the caller (Explore) ignores the safe area + reserves chrome room via topInset.
        if fillsHeight { collectionView.contentInsetAdjustmentBehavior = .never }
        collectionView.remembersLastFocusedIndexPath = true  // the whole point: focus memory
        collectionView.delegate = self
        collectionView.prefetchDataSource = self             // pull off-screen posters into cache (UX)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        let registration = UICollectionView.CellRegistration<FocusMemoryCell, Item> { [weak self] cell, indexPath, item in
            guard let self else { return }
            cell.accessibilityIdentifier = self.accessibilityID(item)
            cell.isAccessibilityElement = true
            // The cell is the accessibility LEAF (that's what `isAccessibilityElement` means), so nothing
            // the hosted SwiftUI card declares about itself is reachable — a card's own
            // `.accessibilityLabel` is silently dropped on this path. The spoken description has to be set
            // here or VoiceOver announces the raw identifier.
            cell.accessibilityLabel = self.cellAccessibilityLabel?(item)
            // DIY unload: a cell built off screen hosts an empty, correctly-sized box (no image load, no card `.task`),
            // so building a screen pays only for the cards seen; `updateHydration` re-hosts cells as they scroll.
            // Diffable application builds cheap, correctly-sized cells only. Real cards are upgraded on the display
            // clock, on-screen first, so a new screen cannot construct an arbitrary number in one frame.
            cell.host(AnyView(Color.clear), parent: self, isReal: false)
            let wanted = !self.unloadOffscreen || self.hydratedItems.contains(item) || self.isOnScreen(indexPath)
            if wanted { self.requestHydration(of: item) }
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { cv, indexPath, item in
            cv.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: item)
        }
    }

    /// `listGeneration`: while it stays the same the items only grow at the end, so a page appended costs its own
    /// items (`FocusMemoryItems`).
    func update(items rawItems: [Item], listGeneration: Int? = nil, accessibilityID: @escaping (Item) -> String,
                onSelect: @escaping (Item) -> Void, onReachEnd: (() -> Void)?,
                content: @escaping (Item, Bool) -> Content) {
        self.accessibilityID = accessibilityID
        self.onSelect = onSelect
        self.onReachEnd = onReachEnd
        self.content = content
        let previousIdentity = appliedContentIdentity
        // Unchanged items skip everything; the cells' content logic is identical, so not reconfiguring them is right.
        let previousItems: [Item]
        switch applied.update(rawItems, generation: listGeneration, sameIdentity: previousIdentity == contentIdentity) {
        case .unchanged: return
        case .appended:
            dataSource.apply(applied.snapshot, animatingDifferences: false)
            return refreshHydration()
        case .replaced(let previous): previousItems = previous
        }
        let items = applied.items
        appliedContentIdentity = self.contentIdentity
        // A brand-new content set (different first item) → start at the top, not wherever the previous
        // list was scrolled (e.g. switching Explore category to a shorter one). A pagination append keeps
        // the same first item, so the scroll position + focus memory are preserved.
        let isFreshSet = FocusMemoryContentChange.isFresh(previousItems: previousItems, items: items,
                                                          previousIdentity: previousIdentity,
                                                          identity: self.contentIdentity)
        if isFreshSet {
            hydratedItems = []
            hydrationQueue.removeAll(keepingCapacity: true)
        }
        dataSource.apply(applied.snapshot, animatingDifferences: false)
        if isFreshSet {
            collectionView.setContentOffset(.zero, animated: false)
            // Fresh content: the remembered index addressed the old, differently-ordered items — forget
            // it so focus restores to the first card (and can't scroll to a now-out-of-range path).
            lastFocusedIndexPath = nil
        } else if let target = lastFocusedIndexPath, !isLive(target) {
            // Same list, but it shrank under the remembered index (a trimmed refresh) → clamp to the last
            // live item so restore can't throw; nil when it emptied entirely.
            lastFocusedIndexPath = items.isEmpty ? nil : IndexPath(item: items.count - 1, section: 0)
        }
        refreshHydration()
    }

    /// Re-decide visibility after the layout settles (a fresh set, or a paged append that landed cells in the
    /// viewport) so newly-shown cells host the real card without waiting for the next scroll tick. The half-row
    /// throttle bounds SCROLL ticks, not content changes: the offset doesn't move when the items change, so leaving
    /// it armed skips this pass and any item that wasn't already hydrated keeps the empty box it was built with.
    /// That emptied Search — its second (fused) batch keeps the same first item while splicing new titles in beneath
    /// it, so the grid showed one card over blank cells.
    private func refreshHydration() {
        lastHydrationOffset = -.greatestFiniteMagnitude
        if unloadOffscreen { DispatchQueue.main.async { [weak self] in self?.updateHydration() } }
    }

    var itemsShown: [Item] { dataSource.snapshot().itemIdentifiers }   // what the grid shows; O(n), for tests

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        RowFocusCoordinator.shared.cancelRestoration()
        if let onLeadingEscape, presses.contains(where: { $0.type == .leftArrow }),
           let focused = validFocusTarget, isInFirstColumn(focused) {
            onLeadingEscape()
        }
        super.pressesBegan(presses, with: event)
    }

    private func isInFirstColumn(_ indexPath: IndexPath) -> Bool {
        guard let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return false }
        let leading = (collectionView.collectionViewLayout as? UICollectionViewFlowLayout)?.sectionInset.left ?? 0
        return frame.minX <= leading + 1
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let item = dataSource.itemIdentifier(for: indexPath) else { return }
        restoresSelectionOnNextAppearance = true
        onSelect(item)
    }

    func collectionView(_ collectionView: UICollectionView,
                        contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        // A Siri Remote has no touch point in the collection. On tvOS the modern multi-item delegate can
        // therefore ask with an empty array; the focused item is still the unambiguous menu target.
        guard let menu, let indexPath = indexPaths.first ?? validFocusTarget,
              let item = dataSource.itemIdentifier(for: indexPath),
              let built = menu(item) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in built }
    }

    /// Report vertical scroll so the host can collapse a scroll-away header (Explore search bar) — the grid
    /// keeps recycling, so infinite scroll + the focus fix are untouched.
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        onScroll?(max(0, scrollView.contentOffset.y))
    }

    deinit {
        scrollObservation?.invalidate()
        MainActor.assumeIsolated { CardHydrationClock.shared.cancel(self) }
    }

    // Pagination: when the tail cells come into view, ask the host for the next page (infinite
    // scroll). The host throttles re-entrant calls, so firing for each near-end cell is fine.
    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        // A content-sized grid realizes EVERY cell up front, so willDisplay fires for the tail immediately and
        // would page straight to the cap on load (runaway). When unloading off-screen cells we paginate from
        // the real viewport in `updateHydration`; a recycling grid keeps this (only genuine tail cells display).
        guard let onReachEnd, !unloadOffscreen else { return }
        // Was `dataSource.snapshot().numberOfItems` — an O(n) snapshot copy for EVERY cell scrolled into view,
        // so a long paged row got progressively more expensive to scroll.
        let count = collectionView.numberOfItems(inSection: 0)
        if indexPath.item >= count - 8 { onReachEnd() }
    }

    func collectionView(_ collectionView: UICollectionView,
                        didUpdateFocusIn context: UICollectionViewFocusUpdateContext,
                        with coordinator: UIFocusAnimationCoordinator) {
        RowFocusCoordinator.shared.hold(after: context, enteringRow: context.nextFocusedIndexPath == nil ? nil : self)
        focusPrefetchTask?.cancel()   // focus moved: the card it left is no longer being rested on
        guard let next = context.nextFocusedIndexPath else { return }
        lastFocusedIndexPath = next
        RowFocusCoordinator.shared.lastFocusedRow = self   // this row is now the screen's active one
        // Warm the rested-on card (debounced ~0.4s), so scrolling past a row doesn't fire per cell — only a
        // card the user pauses on. Below UI priority: it is speculative and must never contend with focus/scroll.
        guard let onFocusItem, let item = dataSource.itemIdentifier(for: next) else { return }
        focusPrefetchTask = Task(priority: .utility) { @MainActor in
            do { try await Task.sleep(for: FocusRest.debounce) } catch { return }
            await onFocusItem(item)
        }
    }

    // Consulted when focus restores after a navigation pop — return to the card we left (if it's still there).
    func indexPathForPreferredFocusedView(in collectionView: UICollectionView) -> IndexPath? {
        validFocusTarget
    }
}
