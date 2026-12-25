import DenKit
import SwiftUI

/// In-player source picker, presented as a full-screen cover (NOT a `.sheet`, which is a rounded
/// card that clipped the row highlights). Rows use the shared `StreamRow` (same pill badges and
/// availability tiers as the Sources screen), with bitrate/speed-fit cues, a quick-sort toggle,
/// resolution filters, and a pinned smaller alternative when the current stream can't keep up.
struct StreamSelectionView: View {
    enum SortOrder: String, Hashable {
        case quality
        case smallest
    }

    enum FocusTarget: Hashable {
        case sort(SortOrder)
        case tier(Resolution?)
        case recommended(Int)
        case stream(Int)
    }

    let streams: [PlayerHost.Stream]
    let current: Int
    /// The title's own language and the viewer's preference, so a dub is flagged here exactly as it is on
    /// the Sources screen. nil (a caller without metadata) simply shows no language badges.
    var originalLanguage: String?
    var preferredAudio: String?
    /// Known title/episode duration so rows can display approximate Mbps alongside file size.
    var runtime: TimeInterval?
    /// Measured connection ceiling when the link has shown a speed constraint; nil on healthy links.
    var linkMbps: Double?
    /// Active speed shortfall for the currently-playing release, if any.
    var shortfall: DeliveryRate.Shortfall?
    /// Candidate index of a smaller release that fits the connection, pinned at the top when set.
    var recommendedSmallerID: Int?
    let onSelect: (Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var sortOrder: SortOrder = .quality
    @State private var selectedTier: Resolution?
    @FocusState private var focused: FocusTarget?

    private var availableTiers: [Resolution] { Self.availableTiers(in: streams) }

    private var recommendedStream: PlayerHost.Stream? {
        guard let recommendedSmallerID, recommendedSmallerID != current else { return nil }
        return streams.first { $0.id == recommendedSmallerID }
    }

    private var filteredStreams: [PlayerHost.Stream] {
        Self.visibleStreams(streams, tier: selectedTier, sort: sortOrder)
    }

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()

            ScrollView {
                // Eager VStack (not Lazy): the picker's `defaultFocus` must land on the initial row
                // even when it sits below the fold — a lazy container wouldn't have realized it yet.
                VStack(alignment: .leading, spacing: 8) {
                    connectionHeader
                    controlsBar
                    if selectedTier == nil, let recommended = recommendedStream {
                        sectionHeader(shortfall != nil || linkMbps != nil
                                      ? "Recommended for your connection" : "Smaller release",
                                      count: nil, id: "stream_recommended_header")
                        streamRow(recommended, focus: .recommended(recommended.id),
                                  identifier: "stream_recommended_\(recommended.id)")
                    }
                    if sortOrder == .smallest {
                        sectionHeader("Smallest first", count: filteredStreams.count, id: "stream_smallest_header")
                        ForEach(filteredStreams) { stream in
                            streamRow(stream, focus: .stream(stream.id), identifier: "stream_\(stream.id)")
                        }
                    } else {
                        let groups = StreamGrouping.byTier(filteredStreams) { $0.metadata.resolution }
                        ForEach(groups) { group in
                            StreamTierHeader(tier: group.tier, count: group.items.count)
                            ForEach(group.items) { stream in
                                streamRow(stream, focus: .stream(stream.id), identifier: "stream_\(stream.id)")
                            }
                        }
                    }
                }
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 80)
            }
        }
        .defaultFocus($focused, Self.initialFocus(current: current,
                                                  recommendedSmallerID: recommendedSmallerID,
                                                  streams: streams))
        .onExitCommand { dismiss() }
        .accessibilityIdentifier("stream_selection_view")
    }

    @ViewBuilder
    private var connectionHeader: some View {
        if let shortfall {
            Text("Downloading at \(shortfall.arrivingMbps) Mbps · current release needs \(shortfall.neededMbps) Mbps")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 28)
                .padding(.bottom, 4)
                .accessibilityIdentifier("stream_connection_status")
        } else if let linkMbps, linkMbps >= DeliveryRate.plausibleFloor {
            Text("Measured connection speed: ~\(Int(linkMbps.rounded())) Mbps")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 28)
                .padding(.bottom, 4)
                .accessibilityIdentifier("stream_connection_status")
        }
    }

    private var controlsBar: some View {
        HStack(spacing: 12) {
            StreamPickerChip(title: "Best quality", selected: sortOrder == .quality) {
                sortOrder = .quality
            }
            .focused($focused, equals: .sort(.quality))
            .accessibilityIdentifier("stream_sort_quality")

            StreamPickerChip(title: "Smallest first", selected: sortOrder == .smallest) {
                sortOrder = .smallest
            }
            .focused($focused, equals: .sort(.smallest))
            .accessibilityIdentifier("stream_sort_smallest")

            if availableTiers.count > 1 {
                Spacer(minLength: 16)
                StreamPickerChip(title: "All", selected: selectedTier == nil) {
                    selectedTier = nil
                }
                .focused($focused, equals: .tier(nil))
                .accessibilityIdentifier("stream_filter_all")

                ForEach(availableTiers, id: \.self) { tier in
                    StreamPickerChip(title: StreamGrouping.tierLabel(tier), selected: selectedTier == tier) {
                        selectedTier = tier
                    }
                    .focused($focused, equals: .tier(tier))
                    .accessibilityIdentifier("stream_filter_\(StreamGrouping.tierLabel(tier))")
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 12)
    }

    private func sectionHeader(_ title: String, count: Int?, id: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            if let count { CountBadge(count) }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.top, 12)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier(id)
    }

    private func streamRow(_ stream: PlayerHost.Stream, focus: FocusTarget, identifier: String) -> some View {
        let presentation = stream.presentation
            ?? (stream.usesSourcePresentation ? SourcePresentation(name: stream.label) : nil)
        let mbps = StreamRow.estimatedMbps(sizeBytes: stream.metadata.sizeBytes, runtime: runtime)
        let fit = StreamRow.speedFit(sizeBytes: stream.metadata.sizeBytes, runtime: runtime, linkMbps: linkMbps)
        return StreamRow(metadata: stream.metadata,
                         audioVerdict: AudioJudgement.verdict(
                             for: stream.metadata, original: originalLanguage,
                             preferred: preferredAudio),
                         filename: stream.label,
                         streamIdentity: stream.streamIdentity,
                         presentation: presentation,
                         sourceControl: stream.sourceControl,
                         estimatedMbps: mbps,
                         speedFit: fit,
                         isCurrent: stream.id == current,
                         showsSelection: true) {
            onSelect(stream.id)
            dismiss()
        }
        .focused($focused, equals: focus)
        .accessibilityIdentifier(identifier)
    }

    static func availableTiers(in streams: [PlayerHost.Stream]) -> [Resolution] {
        StreamGrouping.byTier(streams) { $0.metadata.resolution }.map(\.tier)
    }

    /// Filter by resolution tier and apply the selected sort order. `smallest` keeps ready streams
    /// ahead of non-ready downloads, sorting each group ascending by file size (unknown sizes last).
    static func visibleStreams(_ streams: [PlayerHost.Stream], tier: Resolution?,
                               sort: SortOrder) -> [PlayerHost.Stream] {
        let filtered = tier.map { t in streams.filter { $0.metadata.resolution == t } } ?? streams
        guard sort == .smallest else { return filtered }
        return filtered.enumerated().sorted { lhs, rhs in
            let lhsReady = lhs.element.sourceControl.map { $0.readiness == .ready } ?? true
            let rhsReady = rhs.element.sourceControl.map { $0.readiness == .ready } ?? true
            if lhsReady != rhsReady { return lhsReady }
            let lhsSize = lhs.element.metadata.sizeBytes ?? Int.max
            let rhsSize = rhs.element.metadata.sizeBytes ?? Int.max
            if lhsSize != rhsSize { return lhsSize < rhsSize }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    static func initialFocus(current: Int, recommendedSmallerID: Int?,
                             streams: [PlayerHost.Stream]) -> FocusTarget {
        if let recommendedSmallerID, recommendedSmallerID != current,
           streams.contains(where: { $0.id == recommendedSmallerID }) {
            return .recommended(recommendedSmallerID)
        }
        return .stream(current)
    }
}

/// Compact focusable pill control matching `StreamRow`'s white focus highlight without `.bordered` scale-lift.
private struct StreamPickerChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            StreamPickerChipLabel(title: title, selected: selected)
        }
        .buttonStyle(BareButtonStyle())
        .focusEffectDisabled()
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct StreamPickerChipLabel: View {
    let title: String
    let selected: Bool
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        Text(title)
            .font(.callout.weight(selected ? .semibold : .regular))
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(backgroundFill, in: Capsule())
            .foregroundStyle(isFocused ? Color.black : Color.white)
    }

    private var backgroundFill: Color {
        if isFocused { return .white }
        return selected ? Color.white.opacity(0.24) : Color.white.opacity(0.10)
    }
}

