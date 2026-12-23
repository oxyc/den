@preconcurrency import AVFoundation
import Foundation
import Synchronization

/// `AVPlayer` adapter (M2-02) — the engine for HLS/MP4/HEVC + true Dolby Vision/Atmos
/// (SPEC). AVFoundation is platform-portable, so this is integration-tested headless
/// under `swift test` on macOS (progress via a periodic observer on a private queue —
/// no main-runloop dependency). The app renders `player` via an `AVPlayerLayer`.
public final class AVPlayerBackend: NSObject, PlayerBackend, @unchecked Sendable {
    public let kind = EngineKind.avPlayer
    public let player = AVPlayer()

    private let observerQueue = DispatchQueue(label: "fi.oxy.den.avplayer.progress")
    private let continuationBox = Mutex<AsyncStream<PlaybackProgress>.Continuation?>(nil)
    // Observer token + a stopped flag, behind a Mutex. `load` is async (suspends at seek)
    // and `stop`/dealloc can run during that gap — backing out of a slow stream mid-load is
    // the most common path — so all token access is locked, never raced.
    private let observer = Mutex<ObserverState>(.init())
    private let selections = Mutex<MediaSelections>(.init())
    private let headerLoader = Mutex<AVHeaderResourceLoader?>(nil)

    private struct ObserverState: @unchecked Sendable {
        var token: Any?
        var endToken: Any?
        var stopped = false
        var ended = false
        var generation: UInt64 = 0
        var completionGeneration: UInt64 = 0
    }

    private struct MediaSelections: @unchecked Sendable {
        var audioGroup: AVMediaSelectionGroup?
        var audioOptions: [AVMediaSelectionOption] = []
        var subtitleGroup: AVMediaSelectionGroup?
        var subtitleOptions: [AVMediaSelectionOption] = []
    }

    public override init() {
        super.init()
        player.automaticallyWaitsToMinimizeStalling = true
    }

    public var state: PlaybackState {
        guard let item = player.currentItem else { return .idle }
        if item.status == .failed {
            return .failed(item.error?.localizedDescription ?? "playback failed")
        }
        if observer.withLock({ $0.ended }) { return .ended }
        switch player.timeControlStatus {
        case .playing: return .playing
        case .waitingToPlayAtSpecifiedRate: return .buffering
        case .paused: return item.status == .readyToPlay ? .paused : .loading
        @unknown default: return .idle
        }
    }

    /// Monotonically identifies natural end events for this backend. A consumer can persist each value once while
    /// safely ignoring repeated state polls; replaying the same item produces a new value at its next natural end.
    public var completionGeneration: UInt64 {
        observer.withLock { $0.completionGeneration }
    }

    public func progress() -> AsyncStream<PlaybackProgress> {
        AsyncStream { continuation in
            continuation.onTermination = { [weak self] _ in self?.continuationBox.withLock { $0 = nil } }
            continuationBox.withLock { $0 = continuation }
        }
    }

    @discardableResult
    public func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool {
        let loadGeneration = beginLoad()
        selections.withLock { $0 = .init() }
        let (asset, loader) = Self.asset(url: url, headers: headers)
        headerLoader.withLock {
            $0?.invalidate()
            $0 = loader
        }
        let item = AVPlayerItem(asset: asset)
        player.replaceCurrentItem(with: item)
        installEndObserver(for: item, generation: loadGeneration)
        async let audioGroup = try? asset.loadMediaSelectionGroup(for: .audible)
        async let subtitleGroup = try? asset.loadMediaSelectionGroup(for: .legible)
        let loadedAudio = await audioGroup
        let loadedSubtitles = await subtitleGroup
        guard isCurrent(item, generation: loadGeneration) else { return false }
        selections.withLock {
            $0.audioGroup = loadedAudio
            $0.audioOptions = loadedAudio?.options ?? []
            $0.subtitleGroup = loadedSubtitles
            $0.subtitleOptions = loadedSubtitles?.options ?? []
        }
        if startAt > 0 { await seek(to: startAt) }   // suspension point — stop() may run here
        guard isCurrent(item, generation: loadGeneration) else { return false }
        installPeriodicObserver(for: item, generation: loadGeneration)
        return true   // AVPlayer opens lazily; a bad URL surfaces via item.status, not here
    }

    private func beginLoad() -> UInt64 {
        observer.withLock { state in
            state.stopped = false
            state.ended = false
            state.generation &+= 1
            if let prior = state.token { player.removeTimeObserver(prior) }
            if let prior = state.endToken { NotificationCenter.default.removeObserver(prior) }
            state.token = nil
            state.endToken = nil
            return state.generation
        }
    }

