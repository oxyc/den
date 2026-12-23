import DenKit
import SwiftUI

/// Best-available stream quality as poster-style badges — resolution (4K / 1080p / 720p / SD) plus
/// Dolby Vision / HDR. Used on the movie detail poster and the series episode still so a title's top
/// quality reads at a glance. Renders nothing when the quality is unknown / there are no streams.
struct QualityBadge: View {
    /// The best source's metadata (see `best(_:)`), or nil while unresolved.
    let metadata: StreamMetadata?
    /// Also mark a title whose top source requires server preparation before playing.
    var showsReadiness = false
    /// Whether the top source requires preparation (neutral `sourceControl.primaryAction == .prepare`).
    var needsPreparation = false
    /// A download we started is in flight.
    var downloading = false

    private var downloadsFirst: Bool { showsReadiness && needsPreparation && !downloading }

    var body: some View {
        let tags = Self.tags(metadata)
        if !tags.isEmpty || downloadsFirst || downloading {
            HStack(spacing: 4) {
                if downloading {
                    Image(systemName: "arrow.down.circle")
                        .font(.caption2.weight(.bold)).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.black.opacity(0.65), in: Capsule())
                } else if downloadsFirst {
                    Image(systemName: "clock")
                        .font(.caption2.weight(.bold)).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.black.opacity(0.65), in: Capsule())
                }
                ForEach(tags, id: \.self) { tag in
                    Text(tag)
                        .font(.caption2.weight(.bold)).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.black.opacity(0.65), in: Capsule())
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityLabel(tags))
        }
    }

    private func accessibilityLabel(_ tags: [String]) -> String {
        let quality = tags.isEmpty ? "" : "Best quality \(tags.joined(separator: " "))"
        let state = downloading ? "Downloading" : (downloadsFirst ? "Downloads first" : "")
        guard !state.isEmpty else { return quality }
        return quality.isEmpty ? state : "\(state). \(quality)"
    }

    static func best(_ streams: [RankedStream]?, original: String? = nil,
                     preferred: String? = nil) -> StreamMetadata? {
        bestStream(streams, original: original, preferred: preferred)?.metadata
    }

    /// Top stream in server-provided order (preferring an actionable source when present).
    static func bestStream(_ streams: [RankedStream]?, original _: String? = nil,
                           preferred _: String? = nil) -> RankedStream? {
        guard let streams, !streams.isEmpty else { return nil }
        return streams.first { $0.stream.sourceControl?.primaryAction != nil } ?? streams.first
    }

    /// The display tags for a source's metadata (resolution + DV/HDR).
    static func tags(_ metadata: StreamMetadata?) -> [String] { metadata?.displayTags ?? [] }
}
