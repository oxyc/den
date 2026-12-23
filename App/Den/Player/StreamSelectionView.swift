import DenKit
import SwiftUI

/// In-player source picker, presented as a full-screen cover (NOT a `.sheet`, which is a rounded
/// card that clipped the row highlights). Rows use the shared `StreamRow` (same pill badges as the
/// Sources screen), with a leading checkmark on the stream playing now.
struct StreamSelectionView: View {
    let streams: [PlayerHost.Stream]
    let current: Int
    /// The title's own language and the viewer's preference, so a dub is flagged here exactly as it is on
    /// the Sources screen. nil (a caller without metadata) simply shows no language badges.
    var originalLanguage: String?
    var preferredAudio: String?
    let onSelect: (Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedID: Int?

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()

            ScrollView {
                // Same resolution-tier drill-down as the Sources screen (VX-06), so switching sources
                // mid-playback reads identically. Rank order preserved within each tier.
                let groups: [StreamTier<PlayerHost.Stream>] = StreamGrouping.byTier(streams) { $0.metadata.resolution }
                // Eager VStack (not Lazy): the picker's `defaultFocus` must land on the currently-playing
                // row even when it sits below the fold — a lazy container wouldn't have realized it yet.
                VStack(spacing: 8) {
                    ForEach(groups) { group in
                        StreamTierHeader(tier: group.tier, count: group.items.count)
                        ForEach(group.items) { stream in
                            StreamRow(metadata: stream.metadata,
                                      audioVerdict: AudioJudgement.verdict(
                                          for: stream.metadata, original: originalLanguage,
                                          preferred: preferredAudio),
                                      filename: stream.label,
                                      streamIdentity: stream.streamIdentity,
                                      presentation: stream.usesSourcePresentation
                                        ? SourcePresentation(name: stream.label) : nil,
                                      sourceControl: nil,
                                      isCurrent: stream.id == current, showsSelection: true) {
                                onSelect(stream.id)
                                dismiss()
                            }
                            .focused($focusedID, equals: stream.id)
                            .accessibilityIdentifier("stream_\(stream.id)")
                        }
                    }
                }
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 80)
            }
        }
        .defaultFocus($focusedID, current)
        .onExitCommand { dismiss() }
        .accessibilityIdentifier("stream_selection_view")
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
