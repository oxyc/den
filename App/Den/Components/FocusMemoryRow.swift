import Nuke
import SwiftUI
import UIKit

/// A vertical `FocusMemoryRow` is content-sized inside a SwiftUI ScrollView (so focus memory works),
/// which means it builds a cell for every item — no recycling. Cap the wall so a 200-credit
/// filmography or a huge result set doesn't instantiate hundreds of `UIHostingController`s + Nuke
/// loads on the A15 (AUD-07). The caller surfaces a "showing the first N" note (no silent cap).
enum VerticalGrid {
    static let cellCap = 80
    static func capped<T>(_ items: [T]) -> [T] { items.count > cellCap ? Array(items.prefix(cellCap)) : items }
}

/// Whether an update is a new set of content, which resets scroll and focus memory.
///
/// A caller that supplies an identity owns that decision: only a changed identity is a switch, so removing the
/// first card (unmarking the newest title of a month) keeps the grid's focus memory like any other removal.
/// Without an identity, a changed first item is the only signal there is. Pagination keeps both.
enum FocusMemoryContentChange {
    static func isFresh<Item: Equatable>(previousItems: [Item], items: [Item],
                                         previousIdentity: String?, identity: String?) -> Bool {
        guard !items.isEmpty else { return false }
        if identity != nil { return previousIdentity != identity }
        return previousIdentity != nil || previousItems.first != items.first
    }
}

/// When a content-sized grid asks for its next page: when a cell within 8 of its end is laid out in or near
/// the viewport. A grid scrolled far off screen has no cells there, and that must not read as "at the end",
/// or a short grid (8 cards or fewer) would ask again on every pass until everything was revealed.
enum FocusMemoryPaging {
    static func reachedEnd(nearViewport items: [Int], count: Int) -> Bool {
        guard let last = items.max() else { return false }
        return last >= count - 8
    }
}

/// Per-cell focus state. The cell flips `isFocused` in `didUpdateFocus`; the hosted SwiftUI
/// card observes it for its lift — so only the focus-dependent parts re-render (the card's
/// `@State`/`.task` survive, no flicker), unlike re-creating the hosting configuration.
@MainActor @Observable final class CardFocus { var isFocused = false }

/// Tracks which row's cell was focused most recently ACROSS all rows on a screen. On a navigation pop
/// every visible row's `viewDidAppear` wants to re-assert its own remembered cell; without this the row
/// highest on screen wins the race (e.g. focus lands on Continue Watching instead of the poster you
/// actually opened). Each row records itself here on focus, and only the globally-last one re-asserts.
@MainActor final class RowFocusCoordinator {
    static let shared = RowFocusCoordinator()
    weak var lastFocusedRow: AnyObject?
    weak var pendingTarget: UIView?
    private(set) var restorationGeneration = 0

    func beginRestoration(to target: UIView) -> Int {
        restorationGeneration &+= 1
        pendingTarget = target
        return restorationGeneration
    }

    func cancelRestoration() {
        restorationGeneration &+= 1
        pendingTarget = nil
    }

    /// A restored card keeps focus against moves the viewer didn't make, so a restore stays pending after it lands
    /// and ends only with the viewer's own move or press (`pressesBegan`). After a pop SwiftUI settles focus on the
    /// screen's first card by itself, on its own schedule: on a loaded TV that came after the restore had landed, and
    /// clearing the target on landing (or after a few timed attempts) let it keep the wrong card. A move with a
    /// heading is the viewer's and ends the restore; one without (a placement) into a row is sent back, through that
    /// row's `preferredFocusEnvironments`, which answer the pending card.
    func hold(after context: UIFocusUpdateContext, enteringRow row: UIViewController?) {
        guard let pending = pendingTarget else { return }
        guard context.focusHeading.isEmpty else { return cancelRestoration() }
        guard let row, context.nextFocusedItem !== pending, pending.window != nil,
              let window = row.viewIfLoaded?.window, let focusSystem = UIFocusSystem.focusSystem(for: window) else { return }
        // After this update: UIKit ignores a focus request made from inside one.
        DispatchQueue.main.async { [weak self, weak row] in
            guard let self, let row, pendingTarget === pending else { return }
            focusSystem.requestFocusUpdate(to: row)
            focusSystem.updateFocusIfNeeded()
        }
    }
}

/// Observes a `CardFocus` and feeds `isFocused` to the card builder.
/// Internal (not `private`): the row controller lives in `FocusMemoryRowController.swift`.
struct FocusObserving<Content: View>: View {
    let focus: CardFocus
    @ViewBuilder let content: (Bool) -> Content
    var body: some View { content(focus.isFocused) }
}