    private static func asset(url: URL, headers: [String: String]?) -> (AVURLAsset, AVHeaderResourceLoader?) {
        guard let headers, !headers.isEmpty, let wrapped = AVHeaderResourceLoader.wrapping(url) else {
            return (AVURLAsset(url: url), nil)
        }
        let loader = AVHeaderResourceLoader(headers: headers)
        let asset = AVURLAsset(url: wrapped)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "fi.oxy.den.avplayer.resource-loader"))
        return (asset, loader)
    }

    private func isCurrent(_ item: AVPlayerItem, generation: UInt64) -> Bool {
        observer.withLock { !$0.stopped && $0.generation == generation } && player.currentItem === item
    }

    private func installEndObserver(for item: AVPlayerItem, generation: UInt64) {
        let token = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: nil
        ) { [weak self, weak item] _ in
            guard let self, let item, self.markEnded(item, generation: generation) else { return }
            self.emitFinalProgress(for: item)
        }
        observer.withLock { state in
            if state.stopped || state.generation != generation || player.currentItem !== item {
                NotificationCenter.default.removeObserver(token)
            } else {
                state.endToken = token
            }
        }
    }

    private func markEnded(_ item: AVPlayerItem, generation: UInt64) -> Bool {
        observer.withLock { state in
            guard !state.stopped, state.generation == generation,
                  player.currentItem === item else { return false }
            state.ended = true
            state.completionGeneration &+= 1
            return true
        }
    }

    private func emitFinalProgress(for item: AVPlayerItem) {
        let rawDuration = item.duration.seconds
        let duration = rawDuration.isFinite && rawDuration > 0 ? rawDuration : 0
        let rawTime = item.currentTime().seconds
        let time = duration > 0 ? duration : (rawTime.isFinite ? max(0, rawTime) : 0)
        continuationBox.withLock { _ = $0?.yield(PlaybackProgress(time: time, duration: duration)) }
    }

    private func installPeriodicObserver(for item: AVPlayerItem, generation: UInt64) {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        let token = player.addPeriodicTimeObserver(forInterval: interval, queue: observerQueue) { [weak self] time in
            self?.emitProgress(time, generation: generation)
        }
        observer.withLock { state in
            if state.stopped || state.generation != generation || player.currentItem !== item {
                player.removeTimeObserver(token)                 // stop() ran during the gap → discard
            } else {
                if let old = state.token { player.removeTimeObserver(old) } // never leak a prior observer
                state.token = token
            }
        }
    }

    private func emitProgress(_ time: CMTime, generation: UInt64) {
        let rawDuration = player.currentItem?.duration.seconds ?? 0
        let duration = rawDuration.isFinite ? rawDuration : 0
        if time.seconds.isFinite, duration > 0, time.seconds < duration - 0.5 {
            observer.withLock { state in
                if state.generation == generation { state.ended = false }
            }
        }
        continuationBox.withLock {
            _ = $0?.yield(PlaybackProgress(time: time.seconds, duration: duration))
        }
    }

    public func play() { player.play() }
    public func pause() { player.pause() }

    /// AVFoundation's bounded, current-item health surface. Access-log counters are session cumulative; buffer
    /// depth is a point-in-time value. AVPlayer does not expose its hardware/software decode choice.
    public func telemetry() -> PlaybackTelemetry? {
        guard let item = player.currentItem else { return nil }
        let events = item.accessLog()?.events ?? []
        let current = item.currentTime().seconds
        let buffer = item.loadedTimeRanges.compactMap { value -> Double? in
            let range = value.timeRangeValue
            let start = range.start.seconds
            let end = range.end.seconds
            guard start.isFinite, end.isFinite, current.isFinite, start <= current, current <= end else { return nil }
            return max(0, end - current)
        }.max()
        let dropped = events.isEmpty ? nil : events.reduce(0) { $0 + max(0, $1.numberOfDroppedVideoFrames) }
        let stalls = events.isEmpty ? nil : events.reduce(0) { $0 + max(0, $1.numberOfStalls) }
        return PlaybackTelemetry(
            engine: "AVPlayer", bitrateMbps: events.last.map { $0.indicatedBitrate / 1_000_000 },
            throughputMbps: events.last.map { $0.observedBitrate / 1_000_000 }, bufferSeconds: buffer,
            droppedFrames: dropped, underruns: stalls
        )
    }

    public func stop() {
        player.pause()
        observer.withLock { state in
            state.stopped = true
            state.ended = false
            state.generation &+= 1
            if let token = state.token { self.player.removeTimeObserver(token); state.token = nil }
            if let token = state.endToken { NotificationCenter.default.removeObserver(token); state.endToken = nil }
        }
        // Take the continuation out under the lock, then finish() OUTSIDE it: finish()
        // synchronously runs `onTermination`, which also locks `continuationBox` — doing it
        // inside the lock re-enters the non-recursive Mutex (os_unfair_lock recursive abort).
        let continuation = continuationBox.withLock { box -> AsyncStream<PlaybackProgress>.Continuation? in
            defer { box = nil }
            return box
        }
        continuation?.finish()
        player.replaceCurrentItem(with: nil)
        selections.withLock { $0 = .init() }
        headerLoader.withLock {
            $0?.invalidate()
            $0 = nil
        }
    }

    deinit {
        // Never deallocate with an observer still registered → "deallocated with observer" crash.
        observer.withLock { state in
            if let token = state.token { player.removeTimeObserver(token); state.token = nil }
            if let token = state.endToken { NotificationCenter.default.removeObserver(token); state.endToken = nil }
        }
        headerLoader.withLock { $0?.invalidate() }
    }

    public func seek(to time: TimeInterval) async {
        await player.seek(to: CMTime(seconds: time, preferredTimescale: 600),
                          toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// AVFoundation's media-selection groups back both Den's touch picker and AVPlayerViewController's native
    /// route/track UI. IDs are stable only for this loaded item, exactly like the universal backend's track IDs.
    public var audioTracks: [MediaTrack] {
        selections.withLock { state in
            state.audioOptions.enumerated().map { index, option in
                let label = Self.label(option)
                return MediaTrack(
                    id: index, kind: .audio, label: label,
                    languageCode: option.extendedLanguageTag ?? option.locale?.language.languageCode?.identifier,
                    isCommentary: label.localizedCaseInsensitiveContains("commentary"),
                    isAtmos: label.localizedCaseInsensitiveContains("atmos"),
                    channels: Self.channelCount(in: label)
                )
            }
        }
    }

    private static func channelCount(in label: String) -> Int {
        if label.localizedCaseInsensitiveContains("7.1") { return 8 }
        if label.localizedCaseInsensitiveContains("5.1") { return 6 }
        if label.localizedCaseInsensitiveContains("stereo") { return 2 }
        if label.localizedCaseInsensitiveContains("mono") { return 1 }
        return 0
    }

    public var subtitleTracks: [MediaTrack] {
        selections.withLock { state in
            state.subtitleOptions.enumerated().map { index, option in
                let label = Self.label(option)
                return MediaTrack(
                    id: index, kind: .subtitle, label: label,
                    languageCode: option.extendedLanguageTag ?? option.locale?.language.languageCode?.identifier,
                    isForced: option.hasMediaCharacteristic(.containsOnlyForcedSubtitles),
                    isHearingImpaired: option.hasMediaCharacteristic(.transcribesSpokenDialogForAccessibility)
                        || option.hasMediaCharacteristic(.describesMusicAndSoundForAccessibility),
                    isCommentary: label.localizedCaseInsensitiveContains("commentary")
                )
            }
        }
    }

    public func selectTrack(_ track: MediaTrack) {
        let selection: (AVMediaSelectionOption, AVMediaSelectionGroup)? = selections.withLock { state in
            switch track.kind {
            case .audio:
                guard state.audioOptions.indices.contains(track.id), let group = state.audioGroup else { return nil }
                return (state.audioOptions[track.id], group)
            case .subtitle:
                guard state.subtitleOptions.indices.contains(track.id), let group = state.subtitleGroup else {
                    return nil
                }
                return (state.subtitleOptions[track.id], group)
            }
        }
        guard let selection else { return }
        player.currentItem?.select(selection.0, in: selection.1)
    }

    /// Explicit subtitle Off is a real media-selection operation, not a magic language string.
    public func clearSubtitle() {
        guard let group = selections.withLock({ $0.subtitleGroup }) else { return }
        player.currentItem?.select(nil, in: group)
    }

    private static func label(_ option: AVMediaSelectionOption) -> String {
        let title = option.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        if let locale = option.locale { return locale.localizedString(forLanguageCode: locale.identifier) ?? "Track" }
        return "Track"
    }
}
