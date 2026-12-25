import DenKit
import SwiftUI

/// Whether a release's bitrate fits the link speed measured during playback. Shown only when a link
/// ceiling has been observed, so healthy connections stay quiet while constrained ones surface what plays smoothly.
enum StreamSpeedFit: String, Equatable {
    case fits
    case mayBuffer

    var label: String {
        switch self {
        case .fits: "Fits speed"
        case .mayBuffer: "May buffer"
        }
    }

    var systemImage: String {
        switch self {
        case .fits: "checkmark.circle"
        case .mayBuffer: "exclamationmark.triangle"
        }
    }
}

/// One selectable source row — shared by the Sources screen (M3-04) and the in-player picker so the
/// badges, size, and layout never drift between them. Renders pill badges from structured
/// `StreamMetadata` (an addon like Den Scout supplies them; falls back to parsing the release file
/// name when it doesn't) over the file name. `isBestPick` marks the top-ranked recommendation;
/// `isCurrent` marks the stream playing right now (the in-player checkmark).
struct StreamRow: View {
    let metadata: StreamMetadata
    /// Whether this release will play in a language the viewer wants. Decided by the caller, which knows
    /// the title's own language; the row only draws the answer.
    var audioVerdict: AudioVerdict = .unknown
    let filename: String
    var streamIdentity: String?
    var presentation: SourcePresentation?
    var sourceControl: SourceControl?
    var estimatedMbps: Double?
    var speedFit: StreamSpeedFit?
    var isBestPick = false
    var isCurrent = false
    /// The in-player picker reserves a leading checkmark column so rows align; Sources omits it.
    var showsSelection = false
    /// Start preparing this source without waiting in the player (long-press).
    var onPrime: (() -> Void)?
    let onSelect: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        Button(action: onSelect) {
            StreamRowLabel(metadata: metadata, audioVerdict: audioVerdict, filename: filename,
                           streamIdentity: streamIdentity,
                           presentation: presentation, sourceControl: sourceControl,
                           estimatedMbps: estimatedMbps, speedFit: speedFit,
                           isBestPick: isBestPick, isCurrent: isCurrent, showsSelection: showsSelection)
        }
        .buttonStyle(BareButtonStyle())
        .focusEffectDisabled()
        // The playing stream is announced as selected; the checkmark column is visual only.
        .accessibilityAddTraits(showsSelection && isCurrent ? [.isSelected] : [])
        .ifLet(presentation) { view, copy in
            view.accessibilityLabel([copy.accessibilityLabel,
                                     sourceControl?.availabilityTier?.accessibilityLabel(locale: locale)]
                .compactMap { $0 }.joined(separator: "\n"))
        }
        .accessibilityHint(accessibilityHint)
        .disabled(sourceControl != nil && sourceControl?.primaryAction == nil)
        // Gate the MODIFIER, not its contents: an unconditional `.contextMenu` with no items means a
        // long-press on a ready source (most rows, most of the time) pops an empty menu.
        .ifLet(startDownload) { view, action in
            view.contextMenu {
                Button(action: action) { Label("Start download", systemImage: "arrow.down.circle") }
            }
        }
    }

    /// The prime action, offered only when Hearth advertises preparation for this source.
    private var startDownload: (() -> Void)? {
        sourceControl?.primaryAction == .prepare ? onPrime : nil
    }

    private var accessibilityHint: String {
        guard let sourceControl else { return "Plays source" }
        switch sourceControl.primaryAction {
        case .play: return "Plays source"
        case .prepare: return "Prepares source"
        case nil: return "No action available"
        }
    }
}

/// A resolution-tier header for the two-tier source picker (VX-06) — shared by the Sources screen and
/// the in-player switcher so the drill-down reads the same in both. A quiet caps label + a count of the
/// releases in the tier.
struct StreamTierHeader: View {
    let tier: Resolution
    let count: Int

    var body: some View {
        HStack(spacing: 12) {
            Text(StreamGrouping.tierLabel(tier))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            CountBadge(count)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.top, 12)
        // One heading ("4K, 12"), not a label and a stray number.
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("stream_tier_\(StreamGrouping.tierLabel(tier))")
    }
}

