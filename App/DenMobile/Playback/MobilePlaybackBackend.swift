import AetherEngine
@preconcurrency import AVFoundation
import Combine
import DenKit
import Foundation

/// Adapts the shared AetherEngine core to the native iPhone/iPad SwiftUI host.
@MainActor
final class MobileAetherBackend: @preconcurrency MobilePlayerBackendSeam, @unchecked Sendable {
    let kind = EngineKind.universal
    let engine: AetherEngine
    private let failureInfo: @MainActor () -> PlaybackErrorInfo?
    private let loadOverride: (@MainActor (URL, [String: String]?, TimeInterval) async -> Bool)?
    let systemPlayback: DenSystemPlaybackOwner
    private var continuation: AsyncStream<MobilePlaybackProgress>.Continuation?
    private var pollTask: Task<Void, Never>?
    /// The software-path rebuild in progress for this exact load (`MobileAetherBackend+DecoderSwitch`).
    var decoderSwitch = DecoderSwitchPresentation()
    var escalations: AnyCancellable?
    var preferredAudioLanguages: [String] = []
    var preferredSubtitleLanguages: [String] = []
    /// The forward window for this load (`PlaybackSession.readAheadSegments`).
    var forwardBufferSegments = DenAetherLoadOptions.forwardBufferSegments

    init() throws {
        let engine = try AetherEngine()
        self.engine = engine
        systemPlayback = DenSystemPlaybackOwner(engine: engine)
        failureInfo = { engine.errorInfo }
        loadOverride = nil
    }

    /// Test composition seam over the real production adapter. Tests feed AetherEngine's public typed outcome,
    /// not a second Den-only failure model, and still exercise both forwarding layers and session arbitration.
    init(
        engine: AetherEngine,
        failureInfo: @escaping @MainActor () -> PlaybackErrorInfo?,
        load: @escaping @MainActor (URL, [String: String]?, TimeInterval) async -> Bool
    ) {
        self.engine = engine
        systemPlayback = DenSystemPlaybackOwner(engine: engine)
        self.failureInfo = failureInfo
        loadOverride = load
    }

    var state: MobilePlaybackState {
        switch engine.state {
        case .idle: .idle
        case .loading: .loading
        case .playing: .playing
        case .paused: .paused
        case .seeking: .buffering
        case .ended: .ended
        case .error(let message): .failed(message)
        }
    }

    /// Keep the touch player on the same typed engine-failure contract as tvOS. Without this adapter the
    /// protocol default is nil, so managed-ticket 401/403/410/429/503 and transport failures are flattened
    /// into an unclassified release failure before `MobileNativePlayerSession` can choose bounded recovery.
    var failure: PlaybackFailure? {
        failureInfo().map {
            PlaybackFailure(kind: $0.kind.rawValue, code: $0.underlyingCode, domain: $0.underlyingDomain)
        }
    }

    func progress() -> AsyncStream<MobilePlaybackProgress> {
        AsyncStream { continuation in
            self.continuation = continuation
            pollTask?.cancel()
            pollTask = Task { [weak self] in
                while let self, !Task.isCancelled {
                    let duration = DenAetherDuration.resolved(
                        engine: self.engine.duration, item: self.engine.currentAVPlayer?.currentItem?.duration)
                    continuation.yield(.init(time: self.engine.currentTime, duration: duration))
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.pollTask?.cancel() }
            }
        }
    }