/// Best-effort parse of a scene/release file name into a short human summary.
enum ReleaseName {
    static func summary(_ name: String) -> String {
        let s = name.lowercased()
        func has(_ needles: String...) -> Bool { needles.contains { s.contains($0) } }

        // Each group contributes at most one tag: the first entry whose needles match. The group
        // order sets the tag order (quality, HDR, source, codec, audio); within a group the first
        // matching row wins, so more specific tokens precede fallbacks.
        let groups: [[(needles: [String], label: String)]] = [
            [(["2160p", "4k", "uhd"], "4K"), (["1080p"], "1080p"), (["720p"], "720p"), (["480p"], "480p")],
            [(["dv", "dovi", "dolby vision", "dolbyvision"], "DV"), (["hdr10+", "hdr10", "hdr"], "HDR")],
            [(["bluray", "blu-ray", "bdrip", "brrip"], "BluRay"), (["web-dl", "webdl"], "WEB-DL"),
             (["webrip"], "WEBRip"), (["hdtv"], "HDTV")],
            [(["x265", "hevc", "h265", "h.265"], "HEVC"), (["x264", "h264", "h.264", "avc"], "H.264"),
             (["av1"], "AV1")],
            [(["atmos"], "Atmos"), (["truehd"], "TrueHD"), (["dts-hd", "dtshd"], "DTS-HD"),
             (["dts"], "DTS"), (["eac3", "ddp", "dd+"], "DD+")],
        ]

        var parts: [String] = []
        for group in groups {
            if let match = group.first(where: { entry in entry.needles.contains { s.contains($0) } }) {
                parts.append(match.label)
            }
        }

        if has("multi", "dual") { parts.append("Multi") }

        if let group = releaseGroup(name) { parts.append(group) }

        return parts.joined(separator: " · ")
    }