/// The label content, split out so it can read `\.isFocused` (set on a focused button's content) and
/// adapt the row + chip colours to stay legible on the white focus highlight.
private struct StreamRowLabel: View {
    let metadata: StreamMetadata
    var audioVerdict: AudioVerdict = .unknown
    let filename: String
    let streamIdentity: String?
    let presentation: SourcePresentation?
    let sourceControl: SourceControl?
    let estimatedMbps: Double?
    let speedFit: StreamSpeedFit?
    let isBestPick: Bool
    let isCurrent: Bool
    let showsSelection: Bool
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            if showsSelection {
                Image(systemName: "checkmark")
                    .font(.body.weight(.bold))
                    .opacity(isCurrent ? 1 : 0)
                    .frame(width: 26)
                    // Present on every row to hold the column, even where it's invisible — so VoiceOver
                    // would say "checkmark" on each one. The row's `.isSelected` trait carries it instead.
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if isBestPick {
                        Text("Best Pick").font(.caption.bold())
                            .padding(.horizontal, 12).padding(.vertical, 4)
                            .background(chipFill, in: Capsule())
                    }
                    if presentation?.description == nil, sourceControl?.primaryAction == .prepare {
                        Label("Downloads first", systemImage: "clock")
                            .font(.caption2)
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(chipFill, in: Capsule())
                    }
                    if let tier = sourceControl?.availabilityTier {
                        SourceAvailabilityBadge(tier: tier)
                            .font(.caption2)
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(chipFill, in: Capsule())
                    }
                    if let speedFit {
                        Label(speedFit.label, systemImage: speedFit.systemImage)
                            .font(.caption2.weight(speedFit == .fits ? .semibold : .regular))
                            .foregroundStyle(speedFitStyle(speedFit))
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(chipFill, in: Capsule())
                            .accessibilityIdentifier("stream_speed_fit_\(speedFit.rawValue)")
                    }
                    if case .dubbed(let only) = audioVerdict {
                        Label(only.flatMap { LanguageCatalog.name($0) }.map { "\($0) dub" } ?? "Dubs only",
                              systemImage: "character.bubble")
                            .font(.caption2)
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(chipFill, in: Capsule())
                            .accessibilityIdentifier("stream_dub_badge")
                    }
                    if metadata.needsSoftwareDecode
                        || streamIdentity.map({ SoftwareDecodeStore.contains($0) }) == true {
                        Label("No scrubbing", systemImage: "slider.horizontal.below.rectangle")
                            .font(.caption2)
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(chipFill, in: Capsule())
                    }
                    ForEach(StreamRow.badges(
                        for: metadata, filename: filename, parsesFilename: presentation == nil
                    ), id: \.self) { badge in
                        Text(badge).font(.caption2)
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(chipFill, in: Capsule())
                    }
                    Spacer(minLength: 8)
                    if let size = metadata.sizeBytes {
                        Text(StreamRow.sizeSummary(bytes: size, estimatedMbps: estimatedMbps))
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize()
                            .layoutPriority(2)
                    } else if let pack = metadata.packSizeBytes {
                        // The episode's own size isn't known yet (den-scout never names a pack's whole
                        // total as if it were a single file's) — this pack total IS the headline here,
                        // not context beside one, so it earns the same priority `size` gets above.
                        Text("\(StreamRow.sizeText(pack)) pack").font(.caption2).foregroundStyle(.secondary)
                            .fixedSize()
                            .layoutPriority(2)
                    }
                    // Context, not the headline: the size above already says what this release plays.
                    // No `fixedSize`/priority of its own, unlike `size` — a crowded row drops this first.
                    if metadata.sizeBytes != nil, let pack = metadata.packSizeBytes {
                        Text("from a \(StreamRow.sizeText(pack)) pack")
                            .font(.caption2).foregroundStyle(.secondary).opacity(0.8)
                            .lineLimit(1)
                    }
                }
                sourceCopy
            }
        }
        // A source that has to download reads back at rest — the ready ones (sorted above it) stay
        // brighter, so the split is visible without reading a single chip. Only lightly: the release name
        // is already `.secondary`, and it's how you tell two 4K remuxes apart at 10 feet. Full strength
        // while focused: the white focus highlight needs full-contrast black text.
        .opacity(isNotReady && !isFocused ? 0.8 : 1)
        .padding(.vertical, 16)
        .padding(.horizontal, 28)
        .background(isFocused ? Color.white : Color.clear, in: RoundedRectangle(cornerRadius: 16))
        .foregroundStyle(isFocused ? Color.black : Color.white)
    }

    /// Chip fill that stays legible on both the dark list background and the white focus highlight.
    private var chipFill: Color {
        isFocused ? Color.black.opacity(0.1) : Color.white.opacity(0.15)
    }

    private func speedFitStyle(_ fit: StreamSpeedFit) -> AnyShapeStyle {
        if isFocused { return AnyShapeStyle(Color.black) }
        switch fit {
        case .fits: return AnyShapeStyle(Color.accentColor)
        case .mayBuffer: return AnyShapeStyle(Color.orange)
        }
    }

    @ViewBuilder
    private var sourceCopy: some View {
        if let presentation, presentation.name != nil || presentation.description != nil {
            if let name = presentation.name {
                Text(verbatim: name).font(.callout.weight(.medium)).lineLimit(2)
            }
            if let description = presentation.description {
                Text(verbatim: description).font(.callout).lineLimit(3).foregroundStyle(.secondary)
            }
        } else {
            // The title remains one verbatim block during the producer/client deployment transition.
            Text(verbatim: presentation?.legacyTitle ?? filename)
                .font(.callout).lineLimit(3).foregroundStyle(.secondary)
        }
    }

    private var isNotReady: Bool {
        sourceControl.map { $0.readiness != .ready } ?? false
    }
}