    @discardableResult
    func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool {
        beginDecoderSwitchSession()
        if let loadOverride { return await loadOverride(url, headers, startAt) }
        do {
            let channels = AVAudioSession.sharedInstance().maximumOutputNumberOfChannels
            let bridge: AudioBridgeMode = channels >= 8 ? .lossless : .surroundCompat
            let options = DenAetherLoadOptions.make(
                headers: headers,
                bridge: bridge,
                preferredAudioLanguages: preferredAudioLanguages,
                preferredSubtitleLanguages: preferredSubtitleLanguages,
                progressiveSegments: true,
                forwardBufferSegments: forwardBufferSegments
            )
            _ = try await engine.load(url: url, startPosition: startAt, options: options)
            return true
        } catch is CancellationError {
            return false
        } catch {
            DenLog.shared.error(.player,
                "mobile Aether open failed [\(url.scheme ?? "?")://\(url.host ?? "?")]: "
                + "\((error as NSError).domain)#\((error as NSError).code) \(error.localizedDescription)")
            return false
        }
    }

    func play() { engine.play() }
    func pause() { engine.pause() }
    /// Phase one of dismissal: silence transport and sever progress delivery without asking AVFoundation to
    /// synchronously unload its item. `engine.stop()` is retired after the cover transition instead.
    func prepareForRetirement() {
        endDecoderSwitchSession()
        systemPlayback.stop()
        engine.pause()
        pollTask?.cancel()
        pollTask = nil
        continuation?.finish()
        continuation = nil
    }
    func stop() {
        endDecoderSwitchSession()
        systemPlayback.stop()
        pollTask?.cancel()
        pollTask = nil
        continuation?.finish()
        continuation = nil
        engine.stop()
    }
    func seek(to time: TimeInterval) async { await engine.seek(to: time) }

    var audioTracks: [MobileMediaTrack] { engine.audioTracks.map { track($0, kind: .audio) } }
    var subtitleTracks: [MobileMediaTrack] { engine.subtitleTracks.map { track($0, kind: .subtitle) } }
    func trackInventories() -> AsyncStream<PlayerTrackInventory> {
        AsyncStream { continuation in
            let subscription = InventorySubscription()
            subscription.cancellable = engine.$audioTracks.combineLatest(engine.$subtitleTracks)
                .sink { [weak self] audio, subtitles in
                    guard let self else { return }
                    continuation.yield(.init(
                        audio: audio.map { self.track($0, kind: .audio) },
                        subtitles: subtitles.map { self.track($0, kind: .subtitle) }
                    ))
                }
            continuation.onTermination = { _ in subscription.cancellable?.cancel() }
        }
    }
    func selectTrack(_ track: MobileMediaTrack) {
        switch track.kind {
        case .audio: engine.selectAudioTrack(index: track.id)
        case .subtitle: engine.selectSubtitleTrack(index: track.id)
        }
    }
    func clearSubtitle() { engine.clearSubtitle() }
    /// Reopen the source at the current position: the stall ladder's in-place reload, as on Apple TV.
    func resync() async -> PlayerResyncOutcome {
        do {
            try await engine.reloadAtCurrentPosition()
            return .succeeded
        } catch is CancellationError {
            return .cancelled
        } catch {
            DenLog.shared.error(.player, "mobile reload failed: \((error as NSError).domain)#\((error as NSError).code)")
            if case .error = engine.state { return .failed(terminal: true) }
            return .failed(terminal: false)
        }
    }
    var hasRenderedFirstFrame: Bool? { engine.hasFirstFrameReadyForDisplay }
    var stall: PlaybackStall? {
        switch engine.playbackPhase {
        case .seeking: .seeking
        case .rebuffering: .rebuffering
        case .stalled: .reconnecting
        case .playing, .paused, .ended: PlaybackStall.none
        case .idle, .loading, .error: nil
        }
    }
    func telemetry() -> PlaybackTelemetry? {
        engine.liveTelemetry.map { Self.telemetry($0, softwareDecode: engine.videoRoute == .software, remoteBypass: engine.videoRoute == .remoteBypass) }
    }
    static func telemetry(_ value: LiveTelemetry, softwareDecode: Bool, remoteBypass: Bool = false) -> PlaybackTelemetry {
        return PlaybackTelemetry(
            engine: "AetherEngine", bitrateMbps: value.instantBitrateMbps ?? value.averageBitrateMbps,
            throughputMbps: value.networkThroughputMbps,
            // Software's decoded display cushion is explicitly not a compressed-media buffer; do not relabel it.
            bufferSeconds: value.forwardBufferSeconds,
            droppedFrames: value.droppedFrameCount, producerRestarts: value.producerRestartCount,
            avSyncGapMs: value.avSyncGapMs, audioBridging: value.audioBridgeLiveBytes > 0,
            softwareDecode: softwareDecode, originBytes: remoteBypass ? nil : value.demuxerBytesFetched,
            playedBitrateMbps: value.averageBitrateMbps
        )
    }

