import Foundation

/// Which engine plays a given file (V2-01). Routing is a
/// **pure function** of `(container, codec)` with no player dependency, so it's
/// table-tested headless.
public enum EngineKind: String, Sendable, Equatable, CaseIterable {
    /// AVPlayer — HLS/MP4/HEVC + the *only* engine for true Dolby Vision (P5/8.x) + Atmos.
    case avPlayer
    /// Universal engine (AetherEngine: FFmpeg + VideoToolbox) — MKV/AVI/TS/WebM/FLV + unknown; true DV/Atmos.
    case universal
}

public enum MediaContainer: String, Sendable, Equatable, CaseIterable {
    case hls, mp4, mov, m4v       // AVPlayer-native
    case mkv, avi, ts, webm, flv  // universal-engine territory
    case unknown

    /// Best-effort container from a URL/path extension or addon hint.
    public static func from(pathExtension ext: String) -> MediaContainer {
        switch ext.lowercased() {
        case "m3u8", "hls": return .hls
        case "mp4": return .mp4
        case "mov": return .mov
        case "m4v": return .m4v
        case "mkv": return .mkv
        case "avi": return .avi
        case "ts", "m2ts": return .ts
        case "webm": return .webm
        case "flv": return .flv
        default: return .unknown
        }
    }

    public static func from(url: URL) -> MediaContainer { from(pathExtension: url.pathExtension) }
}

public enum VideoCodec: String, Sendable, Equatable, CaseIterable {
    case h264, hevc, av1, vp9, mpeg4, mpeg2, vc1, unknown

    /// Codecs the Apple TV has no VideoToolbox decoder for. AetherEngine probes VideoToolbox and routes
    /// these to its software path (dav1d / libavcodec), which a feature-bitrate release simply outruns.
    /// MPEG-2 and VC-1 go there too, whatever VideoToolbox says: AVPlayer's HLS-fMP4 pipeline accepts neither,
    /// and both are common in DVD and pre-2010 Blu-ray remuxes. On that path the picture freezes while the
    /// bytes keep arriving, which reads as a connection problem and isn't one. Reconnecting can't fix a decoder that can't keep up, and neither can another copy of the same
    /// encode — only a different release helps.
    ///
    /// `unknown` is NOT included: an unparsed codec is usually an ordinary H.264/HEVC release whose title
    /// the addon didn't tag, and demoting every untagged release would reorder most lists for nothing.
    public var needsSoftwareDecode: Bool { [.av1, .vp9, .mpeg4, .mpeg2, .vc1].contains(self) }
}

/// The routing decision (V2-01). AVPlayer for its native containers; the universal
/// engine for the rest and for anything unknown. **AV1 routes to the universal engine**
/// even in an MP4 — the A15 has no AV1 hardware decoder.
public enum PlayerRouter {
    public static func engine(container: MediaContainer, codec: VideoCodec? = nil) -> EngineKind {
        if codec == .av1 { return .universal }
        switch container {
        case .hls, .mp4, .mov, .m4v:
            return .avPlayer
        case .mkv, .avi, .ts, .webm, .flv, .unknown:
            return .universal
        }
    }

    public static func engine(for url: URL, codec: VideoCodec? = nil) -> EngineKind {
        engine(container: .from(url: url), codec: codec)
    }
}
