import SwiftUI

/// The vertical, multi-column facet of `FocusMemoryRow` — a wrapping poster grid backed by the
/// **same** `UICollectionView` bridge, so the tvOS focus engine remembers the last-focused card and
/// restores it on a navigation pop (return-to-top), which a SwiftUI `LazyVGrid` cannot (V2-31).
///
/// It deliberately reuses the row's plumbing (diffable data source, focusable cells hosting the
/// SwiftUI card, off-screen prefetch, `onReachEnd` pagination) instead of cloning ~400 lines of it —
/// the only differences are the fixed vertical axis and a grid-shaped call site. The flow layout
/// fits as many columns as the width allows from `itemWidth` + `spacing`.
///
/// Content-sized by default (`fillsHeight == false`): it reports the height of every wrapped row so
/// it sits inside a page `ScrollView` and scrolls together with any header above it. Pass
/// `fillsHeight` for a self-scrolling grid that owns its scroll and recycles cells — for long or
/// infinite lists where building every cell at once would blow memory.
struct FocusMemoryGrid<Item: Hashable & Sendable, Content: View>: View {
    let items: [Item]
    var itemWidth: CGFloat = 200
    var itemHeight: CGFloat
    var spacing: CGFloat = 40
    var sideInset: CGFloat = 40
    /// Owns its own scroll and recycles cells (long / infinite lists) instead of being content-sized
    /// inside an outer `ScrollView`.
    var fillsHeight = false
    /// Content-sized only: off-screen cells host an empty box instead of the real card, so a long grid that
    /// must stay content-sized (to keep a scroll-away header) doesn't pay for every card at once.
    var unloadOffscreen = false
    /// Stable across pagination; change it for an intentional facet switch so focus returns to the first
    /// card even when the old and new lists happen to share that card.
    var contentIdentity: String?
    /// See `FocusMemoryRow.listGeneration`.
    var listGeneration: Int?
    /// Set when a pushed destination pops back to this grid's screen.
    var focusRestorationRequest: (request: Int, target: Item)?
    /// Fired as the last cells come into view — the host loads the next page (infinite scroll).
    var onReachEnd: (() -> Void)?
    /// Maps an item to its poster URL so off-screen images prefetch into Nuke's cache as you scroll.
    var prefetchURL: ((Item) -> URL?)?
    /// Called when Left is pressed on a first-column card — for a host whose left-hand neighbour can scroll
    /// out of vertical reach (see `FocusMemoryRowController.onLeadingEscape`).
    var onLeadingEscape: (() -> Void)?
    /// Long-press menu owned by the collection-view cell. SwiftUI menus inside hosted card content do not
    /// receive the press because the UIKit cell is the focus target.
    var menu: ((Item) -> UIMenu?)?
    let accessibilityID: (Item) -> String
    /// What VoiceOver speaks for a cell — see `FocusMemoryRow`; the cell is the accessibility leaf, so a
    /// label declared inside the card never reaches it.
    var accessibilityLabel: ((Item) -> String)?
    let onSelect: (Item) -> Void
    @ViewBuilder let content: (Item, Bool) -> Content

    func itemMenu(_ make: @escaping (Item) -> UIMenu?) -> Self {
        var grid = self
        grid.menu = make
        return grid
    }

    func resettingFocus(when identity: String) -> Self {
        var grid = self
        grid.contentIdentity = identity
        return grid
    }

    func growing(as generation: Int) -> Self {
        var grid = self
        grid.listGeneration = generation
        return grid
    }

    func restoringFocus(on target: Item?, when request: Int?) -> Self {
        var grid = self
        grid.focusRestorationRequest = request.flatMap { request in
            target.map { (request: request, target: $0) }
        }
        return grid
    }

    var body: some View {
        var row = FocusMemoryRow(items: items, itemWidth: itemWidth, itemHeight: itemHeight, spacing: spacing,
                                 sideInset: sideInset, axis: .vertical, fillsHeight: fillsHeight,
                                 unloadOffscreen: unloadOffscreen,
                                 onReachEnd: onReachEnd, prefetchURL: prefetchURL,
                                 accessibilityID: accessibilityID, onSelect: onSelect, content: content)
        row.accessibilityLabel = accessibilityLabel
        row.onLeadingEscape = onLeadingEscape
        row.menu = menu
        row.contentIdentity = contentIdentity
        row.listGeneration = listGeneration
        row.focusRestorationRequest = focusRestorationRequest
        return row
    }
}
