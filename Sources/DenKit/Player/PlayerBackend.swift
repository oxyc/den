import Foundation

/// Playback lifecycle state (M2-01). `failed` carries a reason for the error taxonomy
/// (CC-06).
public enum PlaybackState: Sendable, Equatable {
    case idle
    case loading
    case buffering
    case playing
    case paused
    case ended
    case failed(String)
}

/// A progress tick. Exposed as an `AsyncStream` (not a raw `addPeriodicTimeObserver`
/// token) so a fake can synthesize ticks (TESTING §1).
public struct PlaybackProgress: Sendable, Equatable {
    public let time: TimeInterval
    public let duration: TimeInterval
    public init(time: TimeInterval, duration: TimeInterval) {
        self.time = time
        self.duration = duration
    }
    /// 0…1 watched fraction (0 when duration is unknown).
    public var fraction: Double {
        duration > 0 ? min(1, max(0, time / duration)) : 0
    }
}

/// Why the picture isn't advancing, reported by the engine rather than inferred from a bitrate.
///
/// The distinction the recovery ladder needs and could not previously make. A reload reopens the source,
/// so it only ever helps `reconnecting` — spending that rung on a `rebuffering` stream throws away a warm
/// connection and a filling buffer to fix something that wasn't broken, and spending it during `seeking`
/// interrupts the viewer's own scrub. nil = the backend can't say, and the caller falls back to guessing.
public enum PlaybackStall: Sendable, Equatable {
    /// Advancing normally, or deliberately paused/ended. Nothing to recover.
    case none
    /// The playhead is being moved. Never a stall, however long the picture is frozen.
    case seeking
    /// A buffer underrun on a healthy connection — a big file filling slowly. Wait it out.
    case rebuffering
    /// The SOURCE connection dropped, or is backing off. Reopening it is the right tool.
    case reconnecting
}

/// Why a source failed, as the engine classified it. `kind` is the engine's stable token
/// (`sourceRateLimited`, `sourceRefused`, `vodSourceFailed`, …); `code` is the HTTP status or the underlying
/// error's code, and `domain` that error's domain when there was one.
public struct PlaybackFailure: Sendable, Equatable {
    public let kind: String
    public let code: Int?
    public let domain: String?
    public init(kind: String, code: Int? = nil, domain: String? = nil) {
        self.kind = kind
        self.code = code
        self.domain = domain
    }
}

/// Result of rebuilding the current playback session to re-lock audio and video.
///
/// A reload can throw without changing the engine's state (for example, an unsupported source kind), or it can
/// publish a terminal player failure before throwing. Keeping that distinction at the backend boundary lets the
/// UI avoid showing both an operation toast and a terminal recovery screen for the same failure.
public enum PlayerResyncOutcome: Sendable, Equatable {
    case succeeded
    case failed(terminal: Bool)
    case cancelled
}