/// A horizontal carousel backed by `UICollectionView` so the tvOS focus engine **remembers the
/// last-focused card** — restoring it on up/down re-entry and after a navigation pop, which a
/// SwiftUI `LazyHStack` cannot do (V2-31; fixes the cast "9th" + return-to-top).
///
/// The **cell** is the focus target (so the engine navigates + remembers index paths and
/// `restoresFocusAfterTransition` works); the hosted card renders its own lift from the cell's
/// focus and `onSelect` runs on cell selection (a `NavigationLink` can't cross into UIKit).
struct FocusMemoryRow<Item: Hashable & Sendable, Content: View>: UIViewControllerRepresentable {
    let items: [Item]
    let itemWidth: CGFloat
    let itemHeight: CGFloat
    var spacing: CGFloat = 28
    var sideInset: CGFloat = 40
    /// `.horizontal` = a single-row carousel; `.vertical` = a wrapping grid (the flow layout
    /// fits as many columns as the width allows). Both keep focus memory (V2-31 / UI-03).
    var axis: Axis = .horizontal
    /// A vertical grid that owns its own scroll (and therefore *recycles* cells) instead of being
    /// content-sized inside an outer ScrollView — for long/infinite lists where building every cell
    /// would blow memory. The header above it (if any) stays pinned; the grid scrolls.
    var fillsHeight = false
    /// DIY unload (content-sized grids only): cells outside the enclosing ScrollView's viewport host an empty
    /// box instead of the real card — so a long grid can keep the scroll-away header (it stays content-sized)
    /// yet only pay for the ~screenful of cards actually on screen. Off by default; Explore's results opt in.
    var unloadOffscreen = false
    /// Stable across pagination and navigation; change it for a deliberate filter/category switch so the
    /// controller starts at the first card even when both result sets share that card.
    var contentIdentity: String?
    /// Set when `items` only ever grows at the end while this stays the same (a paged list): an appended page then
    /// costs its own items, not the whole list's (`FocusMemoryRowController.update`).
    var listGeneration: Int?
    /// Set by a screen when its navigation path returns to the root. The target makes restoration survive
    /// SwiftUI rebuilding this controller while a destination is pushed.
    var focusRestorationRequest: (request: Int, target: Item)?
    /// Fired as the last cells come into view — the host loads the next page (infinite scroll).
    var onReachEnd: (() -> Void)?
    /// Reports the grid's vertical contentOffset on every scroll — lets the host collapse a scroll-away
    /// header from the grid's OWN scroll (Explore search bar) while the grid keeps recycling (infinite +
    /// focus). Set as a property (not an init/update arg) to stay under the parameter-count limit.
    var onScroll: ((CGFloat) -> Void)?
    /// Top content inset reserving room for scroll-away chrome above the grid (Explore's tab bar + search
    /// bar). It scrolls off with the content, so mid-scroll the grid is edge-to-edge. nil = the default.
    var topInset: CGFloat?
    /// Maps an item to its poster URL so the collection view PREFETCHES off-screen images as you scroll
    /// (perceived speed — cells appear already-loaded). nil → no prefetching. A property (not an init arg)
    /// to stay under the parameter-count limit.
    var prefetchURL: ((Item) -> URL?)?
    /// Fired (debounced) when focus RESTS on an item (~0.4s) — the host uses it to warm that title's
    /// details and trailer before the user opens it; cancelled when focus moves on. nil = no prefetch. A
    /// property to stay under the parameter-count limit.
    var onFocusItem: ((Item) async -> Void)?
    let accessibilityID: (Item) -> String
    /// What VoiceOver speaks for a cell. The hosting cell is the accessibility leaf, so a label declared
    /// inside the card never reaches it — pass it here. A property (not an init arg) to stay under the
    /// parameter-count limit.
    var accessibilityLabel: ((Item) -> String)?
    /// The long-press menu for an item; nil (or a nil menu) = no menu. The cell, not the hosted card, is
    /// what holds focus, so a SwiftUI `.contextMenu` inside the card never fires — the menu has to come
    /// from the collection view. Set with `itemMenu(_:)`.
    var menu: ((Item) -> UIMenu?)?
    /// Called when Left is pressed on a first-column card (see `FocusMemoryRowController.onLeadingEscape`).
    var onLeadingEscape: (() -> Void)?
    /// What tells two items apart; nil = the whole item. Set with `identified(by:)`.
    var itemKey: ((Item) -> AnyHashable)?
    let onSelect: (Item) -> Void
    @ViewBuilder let content: (Item, Bool) -> Content

    func itemMenu(_ make: @escaping (Item) -> UIMenu?) -> Self {
        var row = self
        row.menu = make
        return row
    }

