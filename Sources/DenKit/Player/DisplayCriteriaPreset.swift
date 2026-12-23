import Foundation

/// The display mode a release will ask the TV for, worked out from its addon metadata before its link is even
/// requested. The HDMI switch into Dolby Vision or HDR takes about 2.9 s on the Apple TV, and AetherEngine
/// only asks for it once it has opened and probed the file; written at Play, the switch runs beside the link
/// ask and the container open instead of after them (the `display` phase of `perf: play: start phases`).
///
/// It mirrors what the engine writes after its probe (`DisplayCriteriaController.apply`): Dolby Vision asks
/// for `dvh1`, HDR10 and HDR10+ for `hvc1` with PQ, HLG for `hvc1` with HLG, all BT.2020, at the frame rate
/// snapped to one the panel switches to. Equal criteria mean the engine's own write lands on a panel already
/// in, or on its way to, that mode. A wrong guess is simply overwritten by that write, so the engine's
/// criteria always win.
public struct DisplayCriteriaPreset: Sendable, Equatable {
    public enum Range: String, Sendable {
        case dolbyVision, hdr10, hlg
    }

    /// Why a release gets no preset. Each one leaves the switch to the engine, exactly as before.
    public enum SkipReason: String, Sendable, Equatable {
        /// tvOS's Match Content is off, so no criteria can switch anything.
        case matchingOff = "Match Content is off"
        case noMetadata = "the addon described nothing"
        case notHDR = "not HDR"
        /// Only a probed rate is trusted: a guessed one that differs from the file's makes the engine ask
        /// for a second switch, which costs more than the preset saves.
        case frameRateUnknown = "frame rate not probed"
        /// The engine's remote-HLS route runs no probe and writes no SDR criteria, so a wrong guess there
        /// would never be overwritten.
        case playlist = "an HLS playlist"
        /// The debrid has to fetch it first, which can take minutes on a wait screen.
        case uncached = "not cached yet"
    }

    public enum Decision: Sendable, Equatable {
        case preset(DisplayCriteriaPreset)
        case skip(SkipReason)
    }

    public let range: Range
    /// The snapped rate, as the engine programs it.
    public let frameRate: Double

    public init(range: Range, frameRate: Double) {
        self.range = range
        self.frameRate = frameRate
    }

    /// The codec FourCC the criteria name: it is what picks the HDMI mode (`dvh1` Dolby Vision, `hvc1` HDR10/HLG).
    public var codec: String { range == .dolbyVision ? "dvh1" : "hvc1" }

    /// For the log: `dolbyVision dvh1 23.976 Hz`.
    public var summary: String { "\(range.rawValue) \(codec) \(String(format: "%.3f", frameRate)) Hz" }

    /// Whether to write criteria for this release at Play, and which.
    public static func decide(metadata: StreamMetadata?, cached: Bool, matchingEnabled: Bool) -> Decision {
        guard matchingEnabled else { return .skip(.matchingOff) }
        guard let metadata else { return .skip(.noMetadata) }
        guard cached else { return .skip(.uncached) }
        if let container = metadata.container?.lowercased(), container == "m3u8" || container == "hls" {
            return .skip(.playlist)
        }
        let range: Range
        if metadata.isDolbyVision {
            range = .dolbyVision
        } else if metadata.isHDR {
            range = metadata.hdrFormat?.uppercased() == "HLG" ? .hlg : .hdr10
        } else {
            return .skip(.notHDR)
        }
        guard metadata.wasProbed else { return .skip(.frameRateUnknown) }
        guard let rate = metadata.frameRate.flatMap(snap) else { return .skip(.frameRateUnknown) }
        return .preset(DisplayCriteriaPreset(range: range, frameRate: rate))
    }

    /// The rates the Apple TV's Match Frame Rate switches to — AetherEngine's `FrameRateSnap.standard`.
    static let standardRates: [Double] = [23.976, 24, 25, 29.97, 30, 48, 50, 59.94, 60]

    /// AetherEngine's `FrameRateSnap.snap`, so the preset names the rate the engine will: the nearest standard
    /// rate within 0.5 fps, with [23.5, 24.05] going to 23.976 unless the rate is within 0.005 of 24.
    static func snap(_ raw: Double) -> Double? {
        guard raw > 0, raw.isFinite else { return nil }
        if abs(raw - 24) <= 0.005 { return 24 }
        if raw >= 23.5 && raw <= 24.05 { return 23.976 }
        return standardRates
            .filter { $0 != 23.976 && abs($0 - raw) <= 0.5 }
            .min { abs($0 - raw) < abs($1 - raw) }
    }
}