extension StreamRow {
    /// The ordered badge strings for a stream — from structured metadata when the addon supplied it,
    /// else parsed from the release file name so a metadata-less addon / direct link still shows
    /// badges instead of a bare name.
    static func badges(for meta: StreamMetadata, filename: String, parsesFilename: Bool = true) -> [String] {
        var out = meta.displayTags
        // The release source sits right after the resolution.
        if let source = meta.sourceLabel { out.insert(source, at: meta.resolutionTag == nil ? 0 : 1) }
        // Audio as DELIVERED, not as the source claims: Den bridges TrueHD/DTS/DTS-HD to EAC3 5.1, or to
        // lossless 7.1 on a route that takes it (Atmos lost either way); only DD+/EAC3+JOC keeps real Atmos.
        // Falls back to the source string if unstructured.
        if let audio = meta.deliveredAudio(losslessBridge: AetherBackend.bridgesLosslessly) ?? meta.audio,
           !audio.isEmpty { out.append(audio) }
        // Codec chip for anything the device can't decode in hardware — HEVC/H.264 are the baseline and
        // would just be noise. Derived from the rule rather than a hardcoded pair, so a codec added to
        // `needsSoftwareDecode` is badged automatically (MPEG-4/DivX/XviD were not, and shipped unbadged).
        if let codec = meta.videoCodec, codec.needsSoftwareDecode { out.append(codec.rawValue.uppercased()) }
        if meta.hasHardcodedSubs { out.append("HC subs") }
        // An addon that reports only a source tag ("WEB") leaves the row saying almost nothing. The release
        // name usually carries the quality, codec and audio the addon omitted, so fill the gaps from it
        // instead of only using it when there is nothing at all.
        if parsesFilename {
            let parsed = ReleaseName.summary(filename).components(separatedBy: " · ").filter { !$0.isEmpty }
            for tag in parsed where !out.contains(tag) { out.append(tag) }
        }
        return out
    }

    /// Bytes → "18 GB" / "720 MB" (GiB, one decimal under 10 GB — matches the addon's own label).
    static func sizeText(_ bytes: Int) -> String {
        let gib = Double(bytes) / 1_073_741_824
        if gib >= 1 { return gib >= 10 ? "\(Int(gib.rounded())) GB" : String(format: "%.1f GB", gib) }
        return "\(max(1, Int((Double(bytes) / 1_048_576).rounded()))) MB"
    }

    /// Size plus approximate average bitrate when runtime is known, e.g. "14 GB · ~18 Mbps".
    static func sizeSummary(bytes: Int, estimatedMbps: Double?) -> String {
        let size = sizeText(bytes)
        guard let estimatedMbps, estimatedMbps.isFinite, estimatedMbps >= 0.5 else { return size }
        return "\(size) · ~\(Int(estimatedMbps.rounded())) Mbps"
    }

    /// Estimated average bitrate in Mbps from a release's file size and runtime.
    static func estimatedMbps(sizeBytes: Int?, runtime: TimeInterval?) -> Double? {
        guard let sizeBytes, sizeBytes > 0, let runtime, runtime.isFinite, runtime > 0 else { return nil }
        return Double(sizeBytes) * 8 / 1_000_000 / runtime
    }

    /// Compare a release's size/bitrate against a measured link ceiling using the same headroom rule as
    /// `DeliveryRate.maxBytes`. Returns nil when no link constraint is active or the release is borderline.
    static func speedFit(sizeBytes: Int?, runtime: TimeInterval?, linkMbps: Double?) -> StreamSpeedFit? {
        guard let sizeBytes, sizeBytes > 0,
              let runtime, runtime.isFinite, runtime > 0,
              let linkMbps, linkMbps >= DeliveryRate.plausibleFloor else { return nil }
        if let limit = DeliveryRate.maxBytes(mbps: linkMbps, runtime: runtime), sizeBytes <= limit {
            return .fits
        }
        if let mbps = estimatedMbps(sizeBytes: sizeBytes, runtime: runtime), mbps > linkMbps {
            return .mayBuffer
        }
        return nil
    }
}
