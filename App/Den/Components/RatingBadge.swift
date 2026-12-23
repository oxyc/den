import SwiftUI

/// A compact rating pill. v1 shows the TMDB vote; **IMDb (OMDb) becomes the primary
/// inline rating in M1-03**.
struct RatingBadge: View {
    let score: Double
    /// Plain inline style for the detail meta row: star + score, no capsule background — inherits the
    /// surrounding meta row's foreground so it stays as legible as the rest of the row. Default is the
    /// solid badge used over posters.
    var plain: Bool = false

    /// Star + number is one fact, not two: without this VoiceOver reads the decorative glyph and the digits
    /// as separate elements ("star", "7.4"). Combining names the fact and drops the glyph (AC3).
    private var spokenLabel: String { "Rated \(String(format: "%.1f", score)) out of 10" }

    var body: some View {
        if score > 0 {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spokenLabel)
        }
    }

    @ViewBuilder
    private var content: some View {
        Group {
            if plain {
                // Tight star↔number gap (Label's default is too wide for inline meta text). The star is
                // gold (the universal rating cue) while the number inherits the row's foreground, and the
                // score is a touch heavier so it reads as the row's focal fact.
                HStack(spacing: 4) {
                    Image(systemName: "star.fill").foregroundStyle(.yellow)
                        .scaleEffect(0.9)   // a touch smaller than the score it sits beside
                    Text(String(format: "%.1f", score)).fontWeight(.semibold)
                }
            } else {
                // Tight star↔number gap (Label's default is too wide for the small capsule).
                HStack(spacing: 3) {
                    Image(systemName: "star.fill")
                    Text(String(format: "%.1f", score))
                }
                .font(.caption2.bold())
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                // Solid dark capsule (not ultraThinMaterial) so the yellow stays legible over
                // a bright/busy poster behind it.
                .background(Color.black.opacity(0.6), in: Capsule())
                .foregroundStyle(.yellow)
            }
        }
    }
}
