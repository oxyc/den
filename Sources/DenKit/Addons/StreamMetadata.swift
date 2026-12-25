import Foundation

public enum Resolution: Int, Comparable, Sendable, CaseIterable {
    case unknown = 0, sd, hd720, fullHD1080, uhd4k
    public static func < (lhs: Resolution, rhs: Resolution) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Display metadata for an addon stream — resolution, HDR, codec, size, container. Den does NOT
/// parse stream titles or rank on-device: an addon that wants badges + ordering supplies these fields
/// (Den Scout ships them as `attributes`), and the app renders them as-is. `container` is derived from
/// the URL when absent, because the player needs it to route AVPlayer vs the fallback engine.
public struct StreamMetadata: Sendable, Equatable {
    public var resolution: Resolution = .unknown
    public var videoCodec: VideoCodec?
    public var isHDR = false
    public var isDolbyVision = false
    /// The HDR10-family variant for a precise badge ("HDR10+", "HDR10", "HLG", "HDR"), or nil. Supplied
    /// by the addon (Den Scout's `hdrFormat`); independent of `isDolbyVision` since a stream can be both.
    /// The universal engine honors HDR10+ (per-frame ST 2094-40) and DV P5/P7/P8, so this is delivered,
    /// not just a label (only the rare HDR10+-in-MP4 → AVPlayer path renders the HDR10 base).
    public var hdrFormat: String?
    /// Frames per second as Den Scout's probe read them from the file, nil until a probe has. Never parsed
    /// from the release name: a guessed rate sets the TV's refresh rate wrong (`DisplayCriteriaPreset`).
    public var frameRate: Double?
    /// Release source, ready to display (e.g. "WEB-DL", "BluRay", "REMUX"), or nil.
    public var sourceLabel: String?
    /// The SOURCE audio format string (e.g. "Atmos", "DTS:X"), or nil — kept for the picker title.
    /// Prefer `deliveredAudio` for a badge: it reflects what Den actually plays.
    public var audio: String?
    /// Source-truth audio (from the addon) → drives `deliveredAudio`. `audioCodec` is the normalized
    /// family ("eac3","ac3","aac","truehd","dts","dtshd","dtshdma","dtsx","flac"); `audioChannels` is
    /// "7.1"/"5.1"/"2.0"; `hasAtmos` is whether the SOURCE carries Atmos.
    public var audioCodec: String?
    public var audioChannels: String?
    public var hasAtmos = false
    /// Burned-in (hardcoded) subtitles — korsub/HC.
    public var hasHardcodedSubs = false
    public var is3D = false
    /// The size of the file this stream actually plays — an episode's own size, never a season pack's.
    /// Den Scout corrects this once it has probed the resolved file; before that it may still be the
    /// pack's own total, same as any other addon's.
    public var sizeBytes: Int?
    /// The season pack this release's file was picked out of, when Den Scout knows one and it differs
    /// meaningfully from `sizeBytes` — display context only ("1.1 GB · from a 68 GB pack"). Never read
    /// by `runtSizeThreshold`/`isRunt` below, which judge a release by `sizeBytes` alone.
    public var packSizeBytes: Int?
    /// What the FILE says, when an addon read it rather than parsing the release name.
    /// `wasProbed` keeps "asked, and it has none" distinct from "never asked".
    public var wasProbed = false
    public var audioLanguages: [String] = []
    public var subtitleLanguages: [String] = []
    /// Audio tracks the file carries without naming a language. Counted, never guessed at: a muxer that
    /// omits the tag has told us nothing, and the Matroska default of "eng" would announce English audio
    /// for the untagged Swedish track of a Swedish series.
    public var untaggedAudioTracks = 0
    /// Container (e.g. "mkv", "mp4"), from the addon or the stream URL extension.
    public var container: String?
    /// The release file name from the stream's `behaviorHints.filename`, when the addon sends one.
    /// Used for subtitle release-fit ranking — not for display, which is what `AddonStream.title` is.
    public var filename: String?

    public init() {}