    /// The release group — the token after the final hyphen, before the extension.
    private static func releaseGroup(_ name: String) -> String? {
        let base = name.replacingOccurrences(of: #"\.[a-z0-9]{2,4}$"#, with: "",
                                             options: [.regularExpression, .caseInsensitive])
        guard let dash = base.lastIndex(of: "-"), dash > base.startIndex else { return nil }
        // Scene groups are `…codec-GROUP` (no spaces). A spaced `" - "` is a title separator
        // (e.g. "Show - S01E01 - Pilot"), not a group.
        guard base[base.index(before: dash)] != " " else { return nil }
        let tail = base[base.index(after: dash)...].trimmingCharacters(in: .whitespaces)
        let t = tail.lowercased()
        // A real group is short and isn't itself a quality/codec/source token (those mean the
        // name just *ends* on metadata, e.g. "…-Pilot-1080p.x265").
        let metadata = ["1080p", "2160p", "720p", "480p", "4k", "x264", "x265", "h264", "h265",
                        "hevc", "avc", "av1", "webrip", "web-dl", "webdl", "bluray", "hdtv",
                        "aac", "dts", "ddp", "eac3", "atmos"]
        // The suffix test catches a hyphenated token straddling the last dash: "…1080p WEB-DL" ends on
        // metadata, and its "group" would otherwise be "DL".
        let lowerBase = base.lowercased()
        // A group never contains a dot: a dotted tail is the rest of the name after a hyphen inside
        // a token, e.g. "…WEB-DL.H.264" would otherwise give the group "DL.H.264".
        guard !tail.isEmpty, tail.count <= 14, !tail.contains(" "), !tail.contains("."), !t.contains("www"),
              !metadata.contains(where: { t.contains($0) || lowerBase.hasSuffix($0) }) else { return nil }
        return tail
    }
}
