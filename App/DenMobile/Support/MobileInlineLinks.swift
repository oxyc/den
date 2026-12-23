import SwiftUI

struct MobileInlineLink: Identifiable, Hashable {
    let id: String
    let label: String
}

/// Inline text that remains visually identical to metadata copy while giving each value its own touch target.
/// Values wrap naturally instead of becoming a row of button-shaped chips.
struct MobileInlineLinks: View {
    let values: [MobileInlineLink]
    let accessibilityPrefix: String
    let action: (MobileInlineLink) -> Void

    var body: some View {
        MobileInlineFlowLayout(horizontalSpacing: 0, verticalSpacing: 4) {
            ForEach(Array(values.enumerated()), id: \.element.id) { index, value in
                Button { action(value) } label: {
                    Text(value.label + (index == values.indices.last ? "" : "  •  "))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("\(accessibilityPrefix)_\(value.id)")
                // The separator is visual punctuation, not part of the control's name. Keep the real button in
                // the accessibility tree so activating a genre follows the same route as tapping it.
                .accessibilityLabel(value.label)
            }
        }
    }
}

struct MobileInlineFlowLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) -> CGSize {
        layout(proposal: proposal, subviews: subviews).size
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        let result = layout(proposal: ProposedViewSize(width: bounds.width, height: bounds.height), subviews: subviews)
        for (index, point) in result.points.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                anchor: .topLeading, proposal: .unspecified
            )
        }
    }

    private func layout(proposal: ProposedViewSize, subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        let width = proposal.width ?? .infinity
        var points: [CGPoint] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + verticalSpacing
                lineHeight = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + horizontalSpacing
            usedWidth = max(usedWidth, min(x, width))
            lineHeight = max(lineHeight, size.height)
        }
        return (CGSize(width: width.isFinite ? width : usedWidth, height: y + lineHeight), points)
    }
}