    private func track(_ value: TrackInfo, kind: MobileMediaTrack.Kind) -> MobileMediaTrack {
        MobileMediaTrack(
            id: value.id, kind: kind, label: value.name, languageCode: value.language, codec: value.codec,
            isForced: value.isForced, isHearingImpaired: value.isHearingImpaired,
            isCommentary: value.isCommentary, isDefault: value.isDefault,
            isBitmapSubtitle: TrackMenuPresentation.isBitmapSubtitle(codec: value.codec),
            isAtmos: value.isAtmos, channels: value.channels
        )
    }

    private final class InventorySubscription: @unchecked Sendable {
        var cancellable: AnyCancellable?
    }
}

/// Process-level ownership ledger for backends that have successfully opened and have not completed retirement.
/// An injectable ledger keeps lifecycle tests isolated while production sessions share one count.
@MainActor
final class MobilePlaybackInstanceRegistry {
    static let shared = MobilePlaybackInstanceRegistry()
    private var opened: Set<UUID> = []

    var count: Int { opened.count }
    func markOpened(_ id: UUID) { opened.insert(id) }
    func markClosed(_ id: UUID) { opened.remove(id) }
}

/// Stable object observed by the session and player view. It swaps the implementation only between release
/// attempts, never while one is active, so fallback can move from a native stream to a universal one safely.
@MainActor
final class MobilePlaybackBackend {
    private struct LoadOwnership: Equatable {
        let generation: UInt64
        let implementation: ObjectIdentifier
    }

    private let instanceID = UUID()
    private let instanceRegistry: MobilePlaybackInstanceRegistry
    private(set) var implementation: any MobilePlayerBackendSeam
    private(set) var aether: MobileAetherBackend?
    private var nativePlayer: AVPlayer
    private var endGeneration: UInt64 = 0
    private var nextLoadGeneration: UInt64 = 0
    private var loadOwnership: LoadOwnership?
    private var sawEnded = false
    private let replacementFactory: (@MainActor (StreamCandidate) -> (any MobilePlayerBackendSeam)?)?
    /// A platform adapter can expose timed text without teaching the session about its player implementation.
    /// Production Aether playback uses the engine below; focused mobile tests inject the same time-based seam.
    private let subtitleTextProvider: (@MainActor (TimeInterval) -> String?)?
    /// Same seam for the origin byte counter, so the delivery measurement is testable without a real engine.
    private let sourceBytesProvider: (@MainActor () -> Int64?)?

    init(
        implementation: any MobilePlayerBackendSeam = AVPlayerBackend(),
        replacementFactory: (@MainActor (StreamCandidate) -> (any MobilePlayerBackendSeam)?)? = nil,
        subtitleTextProvider: (@MainActor (TimeInterval) -> String?)? = nil,
        sourceBytesProvider: (@MainActor () -> Int64?)? = nil,
        instanceRegistry: MobilePlaybackInstanceRegistry = .shared
    ) {
        self.implementation = implementation
        self.replacementFactory = replacementFactory
        self.subtitleTextProvider = subtitleTextProvider
        self.sourceBytesProvider = sourceBytesProvider
        self.instanceRegistry = instanceRegistry
        nativePlayer = (implementation as? AVPlayerBackend)?.player ?? AVPlayer()
    }