/// A point-in-time playback health snapshot, for diagnostic logging (why did it hitch?). All fields are
/// optional — a backend fills what it measures. `throughputMbps` below `bitrateMbps` with `bufferSeconds`
/// draining = the network couldn't keep up; high `droppedFrames` = decode/CPU; `producerRestarts` climbing
/// = reconnect/seam stalls; `avSyncGapMs` large = A/V drift.
public struct PlaybackTelemetry: Sendable, Equatable {
    public let engine: String
    public let bitrateMbps: Double?
    public let throughputMbps: Double?
    public let bufferSeconds: Double?
    public let droppedFrames: Int?
    public let producerRestarts: Int?
    public let avSyncGapMs: Double?
    public let audioBridging: Bool?
    /// True when the video is decoding in SOFTWARE (no VideoToolbox decoder for this codec). Distinguishes
    /// the two ways a picture freezes: bytes not arriving (a network/link problem, which reconnecting can
    /// fix) versus frames not decoding fast enough (which it cannot). nil when the backend can't report it.
    public let softwareDecode: Bool?
    /// Session-cumulative engine-reported buffer stalls, when the backend exposes that counter.
    public let underruns: Int?
    /// Bytes pulled from the ORIGIN this session, on every decode path (AetherEngine's `demuxerBytesFetched`).
    /// Unlike `throughputMbps`, which on the native path measures the engine's own loopback, this is about the
    /// link to the source. nil when the backend can't report it.
    public let originBytes: Int64?
    /// The mean bitrate of everything played this session: played bytes over media seconds (AetherEngine's
    /// `averageBitrateMbps`). The release's real bitrate, where its listed size can be wrong. nil until something
    /// was played.
    public let playedBitrateMbps: Double?
    public init(engine: String, bitrateMbps: Double? = nil, throughputMbps: Double? = nil,
                bufferSeconds: Double? = nil, droppedFrames: Int? = nil, producerRestarts: Int? = nil,
                avSyncGapMs: Double? = nil, audioBridging: Bool? = nil, softwareDecode: Bool? = nil,
                underruns: Int? = nil, originBytes: Int64? = nil, playedBitrateMbps: Double? = nil) {
        self.engine = engine
        self.bitrateMbps = bitrateMbps
        self.throughputMbps = throughputMbps
        self.bufferSeconds = bufferSeconds
        self.droppedFrames = droppedFrames
        self.producerRestarts = producerRestarts
        self.avSyncGapMs = avSyncGapMs
        self.audioBridging = audioBridging
        self.softwareDecode = softwareDecode
        self.underruns = underruns
        self.originBytes = originBytes
        self.playedBitrateMbps = playedBitrateMbps
    }
}

/// One audio/subtitle track option.
public struct MediaTrack: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable { case audio, subtitle }
    public let id: Int
    public let kind: Kind
    /// The container's own name for the track (its `title` tag, or AVFoundation's display name). The track menu
    /// shows it only where it adds something beyond the language (`TrackMenuPresentation`).
    public let label: String
    public let languageCode: String?
    /// The demuxer's codec name (`eac3`, `hdmv_pgs_subtitle`); empty where the engine does not say.
    public let codec: String
    public let isForced: Bool
    public let isHearingImpaired: Bool
    public let isCommentary: Bool
    public let isDefault: Bool
    public let isBitmapSubtitle: Bool
    public let isAtmos: Bool
    public let channels: Int
    public init(id: Int, kind: Kind, label: String, languageCode: String?, codec: String = "",
                isForced: Bool = false, isHearingImpaired: Bool = false,
                isCommentary: Bool = false, isDefault: Bool = false,
                isBitmapSubtitle: Bool = false, isAtmos: Bool = false, channels: Int = 0) {
        self.id = id
        self.kind = kind
        self.label = label
        self.languageCode = languageCode
        self.codec = codec
        self.isForced = isForced
        self.isHearingImpaired = isHearingImpaired
        self.isCommentary = isCommentary
        self.isDefault = isDefault
        self.isBitmapSubtitle = isBitmapSubtitle
        self.isAtmos = isAtmos
        self.channels = channels
    }
}

/// One coherent engine-published track inventory. Some engines finish loading before asynchronous media selection
/// discovery has populated these arrays, so consumers must observe replacements rather than freeze the load-time
/// snapshot. A single value keeps audio-dependent subtitle policy from seeing mismatched generations.
public struct PlayerTrackInventory: Sendable, Equatable {
    public let audio: [MediaTrack]
    public let subtitles: [MediaTrack]

    public init(audio: [MediaTrack], subtitles: [MediaTrack]) {
        self.audio = audio
        self.subtitles = subtitles
    }
}

/// Bounded result of rebuilding a playback pipeline after the app returns from the background. Backends keep
/// raw engine errors private; the host records only whether recovery completed.
public enum PlaybackReopenOutcome: Sendable, Equatable {
    case reopened
    case failed
}