    /// True if the container routes to Apple's native AVPlayer (HW decode, native UI, DV/Atmos
    /// passthrough) rather than the fallback engine. Unknown container → false (conservative).
    public var isAVPlayerNative: Bool {
        guard let container else { return false }
        return ["mp4", "m4v", "mov", "m3u8"].contains(container)
    }

    /// Audio codecs Den stream-copies untouched (as opposed to bridging).
    private static let streamCopyAudio: Set<String> = ["eac3", "ac3", "aac", "flac", "alac", "pcm"]

    /// What Den actually DELIVERS for audio, as a display token ("Atmos" / "7.1" / "5.1" / "2.0"), or
    /// nil. EAC3+JOC keeps real Atmos; stream-copy codecs deliver their source layout; everything else
    /// (TrueHD / DTS / DTS-HD / DTS:X) is bridged, to EAC3 5.1 by default or, with `losslessBridge` (a route
    /// that takes 7.1 as PCM), to FLAC in its own layout. Atmos is lost either way, so a TrueHD-Atmos-7.1
    /// source honestly shows "5.1" or "7.1", and only a DD+ Atmos source shows "Atmos".
    public func deliveredAudio(losslessBridge: Bool = false) -> String? {
        if hasAtmos, audioCodec == "eac3" { return "Atmos" } // DD+ Atmos survives every route
        if let codec = audioCodec, Self.streamCopyAudio.contains(codec) || losslessBridge { return audioChannels }
        // Bridged. The bridge caps surround at 5.1 but never adds channels, so a stereo source (den-scout
        // names Opus and MP3 now, and those are almost always 2.0) still delivers its own layout.
        if audioCodec != nil { return ["1.0", "2.0"].contains(audioChannels) ? audioChannels : "5.1" }
        return hasAtmos ? "Atmos" : audioChannels // no codec parsed — best effort
    }

    /// Map an addon's codec tag to a family. Addons send the family, the standard name or the encoder
    /// interchangeably ("hevc" / "h265" / "x265"), and in whatever case they like — a case-sensitive match
    /// dropped the tag entirely, which reads as "no codec", which counts as decodable. An unrecognised tag
    /// stays nil rather than guessing: most untagged releases really are ordinary H.264/HEVC.
    public static func videoCodec(fromTag tag: String) -> VideoCodec? {
        switch tag.lowercased() {
        case "av1": return .av1
        case "vp9": return .vp9
        case "hevc", "h265", "x265": return .hevc
        case "avc", "h264", "x264": return .h264
        // MPEG-4 Part 2 and its encoder names. The A15 has no VideoToolbox decoder for it, so these land on
        // the software path — where the engine publishes no AVPlayer at all and the viewer loses the
        // scrubber, the length and the transport, with a spinner drawn over a picture that is playing.
        case "mpeg4", "mpeg-4", "divx", "xvid", "msmpeg4": return .mpeg4
        case "mpeg2", "mpeg-2", "mpeg2video", "h262": return .mpeg2
        case "vc1", "vc-1", "wvc1": return .vc1
        default: return nil
        }
    }

    /// This release can only decode in software on the Apple TV (see `VideoCodec.needsSoftwareDecode`), so
    /// it's a last resort rather than a default pick. Unknown/absent codec counts as decodable — most
    /// untagged releases are ordinary H.264/HEVC.
    public var needsSoftwareDecode: Bool { videoCodec?.needsSoftwareDecode == true }

    /// "4K" / "1080p" / "720p" / "SD", or nil when the resolution is unknown.
    public var resolutionTag: String? {
        switch resolution {
        case .uhd4k: "4K"
        case .fullHD1080: "1080p"
        case .hd720: "720p"
        case .sd: "SD"
        case .unknown: nil
        }
    }