    var aetherEngine: AetherEngine? { aether?.engine }
    var systemPlayback: DenSystemPlaybackOwner? { aether?.systemPlayback }
    var player: AVPlayer { aether?.engine.currentAVPlayer ?? nativePlayer }
    /// The player to coordinate with SharePlay: every `AVPlayer` AetherEngine publishes as it changes decode path
    /// (nil while it renders through its own software pipeline), or the fixed native player.
    var playerUpdates: AnyPublisher<AVPlayer?, Never> {
        guard let engine = aether?.engine else { return Just<AVPlayer?>(nativePlayer).eraseToAnyPublisher() }
        return engine.$currentAVPlayer.receive(on: DispatchQueue.main).eraseToAnyPublisher()
    }
    static func playbackEngine(for _: StreamCandidate) -> EngineKind { .universal }
    var state: MobilePlaybackState {
        let value = implementation.state
        if value == .ended, !sawEnded { sawEnded = true; endGeneration &+= 1 }
        if value != .ended { sawEnded = false }
        return value
    }
    var completionGeneration: UInt64 { endGeneration }
    var failure: PlaybackFailure? { implementation.failure }
    var duration: Double? {
        if let native = implementation as? AVPlayerBackend { return native.player.currentItem?.duration.seconds }
        return aether.map {
            DenAetherDuration.resolved(engine: $0.engine.duration, item: $0.engine.currentAVPlayer?.currentItem?.duration)
        }
    }

    func configure(
        for candidate: StreamCandidate,
        preferredAudioLanguages: [String] = [],
        preferredSubtitleLanguages: [String] = [],
        forwardBufferSegments: Int = DenAetherLoadOptions.forwardBufferSegments
    ) -> Bool {
        loadOwnership = nil
        implementation.stop()
        instanceRegistry.markClosed(instanceID)
        sawEnded = false
        if let replacementFactory {
            guard let replacement = replacementFactory(candidate) else { return false }
            implementation = replacement
            aether = replacement as? MobileAetherBackend
            aether?.preferredAudioLanguages = preferredAudioLanguages
            aether?.preferredSubtitleLanguages = preferredSubtitleLanguages
            aether?.forwardBufferSegments = forwardBufferSegments
            nativePlayer = (replacement as? AVPlayerBackend)?.player ?? AVPlayer()
            return true
        }
        precondition(Self.playbackEngine(for: candidate) == .universal)
        do {
            let universal = try MobileAetherBackend()
            universal.preferredAudioLanguages = preferredAudioLanguages
            universal.preferredSubtitleLanguages = preferredSubtitleLanguages
            universal.forwardBufferSegments = forwardBufferSegments
            implementation = universal
            aether = universal
            nativePlayer = AVPlayer()
            return true
        } catch {
            DenLog.shared.error(.player, "mobile Aether initialization failed: \(error.localizedDescription)")
            return false
        }
    }