/// The single playback seam (TESTING §1). AVPlayer + AetherEngine adapters conform; a
/// `FakePlayerBackend` drives player-dependent logic (resume/scrobble/Up-Next)
/// deterministically. Progress is a closure/AsyncStream, never a raw observer token.
public protocol PlayerBackend: AnyObject, Sendable {
    var kind: EngineKind { get }
    var state: PlaybackState { get }

    /// A stream of progress ticks for the current item.
    func progress() -> AsyncStream<PlaybackProgress>

    /// Begin loading `url`, sending `headers` with the request (debrid `proxyHeaders`, V2-03;
    /// nil for none). Returns `false` if the media couldn't even be opened (e.g. a malformed
    /// URL) so the caller can fall back synchronously WITHOUT calling `play()` on dead media.
    /// `true` means loading started (playability may still fail async).
    @discardableResult
    func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool
    func play()
    func pause()
    func stop()
    func seek(to time: TimeInterval) async

    var audioTracks: [MediaTrack] { get }
    var subtitleTracks: [MediaTrack] { get }
    /// Emits the current inventory and later engine-published replacements for this loaded source.
    func trackInventories() -> AsyncStream<PlayerTrackInventory>
    func selectTrack(_ track: MediaTrack)
    /// Disable the backend's selected subtitle. Backends without switchable subtitles use the default no-op.
    func clearSubtitle()

    /// A health snapshot for diagnostic logging, or nil if the backend doesn't measure it.
    func telemetry() -> PlaybackTelemetry?
    /// Why playback isn't advancing, live — read every watchdog tick, not sampled like telemetry.
    /// nil when the backend can't report it.
    var stall: PlaybackStall? { get }
    /// Whether a frame has actually reached the screen. The only honest answer to "is this stream really
    /// playing" — a backend reports `.playing` optimistically, and a duration arrives from the probe long
    /// before a picture does. nil when the backend can't report it, leaving the caller to infer.
    var hasRenderedFirstFrame: Bool? { get }
    /// The backend is rebuilding this session on another decode path and has no picture from it yet. What the
    /// platform's own player shows meanwhile is its failure for the path being left, so the caller covers it.
    var isSwitchingDecoder: Bool { get }
    /// Re-lock audio to video at the current position (a reload/re-seek) — the manual audio-menu action
    /// and the automatic recovery when telemetry reports sustained A/V drift.
    @discardableResult
    func resync() async -> PlayerResyncOutcome
    /// Why the current source failed, when the backend can classify it; nil when it can't (or hasn't failed).
    var failure: PlaybackFailure? { get }
    /// Rebuild, paused at the same position, a pipeline the platform made the backend release while the app was in
    /// the background. A backend that keeps its pipeline across the background does nothing.
    func reopenAfterBackground() async -> PlaybackReopenOutcome
    /// Whether a load started after `since` has made its own display-criteria decision, so criteria Den wrote
    /// before it (`DisplayCriteriaPreset`) are now the backend's to keep or clear. False for a backend that
    /// never writes criteria.
    func decidedDisplayCriteria(since: ContinuousClock.Instant) -> Bool
}

/// Defaults so a backend (or the test fake) that doesn't measure telemetry / support resync still conforms.
public extension PlayerBackend {
    /// Backends whose load boundary already owns complete media selection still provide one coherent snapshot.
    func trackInventories() -> AsyncStream<PlayerTrackInventory> {
        let inventory = PlayerTrackInventory(audio: audioTracks, subtitles: subtitleTracks)
        return AsyncStream { continuation in
            continuation.yield(inventory)
            continuation.finish()
        }
    }
    func clearSubtitle() {}
    func telemetry() -> PlaybackTelemetry? { nil }
    var stall: PlaybackStall? { nil }
    var hasRenderedFirstFrame: Bool? { nil }
    var isSwitchingDecoder: Bool { false }
    func resync() async -> PlayerResyncOutcome { .succeeded }
    var failure: PlaybackFailure? { nil }
    func reopenAfterBackground() async -> PlaybackReopenOutcome { .reopened }
    func decidedDisplayCriteria(since: ContinuousClock.Instant) -> Bool { false }
}
