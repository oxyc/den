import AetherEngine
import CoreMedia
import DenKit

/// One media-engine startup policy for Apple TV, iPhone, and iPad.
///
/// Keep this in Shared: a container extension or a platform-specific player must not silently fall back to
/// AetherEngine's much larger probe and non-progressive loopback defaults. Those differences are especially
/// visible for flat 4K Dolby Vision MP4 releases served by a debrid CDN.
enum DenAetherLoadOptions {
    static let forwardBufferSegments = PlaybackSession.standardReadAhead
    static let probeSizeBytes: Int64 = 16 * 1_024 * 1_024
    static let maxAnalyzeMicroseconds: Int64 = 10 * 1_000_000

    static func make(
        headers: [String: String]?,
        bridge: AudioBridgeMode,
        preferredAudioLanguages: [String],
        preferredSubtitleLanguages: [String],
        progressiveSegments: Bool,
        forwardBufferSegments: Int = forwardBufferSegments
    ) -> LoadOptions {
        // The window is per load: the shared session reads the whole source ahead on a link close to or under the
        // release's bitrate (`PlaybackSession.readAheadSegments`).
        var options = LoadOptions(
            httpHeaders: headers ?? [:],
            audioBridgeMode: bridge,
            probesize: probeSizeBytes,
            maxAnalyzeDuration: maxAnalyzeMicroseconds,
            preferredAudioLanguages: preferredAudioLanguages,
            forwardBufferSegments: forwardBufferSegments
        )
        options.progressiveSegmentDelivery = progressiveSegments
        // Aether keeps Den's ordinary in-app overlay authoritative. Native renditions make embedded text,
        // recorded bitmap cues (through OCR), and load-declared sidecars available when the picture leaves
        // our hierarchy. Live bitmap cues and sidecars added after load remain in-app only on native routes;
        // software PiP composites the engine's active cues directly into its frames.
        options.prepareNativeSubtitles = true
        // Aether must place the intended language at native rendition zero before the session starts.
        // AVKit can fetch a later programmatically-selected rendition and then drop it after one segment.
        options.nativeSubtitlePreferredLanguages = preferredSubtitleLanguages
        return options
    }
}

/// The length a player reports for the open item, on Apple TV, iPhone, and iPad.
enum DenAetherDuration {
    /// The engine's length, else the native item's. The engine takes its duration once, when the item turns
    /// ready, and an HLS item can turn ready before its length is known — the engine then said 0 s for the whole
    /// session while AVKit's item said 1799 s, and with no length nothing was ever saved to resume from.
    static func resolved(engine: Double, item: CMTime?) -> Double {
        if engine > 0 { return engine }
        guard let item, item.isNumeric, item.seconds.isFinite, item.seconds > 0 else { return 0 }
        return item.seconds
    }
}