    func progress() -> AsyncStream<MobilePlaybackProgress> { implementation.progress() }
    func load(url: URL, headers: [String: String]?, startAt: TimeInterval, route: Bool = true) async -> Bool {
        // The shared session's address: the reachable route Den selected, with its own headers, exactly what the
        // ticket admission asked (`PlaybackSession.route`). Hearth delivery URLs are already authorized and routed.
        let routed = route ? PlaybackSession.route(url, headers: headers) : (url: url, headers: headers)
        nextLoadGeneration &+= 1
        let loadingImplementation = implementation
        let ownership = LoadOwnership(
            generation: nextLoadGeneration, implementation: ObjectIdentifier(loadingImplementation)
        )
        loadOwnership = ownership
        let opened = await loadingImplementation.load(url: routed.url, headers: routed.headers, startAt: startAt)
        guard loadOwnership == ownership,
              ObjectIdentifier(implementation) == ownership.implementation else {
            // A cancellation-insensitive engine may report success after configure/stop/retirement transferred
            // ownership. Stop that stale open unless a newer load now owns the same implementation; stopping a
            // reused seam here would tear down the newer candidate instead.
            if opened, loadOwnership?.implementation != ownership.implementation {
                loadingImplementation.stop()
            }
            return false
        }
        guard opened else {
            loadOwnership = nil
            return false
        }
        instanceRegistry.markOpened(instanceID)
        return true
    }
    func play() { implementation.play() }
    func pause() { implementation.pause() }
    func prepareForRetirement() {
        if let aether { aether.prepareForRetirement() } else { implementation.pause() }
    }
    /// AVPlayer's nil-item barrier is safe once this session-owned backend is paused and detached from progress.
    /// Run that barrier on the retirement queue, then perform Aether's remaining actor-bound bookkeeping on main.
    func retirementPlan() -> (detach: @Sendable () -> Void, finalize: @MainActor @Sendable () -> Void) {
        prepareForRetirement()
        let retiredPlayer = aether?.engine.currentAVPlayer ?? (implementation as? AVPlayerBackend)?.player
        let retiredImplementation = implementation
        let retiredOwnership = loadOwnership
        return (
            detach: { retiredPlayer?.replaceCurrentItem(with: nil) },
            finalize: { self.finalizeRetirement(retiredImplementation, ownership: retiredOwnership) }
        )
    }
    func stop() {
        loadOwnership = nil
        implementation.stop()
        instanceRegistry.markClosed(instanceID)
    }

    private func finalizeRetirement(
        _ retiredImplementation: any MobilePlayerBackendSeam, ownership retiredOwnership: LoadOwnership?
    ) {
        let retiredID = ObjectIdentifier(retiredImplementation)
        let closesCurrentOwnership = ObjectIdentifier(implementation) == retiredID
            && loadOwnership == retiredOwnership
        if closesCurrentOwnership {
            loadOwnership = nil
            retiredImplementation.stop()
            instanceRegistry.markClosed(instanceID)
        } else if loadOwnership?.implementation != retiredID {
            // The wrapper moved to another implementation (or was already stopped). Retire only the captured one;
            // a newer load on the same reusable seam owns its transport and must not be stopped by this old plan.
            retiredImplementation.stop()
        }
    }
    func seek(to time: TimeInterval) async { await implementation.seek(to: time) }
    var audioTracks: [MobileMediaTrack] { implementation.audioTracks }
    var subtitleTracks: [MobileMediaTrack] { implementation.subtitleTracks }
    func trackInventories() -> AsyncStream<PlayerTrackInventory> { implementation.trackInventories() }
    func selectTrack(_ track: MobileMediaTrack) { implementation.selectTrack(track) }
    func clearSubtitle() { implementation.clearSubtitle() }
    /// Route Hearth sidecars on Den's own service hosts (so away-from-home Access/member headers attach),
    /// while leaving third-party CDN URLs untouched.
    func selectHearthSidecar(_ url: URL) {
        if OriginRoutes.shared.isDenService(url) {
            let (routedURL, routedHeaders) = OriginRoutes.shared.routed(url)
            var headers = routedHeaders ?? [:]
            headers["X-Request-Id"] = UUID().uuidString
            aether?.engine.selectSidecarSubtitle(url: routedURL, httpHeaders: headers)
        } else {
            aether?.engine.selectSidecarSubtitle(url: url, httpHeaders: [:])
        }
    }
    var hasRenderedFirstFrame: Bool? { implementation.hasRenderedFirstFrame }
    var isSwitchingDecoder: Bool { implementation.isSwitchingDecoder }
    var stall: PlaybackStall? { implementation.stall }
    func telemetry() -> PlaybackTelemetry? { implementation.telemetry() }
    @discardableResult
    func resync() async -> PlayerResyncOutcome { await implementation.resync() }
    var appPlaybackInstanceCount: UInt32 {
        min(UInt32(clamping: instanceRegistry.count), PerformanceAudit.WireBound.appPlaybackInstances)
    }
    /// Bytes this source's engine pulled from the ORIGIN (`LiveTelemetry.demuxerBytesFetched`), on both decode
    /// paths. Not `networkThroughputMbps`, which on the native path is AVPlayer reading the engine's loopback.
    /// nil before the engine's first telemetry sample, or with no engine.
    var sourceBytesFetched: Int64? {
        if let sourceBytesProvider { return sourceBytesProvider() }
        return aether?.engine.videoRoute == .remoteBypass ? nil : aether?.engine.liveTelemetry?.demuxerBytesFetched
    }
    func subtitleText(at time: TimeInterval) -> String? {
        if let subtitleTextProvider { return subtitleTextProvider(time) }
        guard let aether else { return nil }
        return aether.engine.subtitleCues.first { $0.startTime <= time && time < $0.endTime }?.text
    }
}

