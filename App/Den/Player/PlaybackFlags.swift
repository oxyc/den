import Foundation

/// Launch-argument kill switches for the playback path.
///
/// A fault that shows only on the device, only while a player screen is up, is narrowed by taking one
/// feature out of the path at a time rather than by reading code. Each flag is read once at startup and
/// supplied by `make tv-launch TV_ARGS="--no-binge"`, so an arm of the bisect costs a relaunch instead of
/// a rebuild.
enum PlaybackFlags {
    /// AetherEngine's native HLS I-frame rendition for AVKit's paused scrub thumbnails.
    static let seekPreviewsDisabled = has("--no-seek-previews")
    /// Next-episode prefetch, quality lock and CDN warm-up.
    static let bingeDisabled = has("--no-binge")
    /// The addon (OpenSubtitles) lookup that runs per source.
    static let externalSubtitlesDisabled = has("--no-external-subtitles")
    /// The 3-second progress write, and the library-log sync it triggers through `onChange`.
    static let progressRecordDisabled = has("--no-progress-record")
    /// Only the library-log sync that write schedules — the write itself still happens. Splits "recording
    /// progress costs something" from "syncing the whole log every three seconds costs something".
    static let progressSyncDisabled = has("--no-progress-sync")
    /// Every library-log sync, whoever schedules it — including the UserDefaults-change observer, which
    /// turns any defaults write (the crash reporter's 20-second receipt among them) into a full sync.
    /// Also off in a build with no Den server at launch: the log syncs through den-edge, so there is nothing to
    /// reach and every attempt would only fail and retry.
    static let librarySyncDisabled = has("--no-library-sync") || !DenEdge.isConfigured()
    /// Force AetherEngine's software presentation path for the whole session. This is a diagnostic
    /// escape hatch for native loopback playback that stays buffered but presents below source cadence.
    static let softwareVideo = has("--software-video")
    /// AetherEngine's progressive loopback segments: serve each segment whole, after its cut, instead.
    static let progressiveSegmentsDisabled = has("--no-progressive-segments")

    /// The flags actually in force, for the log — so a run's arm is legible from the device log alone
    /// rather than remembered from the command that launched it.
    static var summary: String {
        let disabled = [("seek previews", seekPreviewsDisabled), ("binge", bingeDisabled),
                        ("external subtitles", externalSubtitlesDisabled),
                        ("progress record", progressRecordDisabled), ("progress sync", progressSyncDisabled),
                        ("library sync", librarySyncDisabled), ("progressive segments", progressiveSegmentsDisabled)]
            .filter(\.1).map { "no \($0.0)" }
        return (disabled + (softwareVideo ? ["software video"] : [])).joined(separator: ", ")
    }

    private static func has(_ flag: String) -> Bool {
        ProcessInfo.processInfo.arguments.contains(flag)
    }
}
