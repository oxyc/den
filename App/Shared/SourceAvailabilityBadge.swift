import DenKit
import SwiftUI

/// A source's availability tier (`SourceAvailabilityTier`): a three-bar signal glyph and its word. One view for
/// the Apple TV source rows and the iPhone release picker. Instant is drawn in the accent colour, Unavailable muted,
/// the rest in the row's own colour.
struct SourceAvailabilityBadge: View {
    let tier: SourceAvailabilityTier
    @Environment(\.locale) private var locale
    #if os(tvOS)
    private let barWidth: CGFloat = 6
    private let barStep: CGFloat = 7
    #else
    @ScaledMetric(relativeTo: .caption) private var barWidth: CGFloat = 3
    @ScaledMetric(relativeTo: .caption) private var barStep: CGFloat = 3.5
    #endif

    var body: some View {
        HStack(spacing: barWidth * 1.5) {
            HStack(alignment: .bottom, spacing: barWidth / 2) {
                ForEach(1...3, id: \.self) { bar in
                    RoundedRectangle(cornerRadius: barWidth / 3)
                        .frame(width: barWidth, height: barStep * CGFloat(bar + 1))
                        .opacity(bar <= tier.bars ? 1 : 0.3)
                }
            }
            Text(verbatim: tier.localizedLabel(locale: locale))
        }
        .foregroundStyle(style)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tier.accessibilityLabel(locale: locale))
        .accessibilityIdentifier("source_availability_\(tier.rawValue)")
    }

    private var style: AnyShapeStyle {
        switch tier {
        case .instant: AnyShapeStyle(Color.accentColor)
        case .unavailable: AnyShapeStyle(.secondary)
        case .strong, .fair, .weak: AnyShapeStyle(.primary)
        }
    }
}
