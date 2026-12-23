import SwiftUI
import UIKit

final class EdgeRetainingFlowLayout: UICollectionViewFlowLayout {
    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        let horizontal = scrollDirection == .horizontal
        let margin = (horizontal ? itemSize.width : itemSize.height) + minimumLineSpacing
        let expanded = rect.insetBy(dx: horizontal ? -margin : 0, dy: horizontal ? 0 : -margin)
        return super.layoutAttributesForElements(in: expanded)
    }
}

/// A focusable cell that hosts SwiftUI content and exposes its focus to the card via `CardFocus`.
final class FocusMemoryCell: UICollectionViewCell {
    let focus = CardFocus()
    private var hosting: UIHostingController<AnyView>?
    /// Whether this cell hosts the real card rather than the empty off-screen placeholder. The hydration
    /// pass reconciles against THIS — what the cell actually shows — instead of its own bookkeeping of what
    /// it believes it hosted, so a cell built as a placeholder can never be left blank by a set that says
    /// it should already be real.
    private(set) var hostsRealContent = false

    func host(_ view: AnyView, parent: UIViewController, isReal: Bool) {
        hostsRealContent = isReal
        if !isReal {
            // A placeholder is genuinely hostless. Keeping a hosting controller whose root was merely clear still
            // made UIKit walk it during tab transitions and retained the card's SwiftUI graph off screen.
            guard let hosting else { return }
            hosting.willMove(toParent: nil)
            hosting.view.removeFromSuperview()
            hosting.removeFromParent()
            self.hosting = nil
            return
        }
        if let hosting {
            hosting.rootView = view
            return
        }
        // An empty placeholder needs no hosting controller: the bare cell already draws nothing. Each controller is
        // a child of the row's, so a long grid of placeholders paid UIKit's appearance and window-move work for
        // every one of them on each tab switch in and out.
        let host = UIHostingController(rootView: view)
        host.view.backgroundColor = .clear
        host.view.clipsToBounds = false
        // Sized by frame, not constraints: the cell's size is fixed by the layout, and pinning the hosting view
        // with Auto Layout made the engine ask it for its intrinsic content size — a full SwiftUI sizing pass of
        // the card, per cell, on the frame that builds a screen.
        host.view.frame = contentView.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(host.view)
        parent.addChild(host)
        host.didMove(toParent: parent)
        hosting = host
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        let focused = isFocused
        coordinator.addCoordinatedAnimations({ [weak self] in self?.focus.isFocused = focused })
    }
}
