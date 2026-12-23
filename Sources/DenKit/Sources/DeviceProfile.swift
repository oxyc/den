import Foundation

/// A direct-play capability profile **generated from the routed engine** (V2-02 /
/// SPEC) — so Jellyfin/Plex don't needlessly transcode something the engine can
/// already play (the Swiftfin footgun). AVPlayer profile ≠ universal-engine profile.
public struct DeviceProfile: Sendable, Equatable {
    public let directPlayContainers: [MediaContainer]
    public let directPlayVideoCodecs: [VideoCodec]

    public init(directPlayContainers: [MediaContainer], directPlayVideoCodecs: [VideoCodec]) {
        self.directPlayContainers = directPlayContainers
        self.directPlayVideoCodecs = directPlayVideoCodecs
    }

    public func canDirectPlay(container: MediaContainer, codec: VideoCodec?) -> Bool {
        guard directPlayContainers.contains(container) else { return false }
        guard let codec else { return true }
        return directPlayVideoCodecs.contains(codec)
    }
}

public enum DeviceProfileBuilder {
    /// The profile for a given engine. A15 has no AV1 hardware decoder → AV1 is never
    /// a direct-play codec (down-rank/transcode it; SPEC).
    public static func profile(for engine: EngineKind) -> DeviceProfile {
        switch engine {
        case .avPlayer:
            return DeviceProfile(
                directPlayContainers: [.hls, .mp4, .mov, .m4v],
                directPlayVideoCodecs: [.h264, .hevc])
        case .universal:
            return DeviceProfile(
                directPlayContainers: [.mkv, .avi, .ts, .webm, .flv, .mp4, .mov],
                directPlayVideoCodecs: [.h264, .hevc, .vp9, .mpeg4])
        }
    }

    /// The union profile across both engines — what Den can play *at all* (a server
    /// can pick any of these for direct play; Den routes per-file at playback).
    public static var combined: DeviceProfile {
        let av = profile(for: .avPlayer)
        let universal = profile(for: .universal)
        return DeviceProfile(
            directPlayContainers: Array(Set(av.directPlayContainers + universal.directPlayContainers)),
            directPlayVideoCodecs: Array(Set(av.directPlayVideoCodecs + universal.directPlayVideoCodecs)))
    }
}
