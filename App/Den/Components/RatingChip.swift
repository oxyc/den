import DenKit
import SwiftUI

/// A secondary rating in the detail meta row: the source token + its value as plain text, no plate.
/// Only the ★ headline rating carries colour — these stay monochrome (dimmed source label, bright
/// value) so the row reads as one quiet group.
struct RatingChip: View {
    let source: RatingSource
    let value: String

    var body: some View {
        HStack(spacing: 5) {
            Text(source.shortName)
                .font(.caption2.weight(.heavy))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.primary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(source.displayName) \(value)")
    }
}