/// Session aggregation over bounded lifecycle health snapshots. It owns no timer or observer; the player supplies
/// first-frame/end snapshots plus a low-frequency read from its existing state monitor. Missing facts remain missing.
struct MobilePlaybackHealthAccumulator {
    private var sampledMinimumBuffer: Double?
    private var droppedFrames: Int?
    private var decode: PerformanceAudit.Decode?
    private var engineUnderruns: Int?
    private var inferredUnderruns = 0
    private var rebuffering = false
    private var rebufferStartedAt: Duration?
    private var rebufferDuration: Duration = .zero

    mutating func sample(_ telemetry: PlaybackTelemetry?, stall: PlaybackStall?, at elapsed: Duration) {
        if let buffer = telemetry?.bufferSeconds, buffer.isFinite, buffer >= 0 {
            sampledMinimumBuffer = sampledMinimumBuffer.map { min($0, buffer) } ?? buffer
        }
        if let dropped = telemetry?.droppedFrames, dropped >= 0 {
            droppedFrames = max(droppedFrames ?? 0, dropped)
        }
        if let software = telemetry?.softwareDecode { decode = software ? .software : .hardware }
        if let underruns = telemetry?.underruns, underruns >= 0 {
            engineUnderruns = max(engineUnderruns ?? 0, underruns)
        }

        let isRebuffering = stall == .rebuffering
        if isRebuffering && !rebuffering {
            inferredUnderruns += 1
            rebufferStartedAt = elapsed
        } else if !isRebuffering, rebuffering, let started = rebufferStartedAt {
            rebufferDuration += elapsed - started
            rebufferStartedAt = nil
        }
        rebuffering = isRebuffering
    }

    func facts(at elapsed: Duration, appPlaybackInstances: UInt32) -> PerformanceAudit.Playback {
        var facts = PerformanceAudit.Playback()
        facts.decode = decode
        facts.appPlaybackInstances = min(appPlaybackInstances, PerformanceAudit.WireBound.appPlaybackInstances)
        if let sampledMinimumBuffer {
            facts.sampledMinBufferMs = min(
                UInt32(clamping: Perf.milliseconds(.seconds(sampledMinimumBuffer))),
                PerformanceAudit.WireBound.durationMs
            )
        }
        if let droppedFrames {
            facts.droppedFrames = min(
                UInt32(clamping: droppedFrames), PerformanceAudit.WireBound.droppedFrames
            )
        }
        if let engineUnderruns {
            facts.underruns = min(UInt32(clamping: engineUnderruns), PerformanceAudit.WireBound.eventCounter)
        } else if inferredUnderruns > 0 {
            facts.underruns = min(UInt32(clamping: inferredUnderruns), PerformanceAudit.WireBound.eventCounter)
        }
        var total = rebufferDuration
        if rebuffering, let started = rebufferStartedAt { total += elapsed - started }
        if total > .zero {
            facts.rebufferMs = min(
                UInt32(clamping: Perf.milliseconds(total)), PerformanceAudit.WireBound.networkDurationMs
            )
        }
        return facts
    }
}