    /// Items with the same `key` are one item: the first is shown and later repeats are dropped.
    func identified<Key: Hashable>(by key: @escaping (Item) -> Key) -> Self {
        var row = self
        row.itemKey = { AnyHashable(key($0)) }
        return row
    }

    func resettingFocus(when identity: String) -> Self {
        var row = self
        row.contentIdentity = identity
        return row
    }

    func restoringFocus(on target: Item?, when request: Int?) -> Self {
        var row = self
        row.focusRestorationRequest = request.flatMap { request in
            target.map { (request: request, target: $0) }
        }
        return row
    }

    func makeUIViewController(context: Context) -> FocusMemoryRowController<Item, Content> {
        let controller = FocusMemoryRowController(itemWidth: itemWidth, itemHeight: itemHeight, spacing: spacing,
                                                  sideInset: sideInset, axis: axis, fillsHeight: fillsHeight,
                                                  topInset: topInset ?? (fillsHeight ? 44 : 24),
                                                  accessibilityID: accessibilityID, onSelect: onSelect,
                                                  onReachEnd: onReachEnd, content: content)
        if let itemKey { controller.itemKey = itemKey }
        controller.onScroll = onScroll
        controller.prefetchURL = prefetchURL
        controller.onFocusItem = onFocusItem
        controller.cellAccessibilityLabel = accessibilityLabel
        controller.menu = menu
        controller.onLeadingEscape = onLeadingEscape
        controller.unloadOffscreen = unloadOffscreen
        return controller
    }

    func updateUIViewController(_ controller: FocusMemoryRowController<Item, Content>, context: Context) {
        controller.onScroll = onScroll
        controller.prefetchURL = prefetchURL
        controller.onFocusItem = onFocusItem
        controller.cellAccessibilityLabel = accessibilityLabel
        controller.menu = menu
        controller.onLeadingEscape = onLeadingEscape
        controller.contentIdentity = contentIdentity
        controller.update(items: items, listGeneration: listGeneration, accessibilityID: accessibilityID,
                          onSelect: onSelect,
                          onReachEnd: onReachEnd, content: content)
        controller.updateFocusRestorationRequest(focusRestorationRequest)
    }

    /// A `UICollectionView` has no intrinsic size. A horizontal row gets a concrete height (one
    /// row + lift headroom). A vertical grid sizes to its *content* (rows it will wrap into) so it
    /// sits inside a SwiftUI `ScrollView` that scrolls it together with any header — rather than
    /// fighting siblings for the whole height.
    func sizeThatFits(_ proposal: ProposedViewSize,
                      uiViewController: FocusMemoryRowController<Item, Content>,
                      context: Context) -> CGSize? {
        // SwiftUI probes ideal size with an infinite/unspecified width (e.g. a grid inside a
        // `.frame(maxWidth: .infinity)` column). Fall back to the screen width so the column math
        // below never does `Int(.infinity)`, which traps.
        // `UIScreen.main` is deprecated from tvOS 26: read the screen from the view's own scene instead.
        // Before the view is in a window there is no scene to ask, so fall back to the fixed 1920x1080-point
        // tvOS stage, which is what `UIScreen.main` reported here anyway.
        let stage = uiViewController.view.window?.windowScene?.screen.bounds
            ?? CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let proposedWidth = proposal.width ?? stage.width
        let width = proposedWidth.isFinite ? proposedWidth : stage.width
        switch axis {
        case .horizontal:
            return CGSize(width: width, height: itemHeight + 56)
        case .vertical:
            // A self-scrolling grid takes the full height it's offered (and recycles within it);
            // a content-sized one reports the height of all its wrapped rows.
            if fillsHeight {
                return CGSize(width: width, height: proposal.height ?? stage.height)
            }
            let usable = max(itemWidth, width - sideInset * 2)
            let perRow = max(1, Int((usable + spacing) / (itemWidth + spacing)))
            let rows = max(1, Int(ceil(Double(items.count) / Double(perRow))))
            let height = CGFloat(rows) * itemHeight + CGFloat(rows - 1) * spacing + 24 + 40
            return CGSize(width: width, height: height)
        }
    }
}

/// A flow layout that reports attributes for a rect one item wider than the visible bounds, so the cell
/// just past each edge stays alive instead of being recycled the instant its frame clears the bounds. A
/// horizontal row draws un-clipped, so a card scrolled to ~10% visible keeps its lift/shadow on screen
/// rather than popping out (and re-appearing on the next layout pass). The margin is a single item +
/// spacing — just the immediate neighbours, so recycling still bounds long/infinite lists.