    /// The release's quality tags in display order: resolution, then "DV", then the HDR10-family format.
    /// DV and an HDR10-family tag can both apply (DV streams often carry an HDR10 base); the precise
    /// `hdrFormat` wins, and a generic "HDR" is used only when the addon reports HDR without a format and the
    /// release is not Dolby Vision. Each surface picks which of these it shows and adds its own (source, codec,
    /// audio).
    public var displayTags: [String] {
        var tags: [String] = []
        if let resolutionTag { tags.append(resolutionTag) }
        if isDolbyVision { tags.append("DV") }
        if let hdrFormat, !hdrFormat.isEmpty {
            tags.append(hdrFormat)
        } else if isHDR && !isDolbyVision {
            tags.append("HDR")
        }
        return tags
    }
}

/// An addon stream paired with its display metadata, in the order the addon returned it.
public struct RankedStream: Sendable, Equatable, Identifiable {
    public let stream: AddonStream
    public let metadata: StreamMetadata
    /// Present only when the configured combined Hearth authority emitted both neutral opaque locators.
    public let hearthPlaybackSource: HearthPlaybackSource?
    public var id: String { stream.id }

    public init(stream: AddonStream, metadata: StreamMetadata,
                hearthPlaybackSource: HearthPlaybackSource? = nil) {
        self.stream = stream
        self.metadata = metadata
        self.hearthPlaybackSource = hearthPlaybackSource
    }
}

public extension Sequence where Element == RankedStream {
    /// Per-stream `proxyHeaders` keyed by stream URL (V2-03) — first wins on duplicate URLs.
    var proxyHeaderMap: [URL: [String: String]] {
        Dictionary(compactMap { ranked in
            ranked.stream.behaviorHints.proxyHeaders.map { (ranked.stream.url, $0) }
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Per-stream display label keyed by stream URL — the human-readable title the in-player picker
    /// shows (e.g. "4K • REMUX • Atmos • 55 GB"). Without it the picker falls back to the raw URL,
    /// which for proxy/debrid addons is an opaque base64 play token. First wins on duplicate URLs.
    var streamLabelMap: [URL: String] {
        Dictionary(map {
            ($0.stream.url, $0.stream.presentation?.name
                ?? $0.stream.presentation?.legacyTitle ?? $0.stream.title)
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Per-stream display metadata keyed by stream URL, so the in-player source picker can render the
    /// same structured badges (resolution / HDR / audio / size) as the Sources screen instead of
    /// re-parsing the file name. First wins on duplicate URLs.
    var streamMetadataMap: [URL: StreamMetadata] {
        Dictionary(map { ranked in
            // The release name lives on the stream's behaviorHints, not in the parsed attributes,
            // so it is folded in here rather than at every site that builds a `StreamMetadata`.
            var metadata = ranked.metadata
            if metadata.filename == nil { metadata.filename = ranked.stream.behaviorHints.filename }
            return (ranked.stream.url, metadata)
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Neutral Hearth playback locators keyed by the source-list URL used only as this handoff's local identity.
    /// The URL is never interpreted as a control endpoint; every operation echoes the opaque locators instead.
    var hearthPlaybackSourceMap: [URL: HearthPlaybackSource] {
        Dictionary(compactMap { ranked in
            ranked.hearthPlaybackSource.map { (ranked.stream.url, $0) }
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Neutral list-time readiness for every stream, retained separately from provider metadata and never used as a
    /// final verdict. A stream the producer reported nothing for is `unknown`, never ready: a player counts only a
    /// source listed `ready` as one. Play tickets carry the same `denSource` as neutral Hearth locators, so this is
    /// not limited to streams that have one.
    var hearthPlaybackReadinessMap: [URL: SourceListReadiness] {
        Dictionary(map { ranked in
            (ranked.stream.url, ranked.stream.sourceControl?.readiness ?? .unknown)
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Per-stream producer presentation copy keyed by stream URL, so the in-player picker matches Sources.
    var streamPresentationMap: [URL: SourcePresentation] {
        Dictionary(compactMap { ranked in
            ranked.stream.presentation.map { (ranked.stream.url, $0) }
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Per-stream neutral controls (availability tier, readiness, actions) keyed by stream URL.
    var streamControlMap: [URL: SourceControl] {
        Dictionary(compactMap { ranked in
            ranked.stream.sourceControl.map { (ranked.stream.url, $0) }
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Stable pack/release identity for each stream. Unlike its play URL, this can match the next episode.
    var streamBingeGroupMap: [URL: String] {
        Dictionary(compactMap { ranked in
            ranked.stream.behaviorHints.bingeGroup.map { (ranked.stream.url, $0) }
        }, uniquingKeysWith: { first, _ in first })
    }
}
