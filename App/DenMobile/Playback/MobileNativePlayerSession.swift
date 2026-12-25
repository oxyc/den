import AVFoundation
import Combine
import DenKit
import DenLibraryClient
import Foundation
import Observation
import UIKit
// swiftlint:disable file_length

@MainActor
@Observable
// The session keeps every observable player state behind one authority fence.
// swiftlint:disable:next type_body_length
final class MobileNativePlayerSession: Identifiable {
    struct SubtitleTimingLease: Equatable, Identifiable {
        let id: UUID
        fileprivate let sessionID: UUID
        fileprivate let selectionGeneration: UInt64
        fileprivate let candidateIndex: Int
        let initialOffset: Double
    }

    enum Phase: Equatable { case preparing, playing, paused, retired, failed(String), superseded, authorityLost }

    private enum FinalReceiptOutcome: Equatable {
        case accepted
        case rejected
        case superseded
        case authorityLost

        var accepted: Bool { self == .accepted }
    }

    private enum FinalReceiptDurability {
        case durable
        case needsWrite
        case superseded
        case authorityLost
    }

    private struct FinalReceiptSnapshot: Sendable {
        let progress: PlaybackProgress
        let evidence: PlaybackProgressPersistencePolicy.Evidence
    }

    enum InitialSubtitleSelection: Equatable {
        case automatic
        case off
        case track(Int)
        case external(String)
    }

    struct InitialTrackSelection: Equatable {
        let audioTrackID: Int?
        /// The audio pick was made by a language, which the session keeps for its later loads.
        let keepsAudioLanguage: Bool
        let subtitle: InitialSubtitleSelection
    }

    struct PlaybackViewing: Equatable, Sendable {
        let progress: Double
        let viewing: Int
    }

    struct CompletionFence {
        private(set) var handled: UInt64 = 0

        mutating func claim(_ generation: UInt64) -> Bool {
            guard generation > handled else { return false }
            handled = generation
            return true
        }
    }

    let id: UUID
    let source: MobilePlaybackSource
    let item: MediaItem
    let episode: EpisodeCoord?
    private(set) var nextEpisode: EpisodeCoord?
    let backend: MobilePlaybackBackend
    let requestedStartAt: TimeInterval
    let expectedRuntime: TimeInterval?
    private(set) var phase: Phase = .preparing { didSet { syncHearthHeartbeat() } }
    private(set) var progress = PlaybackProgress(time: 0, duration: 0)
    private(set) var audioTracks: [MediaTrack] = []
    private(set) var subtitleTracks: [MediaTrack] = []
    private(set) var selectedAudioTrackID: Int?
    private(set) var selectedSubtitleTrackID: Int?
    private(set) var subtitlesAreOff = false
    private(set) var activeSkip: SkipSegment?
    private(set) var autoSkipPrompt: AutoSkipPolicy.Prompt?
    private(set) var externalSubtitles: [MobileExternalSubtitle]
    private(set) var selectedExternalSubtitleID: String?
    private(set) var externalSubtitleText: String?
    private(set) var subtitleTimingOffset = 0.0
    private(set) var showsStillWatching = false
    private(set) var failedExternalSubtitle: MobileExternalSubtitle?
    private(set) var pendingExternalSubtitleID: String?
    private(set) var playElsewhereNotice: MobilePlaybackElsewhereNotice?
    private(set) var finalReceiptFailure: String?
    /// Hearth-localized playback health presentation, rendered verbatim and never used for control.
    private(set) var hearthHealthNotice: String?
    /// Latched once the current source shows a frame or moves its playhead. Until then the engine's `.playing`
    /// is only a promise: the player shows that it is still opening rather than a black picture at 0:00.
    private(set) var hasStarted = false
    /// Set when Den moved on from a release by itself, until the next one starts: the opening spinner then says
    /// it is switching rather than leaving the viewer to wonder why it is taking so long.
    private(set) var isSwitchingRelease = false
    /// Aether is rebuilding the current release on its software path and has not displayed that path's first frame.
    private(set) var isSwitchingDecoder = false
    /// The current Hearth source is still preparing (`openHearth`); nil once it delivers, moves on or ends.
    private(set) var preparing: SourceAvailability.Preparing?
    /// Why the session stopped trying (`fail`), so the screen can tell a title nothing could deliver from a
    /// release-level failure.
    private(set) var endReason: PlaybackSession.EndReason?

    /// Whether the title (the series, for an episode) is on the active profile's Watchlist.
    var isInWatchlist: Bool { library.isInWatchlist(item.identifier) }

    var subtitleLoadError: String? {
        failedExternalSubtitle == nil ? nil : "That subtitle couldn’t be loaded."
    }

    var failedExternalSubtitleName: String? {
        guard let subtitle = failedExternalSubtitle else { return nil }
        let language = LanguageCatalog.name(subtitle.language) ?? subtitle.language.uppercased()
        guard let detail = subtitle.detail, !detail.isEmpty else { return language }
        return "\(language) — \(detail)"
    }

    var externalSubtitleRetryAvailable: Bool {
        guard let failedExternalSubtitle else { return false }
        return pendingExternalSubtitleID == nil && transportControlsAvailable
            && externalSubtitles.contains(failedExternalSubtitle)
    }

    var subtitleTimingAvailable: Bool {
        transportControlsAvailable && pendingExternalSubtitleID == nil && !subtitlesAreOff
            && (selectedSubtitleTrackID != nil || selectedExternalSubtitleID != nil)
    }

    private let startAt: TimeInterval
    private let preferences: PairedPlaybackPreferences
    private let state: MobileAppState
    private let library: LibraryModel
    private let context: MobileContentContext
    private let presentation: LibraryModel.PresentationLease?
    private let session: PairedLibrarySession?
    private let metadataAuthorityRevision: Int?
    /// The last viewing identity this session successfully persisted. A replay can enter a new viewing with an
    /// ordinary partial cadence save and later finish at 100%; deriving the final identity from only the launch
    /// record and final fraction would then mistake the prior completed viewing for the active replay.
    private(set) var persistedViewing: PlaybackViewing
    private let onNaturalCompletion: @MainActor @Sendable (String?) async -> Void
    private let onManualNext: @MainActor @Sendable (EpisodeCoord, String?) async -> Void
    private let onPrefetchWindow: @MainActor @Sendable (Bool, String?) -> Void
    private let sharePlay: MobileSharePlayPlayerCoordinating
    /// Keeps this session's engine player coordinated with the group; dropping it ends the coordination.
    @ObservationIgnored private var sharePlayFollow: AnyCancellable?
    @ObservationIgnored private let persistFinalReceipt: MobileFinalReceiptPersistence
    @ObservationIgnored private let persistProgressReceipt: MobileFinalReceiptPersistence
    @ObservationIgnored private let subtitleCapability: MobileSubtitleCapability?
    @ObservationIgnored private let candidates: [MobilePlaybackPlan.Candidate]
    @ObservationIgnored private let hearthPlayback: HearthPlaybackSessionController?
    @ObservationIgnored private let hearthContinuityID: String?
    @ObservationIgnored private let addonVideo: AddonVideoIdentity?
    @ObservationIgnored private let addonIsLive: Bool
    @ObservationIgnored private let onAddonProgress: (
        @MainActor @Sendable (AddonVideoIdentity, Double, Double) async -> Void
    )?
    @ObservationIgnored private let onAddonReceipt: (@MainActor @Sendable (AddonPlaybackReceipt) async -> Void)?
    @ObservationIgnored private var hearthDeliveryURL: URL?
    @ObservationIgnored private var hearthDeliveryExpiresAt: Date?
    @ObservationIgnored private var hearthTracks: HearthPlaybackTracks?
    @ObservationIgnored private var hearthTrackHandles: [Int: String] = [:]
    @ObservationIgnored private var hearthSessionHealthNotice: String?
    @ObservationIgnored private var hearthTransientNoticeTask: Task<Void, Never>?
    @ObservationIgnored private var hearthTransientNoticeGeneration: UInt64 = 0
    @ObservationIgnored private var hearthHeartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var hearthSessionExpired = false
    @ObservationIgnored private var didAutoPickHearthSubtitle = false
    @ObservationIgnored private var appliedHearthSidecarURL: URL?
    @ObservationIgnored var hearthTransientNoticeDuration: Duration = .seconds(4)
    @ObservationIgnored var hearthTrackPollInterval: Duration = .seconds(1)
    /// The ladder, admission, start timeout and end reasons — the same DenKit session tvOS's `PlayerModel` drives.
    /// Unobserved: it takes in every monitor tick; the screen observes what it publishes (`bufferStatus`).
    @ObservationIgnored private var playbackSession: PlaybackSession
    @ObservationIgnored private let loadSkipSegments: MobileCurrentPlaySkipLoad
    @ObservationIgnored private let skipRefreshDelays: [Duration]
    @ObservationIgnored private let availableExternalSubtitles: [MobileExternalSubtitle]
    @ObservationIgnored private var externalSubtitleCues: [TextSubtitleCue] = []
    @ObservationIgnored private var subtitleSelectionGeneration: UInt64 = 0
    @ObservationIgnored private var externalSubtitleLoadTask: Task<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    @ObservationIgnored private var activitySession: AddonPlaybackActivitySession?
    @ObservationIgnored private var activitySetupTask: Task<Void, Never>?
    @ObservationIgnored private var lastEmittedActivityState: AddonActivityProgressState?
    private var trackInventoryTask: Task<Void, Never>?
    private var trackInventoryGeneration: UInt64 = 0
    private var audioSelectionIsExplicit = false
    private var subtitleSelectionIsExplicit = false
    /// The audio language being heard, by the viewer's pick or a language auto-pick. It outlives a release switch
    /// or reload, so the next load opens on it and the auto-pick restores it, as on the Apple TV.
    private(set) var keptAudioLanguage: String?
    /// The current release's audio list as `judgeForeignAudio` last saw it.
    @ObservationIgnored private var foreignAudio = ForeignAudioWatch()
    /// Whether the current release's decoder path has been recorded (`noteDecodePath`).
    private var decodePathNoted = false
    /// Exact-session choice for the next source load. A current-load manual change remains truthful: Den applies
    /// it immediately, while Aether can only reorder AVKit's native rendition table before the next load.
    private(set) var nativeSubtitleLanguagesForNextLoad: [String]
    private var keptSubtitleLanguages: [String]?
    private(set) var subtitleSelectionChangedAfterLoad = false
    private var skipTask: Task<Void, Never>?
    private var skipSegments = SkipSegments.none
    private var autoSkipPolicy = AutoSkipPolicy()
    private var progressSaveCadence = PlaybackProgressPersistencePolicy.Cadence()
    private var progressEvidence = PlaybackProgressPersistencePolicy.Evidence()
    /// Cadence persistence is detached from the progress-loop task so retiring that loop does not cancel a write
    /// after the store accepted it but before this session records the resulting viewing identity. Finalization
    /// waits for this one bounded write before comparing its immutable receipt with durable state.
    private var progressPersistenceTask: Task<Bool, Never>?
    private var progressPersistenceAttempt: UUID?
    private var previousProgressTime: TimeInterval?
    private var finished = false
    private var teardownScheduled = false
    private var completionFence = CompletionFence()
    private var finalReceiptTask: Task<FinalReceiptOutcome, Never>?
    private var finalReceiptAttempt: UUID?
    private var hasFinalReceipt = false
    private var finalReceiptWasNatural = false
    private var finalReceiptProgress: PlaybackProgress?
    private var finalReceiptSnapshot: FinalReceiptSnapshot?
    private var finalReceiptRecoveryTask: Task<Void, Never>?
    private var didReportFinish = false
    private var candidateIndex: Int { playbackSession.index }
    private var audioSessionLease: UUID?
    private var remotePause: RemotePlayPause?
    private let performanceStarted = ContinuousClock.now
    private var reportedFirstFrame = false
    /// The player opening to its first frame, the same interval the TV's player signposts.
    @ObservationIgnored private var firstFrameSpan: Perf.Span? = Perf.begin("play: first frame")
    private var performanceHealth = MobilePlaybackHealthAccumulator()
    private var performanceHealthCadence = MobilePlaybackHealthCadence()
    @ObservationIgnored private var loggedEngineState: MobilePlaybackState?
    @ObservationIgnored private let now: @Sendable () -> ContinuousClock.Instant
    /// When the current source was opened, re-anchored while paused; nil before an open.
    @ObservationIgnored private var openedAt: ContinuousClock.Instant?
    /// Identifies the open in flight; a start-timeout bumps it so the abandoned `load` cannot resume playback.
    @ObservationIgnored private var openAttempt = 0
    /// The mid-playback stall clock, in session seconds: when the playhead last moved, re-anchored while paused,
    /// while the engine serves a seek and on a reload, so none of those counts as frozen (`checkStall`).
    @ObservationIgnored private var lastAdvanceAt: TimeInterval = 0
    @ObservationIgnored private var lastAdvanceTime: TimeInterval = -1
    /// No freeze is judged before this, so a reload's own rebuffer isn't a stall.
    @ObservationIgnored private var stallGraceUntil: TimeInterval = 0
    /// In-place reloads that have finished and re-anchored the stall clock; a test advancing its clock waits on it.
    @ObservationIgnored private(set) var finishedStallReloads = 0
    /// When the engine began reporting a seek, which excuses a frozen picture only for so long.
    @ObservationIgnored private var seekingSince: TimeInterval?
    /// Where the current load started, for the stalled-release memory (`ResumePolicy.neverPlayed`).
    @ObservationIgnored private var loadResumeAt: TimeInterval = 0
    /// Seconds ready while the picture waits, and the origin's rate against the release's while it is short
    /// (`PlaybackSession.bufferStatus`, the same projection tvOS shows). Written only on a change.
    private(set) var bufferStatus: PlaybackSession.BufferStatus?
    /// The instant the session's own clock counts from: the shared session takes time as plain seconds.
    @ObservationIgnored private lazy var clockOrigin = now()
    @ObservationIgnored private let recordDeliveryRate: @Sendable (Double, DeliveryRateStore.Mode) -> Void
    /// Output-only `.playback` sessions already expose AirPlay. Apple's SDK declares `.allowAirPlay` valid only
    /// for `.playAndRecord`; passing it with `.playback` returns `kAudio_ParamError` (-50) on a physical device.
    nonisolated static let audioSessionCategoryOptions: AVAudioSession.CategoryOptions = []

    // swiftlint:disable:next function_body_length
    init(id: UUID = UUID(), plan: MobilePlaybackPlan, item: MediaItem, episode: EpisodeCoord?, startAt: TimeInterval,
         expectedRuntime: TimeInterval? = nil,
         state: MobileAppState, library: LibraryModel, context: MobileContentContext,
         session: PairedLibrarySession?, metadataAuthorityRevision: Int?,
         presentation: LibraryModel.PresentationLease? = nil,
         preferences: PairedPlaybackPreferences, nextEpisode: EpisodeCoord? = nil,
         initialSkipSegments: SkipSegments = .none,
         initialViewing: PlaybackViewing? = nil,
         firstReleaseIsViewers: Bool = false,
         backend: MobilePlaybackBackend = MobilePlaybackBackend(),
         sharePlay: MobileSharePlayPlayerCoordinating = DenSharePlayCenter.shared,
         persistFinalReceipt: @escaping MobileFinalReceiptPersistence = { operation in await operation() },
         persistProgressReceipt: @escaping MobileFinalReceiptPersistence = { operation in await operation() },
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         loadSkipSegments: @escaping MobileCurrentPlaySkipLoad = { state, item, episode, duration in
             await state.skipSegments(for: item, episode: episode, duration: duration)
         },
         skipRefreshDelays: [Duration] = [.seconds(45), .seconds(75)],
         recordDeliveryRate: @escaping @Sendable (Double, DeliveryRateStore.Mode) -> Void = { mbps, mode in
             DeliveryRateStore.record(mbps, mode: mode, network: .init(reachesHome: OriginRoutes.shared.reachesHome))
         },
         onNaturalCompletion: @escaping @MainActor @Sendable (String?) async -> Void = { _ in },
         onManualNext: @escaping @MainActor @Sendable (EpisodeCoord, String?) async -> Void = { _, _ in },
         onPrefetchWindow: @escaping @MainActor @Sendable (Bool, String?) -> Void = { _, _ in }) {
        self.id = id
        source = plan.choice
        self.item = item
        self.episode = episode
        self.nextEpisode = nextEpisode
        self.startAt = startAt
        requestedStartAt = startAt
        self.expectedRuntime = expectedRuntime.flatMap { value in
            value.isFinite && value > 0 ? value : nil
        }
        self.state = state
        self.library = library
        self.context = context
        self.presentation = presentation
        self.session = session
        self.metadataAuthorityRevision = metadataAuthorityRevision
        if let initialViewing {
            persistedViewing = initialViewing
        } else if episode == nil, let record = library.record(item.identifier) {
            persistedViewing = .init(progress: record.progress.value, viewing: record.viewing ?? 0)
        } else {
            persistedViewing = .init(progress: 0, viewing: 0)
        }
        self.preferences = preferences
        skipSegments = initialSkipSegments
        nativeSubtitleLanguagesForNextLoad = Self.nativeSubtitleLanguages(for: preferences)
        self.backend = backend
        self.sharePlay = sharePlay
        self.persistFinalReceipt = persistFinalReceipt
        self.persistProgressReceipt = persistProgressReceipt
        hearthPlayback = plan.hearthPlayback
        hearthContinuityID = plan.hearthContinuityID
        addonVideo = plan.addonVideo
        addonIsLive = plan.addonIsLive
        onAddonProgress = plan.onAddonProgress
        onAddonReceipt = plan.onAddonReceipt
        self.now = now
        self.loadSkipSegments = loadSkipSegments
        self.skipRefreshDelays = skipRefreshDelays
        self.recordDeliveryRate = recordDeliveryRate
        self.onNaturalCompletion = onNaturalCompletion
        self.onManualNext = onManualNext
        self.onPrefetchWindow = onPrefetchWindow
        externalSubtitles = plan.externalSubtitles
        availableExternalSubtitles = plan.externalSubtitles
        subtitleCapability = plan.subtitleCapability
        candidates = plan.candidates
        playbackSession = Self.makePlaybackSession(for: plan, runtime: self.expectedRuntime)
        // A release picked from the list, or the one last played, plays on whatever its audio (`audioUnsuitable`).
        if firstReleaseIsViewers { playbackSession.viewerChosen = [0] }
        configureAudioSession()
        guard let candidate = candidates.first?.stream else {
            phase = .failed(PlaybackSession.EndReason.releaseUnavailable.message)
            return
        }
        playbackTask = Task { [weak self] in await self?.start(candidate: candidate, at: startAt) }
        activitySetupTask = Task { [weak self] in await self?.preparePlaybackActivitySession() }
    }

    /// What the shared session knows about each release before it plays, and what this network has proven able
    /// to deliver (home and away are remembered apart, `DeliveryRateStore.Network`).
    private static func makePlaybackSession(for plan: MobilePlaybackPlan, runtime: TimeInterval?) -> PlaybackSession {
        let network = DeliveryRateStore.Network(reachesHome: OriginRoutes.shared.reachesHome)
        return PlaybackSession(candidates: plan.candidates.map {
            PlaybackSession.Candidate(readiness: $0.readiness,
                                      sizeBytes: $0.sizeBytes, codec: $0.stream.videoCodec?.rawValue,
                                      container: $0.stream.container.rawValue)
        }, runtime: runtime, storedRates: .init(ready: DeliveryRateStore.ceiling(.ready, network: network),
                                                prepared: DeliveryRateStore.ceiling(.prepared, network: network)))
    }

    func select(_ track: MediaTrack) {
        if let handle = hearthTrackHandles[track.id], let hearthPlayback {
            switch track.kind {
            case .audio:
                audioSelectionIsExplicit = true
                keptAudioLanguage = TrackAutoPick.keptLanguage(track.languageCode)
            case .subtitle:
                subtitleSelectionIsExplicit = true
                subtitleSelectionChangedAfterLoad = true
                if let lang = track.languageCode.map({ LanguageCatalog.renditionIdentifier($0) }) {
                    nativeSubtitleLanguagesForNextLoad = [lang]
                    keptSubtitleLanguages = [lang]
                }
            }
            let resumeAt = progress.time.isFinite && progress.time > 0 ? progress.time : nil
            Task { [weak self] in
                guard let self else { return }
                guard let result = try? await hearthPlayback.select(
                    audio: track.kind == .audio ? handle : nil,
                    subtitle: track.kind == .subtitle ? handle : nil,
                    startAt: resumeAt
                ) else { return }
                await self.applyHearthTrackResult(result, controller: hearthPlayback)
            }
            return
        }
        applyTrackSelection(track, explicit: true)
    }

    private func applyTrackSelection(_ track: MediaTrack, explicit: Bool) {
        guard transportControlsAvailable else { return }
        backend.selectTrack(track)
        switch track.kind {
        case .audio:
            selectedAudioTrackID = track.id
            if explicit {
                audioSelectionIsExplicit = true
                keptAudioLanguage = TrackAutoPick.keptLanguage(track.languageCode)
            }
        case .subtitle:
            if explicit {
                subtitleSelectionIsExplicit = true
                subtitleSelectionChangedAfterLoad = true
                nativeSubtitleLanguagesForNextLoad = track.languageCode
                    .map { [LanguageCatalog.renditionIdentifier($0)] } ?? []
                if let lang = nativeSubtitleLanguagesForNextLoad.first { keptSubtitleLanguages = [lang] }
            }
            retireExternalSubtitleLoad()
            selectedSubtitleTrackID = track.id
            subtitlesAreOff = false
            selectedExternalSubtitleID = nil
            externalSubtitleCues = []
            externalSubtitleText = nil
        }
    }

    func turnSubtitlesOff() {
        applySubtitlesOff(explicit: true)
    }

    private func applySubtitlesOff(explicit: Bool) {
        guard transportControlsAvailable else { return }
        if explicit {
            subtitleSelectionIsExplicit = true
            subtitleSelectionChangedAfterLoad = true
            nativeSubtitleLanguagesForNextLoad = []
            keptSubtitleLanguages = []
        }
        retireExternalSubtitleLoad()
        backend.clearSubtitle()
        if explicit, let hearthPlayback, !hearthTrackHandles.isEmpty {
            let resumeAt = progress.time.isFinite && progress.time > 0 ? progress.time : nil
            Task { [weak self] in
                guard let self,
                      let result = try? await hearthPlayback.select(subtitle: "off", startAt: resumeAt) else { return }
                await self.applyHearthTrackResult(result, controller: hearthPlayback)
            }
        }
        selectedSubtitleTrackID = nil
        subtitlesAreOff = true
        selectedExternalSubtitleID = nil
        externalSubtitleCues = []
        externalSubtitleText = nil
    }

    private func applyHearthTrackResult(
        _ initial: HearthPlaybackSessionController.OpenResult?, controller: HearthPlaybackSessionController
    ) async {
        guard var result = initial else { return }
        let expectedCandidate = candidateIndex
        var pollsRemaining = 15
        while !Task.isCancelled, authorityIsCurrent, candidateIndex == expectedCandidate {
            switch result {
            case .delivery(let delivery):
                let unchangedURL = hearthDeliveryURL == delivery.url
                hearthDeliveryURL = delivery.url
                hearthDeliveryExpiresAt = delivery.expiresAt
                await refreshHearthTrackInventory(controller: controller)
                if unchangedURL {
                    applyHearthSubtitleDelivery()
                    return
                }
                reloadHearthDelivery()
                return
            case .external(let action):
                clearTransientHearthNotice()
                await UIApplication.shared.open(action)
                return
            case .failed(let representation):
                showTransientHearthNotice(representation.failure?.displayText ?? "This track is unavailable.")
                return
            case .pending(let representation):
                let message = representation.progressText ?? "Changing track…"
                guard representation.availability == .preparing, pollsRemaining > 0 else {
                    showTransientHearthNotice(representation.progressText ?? "This track is unavailable.")
                    return
                }
                showTransientHearthNotice(message, persistUntilCleared: true)
                pollsRemaining -= 1
                try? await Task.sleep(for: hearthTrackPollInterval)
                guard !Task.isCancelled, authorityIsCurrent, candidateIndex == expectedCandidate else {
                    clearTransientHearthNotice()
                    return
                }
                guard let next = try? await controller.refresh() else {
                    showTransientHearthNotice("This track is unavailable.")
                    return
                }
                result = next
            }
        }
        clearTransientHearthNotice()
    }

    private func reloadHearthDelivery(freshLink: Bool = false, resumeAt explicitResumeAt: TimeInterval? = nil) {
        let current = candidates[candidateIndex]
        let fallbackResume = loadResumeAt > 0 ? loadResumeAt : startAt
        let resumeAt = explicitResumeAt
            ?? (hasStarted && progress.time.isFinite ? max(0, progress.time) : fallbackResume)
        playbackTask?.cancel()
        stateTask?.cancel()
        cancelTrackInventoryObservation()
        hearthHeartbeatTask?.cancel()
        hearthHeartbeatTask = nil
        hearthSessionExpired = false
        if freshLink { didAutoPickHearthSubtitle = false }
        appliedHearthSidecarURL = nil
        backend.stop()
        phase = .preparing
        playbackSession.move(to: candidateIndex)
        playbackTask = Task { [weak self] in
            await self?.start(
                candidate: current.stream, at: resumeAt,
                freshLink: freshLink, reuseHearthDelivery: !freshLink
            )
        }
    }

    private func clearTransientHearthNotice() {
        hearthTransientNoticeGeneration &+= 1
        hearthTransientNoticeTask?.cancel()
        hearthTransientNoticeTask = nil
        hearthHealthNotice = hearthSessionHealthNotice
    }

    private func showTransientHearthNotice(_ message: String, persistUntilCleared: Bool = false) {
        hearthTransientNoticeGeneration &+= 1
        hearthTransientNoticeTask?.cancel()
        hearthTransientNoticeTask = nil
        hearthHealthNotice = message
        guard !persistUntilCleared else { return }
        let delay = hearthTransientNoticeDuration
        let generation = hearthTransientNoticeGeneration
        hearthTransientNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.hearthTransientNoticeGeneration == generation else { return }
            self.hearthTransientNoticeTask = nil
            self.hearthHealthNotice = self.hearthSessionHealthNotice
        }
    }

    func selectExternalSubtitle(_ subtitle: MobileExternalSubtitle) {
        applyExternalSubtitle(subtitle, explicit: true)
    }

    private func applyExternalSubtitle(_ subtitle: MobileExternalSubtitle, explicit: Bool) {
        guard transportControlsAvailable, externalSubtitles.contains(subtitle),
              let subtitleCapability else { return }
        if explicit {
            subtitleSelectionIsExplicit = true
            subtitleSelectionChangedAfterLoad = true
            let lang = LanguageCatalog.renditionIdentifier(subtitle.language)
            nativeSubtitleLanguagesForNextLoad = [lang]
            keptSubtitleLanguages = [lang]
        }
        if selectedExternalSubtitleID == subtitle.id || pendingExternalSubtitleID == subtitle.id { return }
        retireExternalSubtitleLoad()
        pendingExternalSubtitleID = subtitle.id
        let expected = subtitleSelectionGeneration
        externalSubtitleLoadTask = Task { [weak self] in
            let cues = await subtitleCapability.load(subtitle.id)
            guard let self, !Task.isCancelled, self.subtitleSelectionGeneration == expected,
                  self.transportControlsAvailable else {
                return
            }
            self.externalSubtitleLoadTask = nil
            self.pendingExternalSubtitleID = nil
            guard let cues, self.externalSubtitles.contains(subtitle) else {
                self.failedExternalSubtitle = subtitle
                return
            }
            self.failedExternalSubtitle = nil
            self.backend.clearSubtitle()
            self.selectedSubtitleTrackID = nil
            self.subtitlesAreOff = false
            self.selectedExternalSubtitleID = subtitle.id
            self.externalSubtitleCues = cues
            self.refreshExternalSubtitle(at: self.progress.time)
        }
    }

    func retryExternalSubtitle() {
        guard externalSubtitleRetryAvailable, let failedExternalSubtitle else { return }
        selectExternalSubtitle(failedExternalSubtitle)
        // Keep the owned failure visible as a busy notice until this retry settles. Otherwise a slow retry
        // makes both the explanation and its progress disappear immediately after the viewer taps Retry.
        self.failedExternalSubtitle = failedExternalSubtitle
    }

    func subtitleTimingLease() -> SubtitleTimingLease? {
        guard subtitleTimingAvailable else { return nil }
        return SubtitleTimingLease(
            id: UUID(),
            sessionID: id,
            selectionGeneration: subtitleSelectionGeneration,
            candidateIndex: candidateIndex,
            initialOffset: subtitleTimingOffset
        )
    }

    @discardableResult
    func setSubtitleTimingOffset(_ offset: Double) -> Double {
        guard subtitleTimingAvailable else { return subtitleTimingOffset }
        subtitleTimingOffset = max(
            -MobileSubtitleTimingViewController.limit,
            min(MobileSubtitleTimingViewController.limit, offset.isFinite ? offset : 0)
        )
        refreshExternalSubtitle(at: progress.time)
        return subtitleTimingOffset
    }

    @discardableResult
    func setSubtitleTimingOffset(_ offset: Double, lease: SubtitleTimingLease) -> Double? {
        guard lease.sessionID == id,
              lease.selectionGeneration == subtitleSelectionGeneration,
              lease.candidateIndex == candidateIndex,
              subtitleTimingAvailable else { return nil }
        return setSubtitleTimingOffset(offset)
    }

    func subtitleTimingOffset(for lease: SubtitleTimingLease) -> Double? {
        guard lease.sessionID == id,
              lease.selectionGeneration == subtitleSelectionGeneration,
              lease.candidateIndex == candidateIndex,
              subtitleTimingAvailable else { return nil }
        return subtitleTimingOffset
    }

    func resetSubtitleTiming() {
        setSubtitleTimingOffset(0)
    }

    func requestNextEpisode() {
        guard authorityIsCurrent, phase != .superseded, phase != .authorityLost, let nextEpisode else { return }
        showsStillWatching = false
        Task { [weak self] in
            guard let self else { return }
            await self.onManualNext(nextEpisode, self.playingBingeGroup)
        }
    }

    /// Retry the exact coordinator continuation owned by this retired presentation. Natural completion deliberately
    /// has no required next coordinate: its retry re-reads authoritative series shape/state, which may have arrived
    /// after the first attempt. A manual continuation still requires and reuses its exact coordinate.
    func retryHandoff() {
        guard authorityIsCurrent, phase == .retired else { return }
        if finalReceiptWasNatural {
            Task { [weak self] in
                guard let self else { return }
                await self.onNaturalCompletion(self.playingBingeGroup)
            }
        } else if let nextEpisode {
            Task { [weak self] in
                guard let self else { return }
                await self.onManualNext(nextEpisode, self.playingBingeGroup)
            }
        }
    }

    /// Retry the rejected final receipt before asking the coordinator to resume the exact continuation that owned it.
    /// One recovery task coalesces repeated taps while the durable store is still busy.
    func retryFinalReceipt() {
        guard finalReceiptFailure != nil, finalReceiptRecoveryTask == nil, authorityIsCurrent else { return }
        finalReceiptRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.ensureFinalReceipt()
            guard !Task.isCancelled, outcome.accepted else {
                self.finalReceiptRecoveryTask = nil
                return
            }
            self.finalReceiptRecoveryTask = nil
            if self.finalReceiptWasNatural {
                await self.onNaturalCompletion(self.playingBingeGroup)
            } else if let next = self.nextEpisode {
                await self.onManualNext(next, self.playingBingeGroup)
            }
        }
    }

    func presentStillWatching(next: EpisodeCoord) {
        guard authorityIsCurrent, phase == .retired else { return }
        nextEpisode = next
        showsStillWatching = true
    }

    func skipActiveSegment() {
        guard transportControlsAvailable, let segment = activeSkip else { return }
        autoSkipPrompt = nil
        let skip = autoSkipPolicy.skipped(segment, duration: progress.duration, now: now())
        Task { [weak self] in await self?.perform(skip) }
    }

    /// Carry out a skip, from the button or the countdown. Credits that run to the last frame finish the title the
    /// way a natural end does (marked watched, handed over to the next episode): a seek to the end is never served.
    private func perform(_ skip: AutoSkipPolicy.Skip) async {
        switch skip {
        case .seek(let target): await backend.seek(to: target)
        case .finish:
            log("skip: credits run to the end, finishing")
            await completeNaturally()
        }
    }

    /// Keep watching: the counting-down kind is not counted down again for the rest of this play.
    func cancelPendingAutoSkip() {
        autoSkipPolicy.cancel()
        autoSkipPrompt = nil
    }

    func resumeAfterRemotePause() {
        guard transportControlsAvailable, playElsewhereNotice != nil else { return }
        playElsewhereNotice = nil
        if renewExpiredHearthSessionIfNeeded() { return }
        backend.play()
        phase = .playing
        emitPlaybackActivityProgress(.playing, force: true)
        MobileNowPlayingCenter.shared.update(session: self)
    }

    func togglePlayback() {
        guard transportControlsAvailable else { return }
        // The viewer's: from here the engine's paused state is theirs, never resumed for them.
        playbackSession.endHold()
        cancelPendingAutoSkip()
        if phase == .playing {
            backend.pause()
            phase = .paused
            emitPlaybackActivityProgress(.paused, force: true)
            onPrefetchWindow(false, playingBingeGroup)
            let snapshot = progress
            Task { [weak self] in
                guard let self, self.phase == .paused else { return }
                _ = await self.saveProgress(snapshot, immediately: true)
            }
        } else if phase == .paused {
            if renewExpiredHearthSessionIfNeeded() { return }
            backend.play()
            phase = .playing
            emitPlaybackActivityProgress(.playing, force: true)
        }
    }

    func seek(to time: TimeInterval) {
        guard transportControlsAvailable, time.isFinite else { return }
        let target = max(0, time)
        autoSkipPolicy.viewerSeeked(to: target)
        autoSkipPrompt = nil
        if activeSkip?.contains(target) == false { activeSkip = nil }
        lastAdvanceAt = sessionSeconds   // the refill after a seek is not a frozen picture
        Task { [weak self] in await self?.backend.seek(to: target) }
    }

    @discardableResult
    func finish() async -> Bool {
        if !finished {
            log("ended: \(finalReceiptWasNatural ? "natural end" : "closed") phase=\(Self.phaseName(phase)) "
                + "started=\(hasStarted) at \(Int(progress.time))s")
            captureFinalReceipt()
            let threshold = addonVideo != nil ? 0.9 : LibraryRecord.watchedThreshold
            let completed = finalReceiptWasNatural
                || finalReceiptSnapshot?.evidence.creditsReached == true
                || (progress.duration > 0 && progress.time / progress.duration >= threshold)
            finishPlaybackActivity(completed: completed)
            samplePlaybackHealth(force: true)
            finished = true
            playbackTask?.cancel()
            stateTask?.cancel()
            cancelTrackInventoryObservation()
            skipTask?.cancel()
            backend.pause()
            phase = .retired
            prepareForDismissal()
        }
        return await MobilePlaybackFinalizer.finish(retire: { [self] in
            tearDownPlayback()
        }, save: { [self] in
            let outcome = await ensureFinalReceipt()
            if !didReportFinish {
                didReportFinish = true
                var facts = performanceHealth.facts(
                    at: performanceStarted.duration(to: .now),
                    appPlaybackInstances: backend.appPlaybackInstanceCount
                )
                facts.seconds = UInt32(clamping: max(0, performanceStarted.duration(to: .now).components.seconds))
                if !reportedFirstFrame { facts.outcome = .abandoned }
                PerformanceAudit.report(journey: .playback, stage: .ended, route: .player, playback: facts)
            }
            return outcome.accepted
        })
    }

    /// A retained finale/recovery presentation has no live transport behind it. The close/retry/continue actions
    /// remain available through their dedicated methods, but stale player chrome must not control retired media.
    var transportControlsAvailable: Bool {
        guard !finished, authorityIsCurrent else { return false }
        switch phase {
        case .preparing, .playing, .paused: return true
        case .retired, .failed, .superseded, .authorityLost: return false
        }
    }

    var finalReceiptRetryAvailable: Bool {
        finalReceiptFailure != nil && finalReceiptRecoveryTask == nil && authorityIsCurrent
    }

    /// Export only the immutable rejected receipt after retirement. The coordinator must never retain this session:
    /// it owns the backend and all playback/UI inventories even after their underlying media resources are detached.
    func dismissedFinalReceipt() -> MobileDismissedFinalReceipt? {
        guard finalReceiptFailure != nil, let snapshot = finalReceiptSnapshot,
              let fraction = PlaybackProgressPersistencePolicy.fraction(
                  duration: persistenceDuration(for: snapshot.progress, evidence: snapshot.evidence),
                  time: snapshot.progress.time,
                  content: episode == nil ? .movie : .episode, evidence: snapshot.evidence
              ) else { return nil }
        return MobileDismissedFinalReceipt(
            state: state, library: library, context: context, presentation: presentation,
            session: session, metadataAuthorityRevision: metadataAuthorityRevision,
            item: item, episode: episode, progress: fraction, seconds: snapshot.progress.time,
            expectedViewing: expectedViewing(for: fraction), persistReceipt: persistFinalReceipt
        )
    }

    var handoffRetryAvailable: Bool {
        phase == .retired && authorityIsCurrent && (finalReceiptWasNatural || nextEpisode != nil)
    }

    var retainsPlaybackAuthority: Bool { authorityIsCurrent }
    private var playingBingeGroup: String? {
        candidates.indices.contains(candidateIndex) ? candidates[candidateIndex].bingeGroup : nil
    }

    func settleAuthorityLoss() {
        guard !authorityIsCurrent else { return }
        loseAuthority()
    }

    /// Phase one is deliberately synchronous and cheap: stop sound/progress before the presentation vanishes,
    /// while leaving the AVPlayer item attached for the deferred retirement phase.
    func prepareForDismissal() {
        onPrefetchWindow(false, playingBingeGroup)
        retireAutoSkip()
        retireExternalSubtitleLoad()
        hearthTransientNoticeGeneration &+= 1
        hearthTransientNoticeTask?.cancel()
        hearthTransientNoticeTask = nil
        sharePlayFollow = nil
        MobileNowPlayingCenter.shared.clear(session: self)
        backend.prepareForRetirement()
        isSwitchingDecoder = false
    }

    func stopWithoutSaving() {
        guard !finished else { return }
        finishPlaybackActivity(completed: false)
        finished = true
        playbackTask?.cancel()
        stateTask?.cancel()
        hearthHeartbeatTask?.cancel()
        hearthHeartbeatTask = nil
        cancelTrackInventoryObservation()
        skipTask?.cancel()
        finalReceiptTask?.cancel()
        finalReceiptTask = nil
        finalReceiptAttempt = nil
        finalReceiptRecoveryTask?.cancel()
        finalReceiptRecoveryTask = nil
        tearDownPlayback()
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func start(candidate: StreamCandidate, at resumeAt: TimeInterval,
                       freshLink: Bool = false, reuseHearthDelivery: Bool = false) async {
        guard authorityIsCurrent else { return loseAuthority() }
        let expectedCandidateIndex = candidateIndex
        let hearthSource = candidates[expectedCandidateIndex].hearthPlaybackSource
        if hearthSource == nil {
            hearthDeliveryURL = nil
            hearthDeliveryExpiresAt = nil
            hearthTracks = nil
            hearthTrackHandles = [:]
            hearthSessionHealthNotice = nil
            clearTransientHearthNotice()
            if let hearthPlayback { await hearthPlayback.close() }
        }
        log(playbackSession.describeCurrent())
        if !reuseHearthDelivery, let hearthSource, let hearthPlayback {
            guard await openHearth(
                hearthSource, controller: hearthPlayback, freshLink: freshLink,
                startAt: resumeAt > 0 ? resumeAt : nil,
                expectedCandidateIndex: expectedCandidateIndex
            ) else { return }
        }
        let preferredAudioLanguages = TrackAutoPick.audioLanguagesForLoad(
            kept: keptAudioLanguage,
            preferred: [preferences.preferredAudioLanguage, item.originalLanguage]
                .compactMap { $0 }
                .reduce(into: [String]()) { languages, language in
                    if !languages.contains(where: { $0.caseInsensitiveCompare(language) == .orderedSame }) {
                        languages.append(language)
                    }
                }
        )
        let nativeSubtitleLanguagesForLoad = nativeSubtitleLanguagesForNextLoad
        performanceHealth.sample(
            nil, stall: PlaybackStall.none, at: performanceStarted.duration(to: .now)
        )
        let readAhead = playbackSession.readAheadSegments(duration: nil)
        if readAhead != PlaybackSession.standardReadAhead {
            log("reading the whole source ahead: the link is close to or under this release's bitrate")
        }
        guard backend.configure(
            for: candidate,
            preferredAudioLanguages: preferredAudioLanguages,
            preferredSubtitleLanguages: nativeSubtitleLanguagesForLoad,
            forwardBufferSegments: readAhead
        ) else {
            // No engine means nothing can play: every other candidate would fail identically.
            return apply(PlaybackSession.Decision(.end(.engineUnavailable)))
        }
        // The start clock begins with the open, as tvOS's `loadStartedAt` does: `engine.load` has no deadline of
        // its own, so a ticket that keeps answering 503 would otherwise hold the spinner inside it forever. The
        // state monitor only starts once `load` returns, so this watcher judges the same `neverStarted` deadline
        // until then.
        openedAt = now()
        openAttempt &+= 1
        let attempt = openAttempt
        loadResumeAt = resumeAt
        lastAdvanceAt = sessionSeconds
        lastAdvanceTime = -1
        stallGraceUntil = 0
        seekingSince = nil
        let openWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, !Task.isCancelled, self.authorityIsCurrent else { return }
                if self.neverStarted(state: self.backend.state) {
                    // The timeout supersedes this attempt: when its `load` finally returns it must not touch the
                    // phase or the backend, which now belong to the fallback candidate or the failure card.
                    self.openAttempt &+= 1
                    self.apply(self.playbackSession.startTimedOut(), after: "start timeout: the open never returned")
                    return
                }
            }
        }
        let opened = await backend.load(
            url: hearthDeliveryURL ?? candidate.url,
            headers: hearthDeliveryURL == nil ? candidate.headers : nil, startAt: resumeAt,
            route: hearthDeliveryURL == nil
        )
        openWatch.cancel()
        guard attempt == openAttempt else { return }
        guard !Task.isCancelled, authorityIsCurrent else {
            return loseAuthority()
        }
        guard opened else {
            if !freshLink, hearthDeliveryURL != nil,
               backend.failure?.kind == "sourceRefused",
               let code = backend.failure?.code, code == 401 || code == 403 {
                log("Hearth delivery refused (\(code)) — renewing link once")
                reloadHearthDelivery(freshLink: true, resumeAt: resumeAt)
                return
            }
            let failure = backend.failure
            return apply(playbackSession.failed(failure),
                         after: "open failed failure=\(PlaybackSession.describe(failure))")
        }
        log("opened route=\(backend.aetherEngine.map { $0.currentAVPlayer == nil ? "software" : "native" } ?? "avplayer") "
            + "state=\(Self.stateName(backend.state)) after \(Perf.since(performanceStarted))ms")
        playbackSession.opened(originBytes: backend.sourceBytesFetched, at: sessionSeconds)
        sharePlayFollow = sharePlay.follow(backend.playerUpdates)
        if nativeSubtitleLanguagesForNextLoad == nativeSubtitleLanguagesForLoad {
            subtitleSelectionChangedAfterLoad = false
        }
        refreshTrackInventory(
            .init(audio: backend.audioTracks, subtitles: backend.subtitleTracks), forceSelection: true
        )
        if let hearthPlayback { await refreshHearthTrackInventory(controller: hearthPlayback) }
        applyHearthSubtitleDelivery()
        observeTrackInventory()
        backend.play()
        phase = .playing
        if let session {
            remotePause = RemotePlayPause(device: session.localDeviceID, since: Date(), identifier: item.identifier)
        }
        skipTask = Task { [weak self] in await self?.resolveSkipSegments() }
        stateTask = Task { [weak self] in await self?.monitorState() }
        for await tick in backend.progress() {
            guard !Task.isCancelled else { return }
            guard authorityIsCurrent else { return loseAuthority() }
            progress = tick
            refreshDecoderSwitchPresentation()
            let remaining = tick.duration - tick.time
            onPrefetchWindow(
                phase == .playing && tick.duration.isFinite && tick.duration > 0
                    && remaining.isFinite && remaining > 0 && remaining <= 180,
                playingBingeGroup
            )
            MobileNowPlayingCenter.shared.update(session: self)
            recordPlaybackEvidence(tick)
            noteAdvance(tick.time)
            refreshExternalSubtitle(at: tick.time)
            let chapters = backend.aetherEngine?.mediaChapters.map { (name: $0.name, start: $0.startSeconds) } ?? []
            let nextSkip = AutoSkipPolicy.active(
                in: skipSegments, chapters: chapters, time: tick.time, duration: tick.duration,
                allowsEndSkip: nextEpisode != nil
            )
            if activeSkip != nextSkip { activeSkip = nextSkip }
            let autoSkip = autoSkipPolicy.update(
                active: activeSkip, duration: tick.duration, enabled: preferences.autoSkipSegments, now: now()
            )
            if autoSkipPrompt != autoSkip.prompt { autoSkipPrompt = autoSkip.prompt }
            switch autoSkip.skip {
            case .seek(let target)?:
                await perform(.seek(to: target))
            case .finish?:
                // Finishing retires this loop's own task, so it runs on its own.
                Task { [weak self] in await self?.perform(.finish) }
                return
            case nil: break
            }
            if phase == .playing {
                let cadenceNow = now()
                if progressSaveCadence.due(at: cadenceNow), await saveProgress(tick, immediately: false) {
                    progressSaveCadence.saved(at: cadenceNow)
                }
            }
        }
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func openHearth(
        _ source: HearthPlaybackSource, controller: HearthPlaybackSessionController, freshLink: Bool,
        startAt requestedStartAt: TimeInterval?, expectedCandidateIndex: Int
    ) async -> Bool {
        do {
            var retriesRemaining = 1
            let preparingStarted = ContinuousClock.now
            var answer = try await controller.open(
                source, strategy: .explicit(sourceOptionID: source.sourceOptionID),
                continuityID: hearthContinuityID, languages: hearthLanguagesForLoad,
                startAt: requestedStartAt, renewing: freshLink
            )
            while !Task.isCancelled, authorityIsCurrent, candidateIndex == expectedCandidateIndex {
                switch answer {
                case .delivery(let delivery):
                    preparing = nil
                    hearthDeliveryURL = delivery.url
                    hearthDeliveryExpiresAt = delivery.expiresAt
                    hearthSessionExpired = false
                    appliedHearthSidecarURL = nil
                    await refreshHearthTrackInventory(controller: controller)
                    await autoPickHearthSubtitleIfNeeded(
                        controller: controller, expectedCandidateIndex: expectedCandidateIndex,
                        startAt: requestedStartAt
                    )
                    return !Task.isCancelled && authorityIsCurrent && candidateIndex == expectedCandidateIndex
                case .external(let url):
                    await UIApplication.shared.open(url)
                    finished = true
                    phase = .retired
                    prepareForDismissal()
                    return false
                case .pending(let representation):
                    // Read the way the TV reads a play ticket (`PlaybackSession.ticketAnswered`): unavailable is a
                    // source nothing can deliver and moves on at once; preparing waits until its deadline.
                    let ticket: PlayTicketAnswer
                    switch representation.availability {
                    case .preparing:
                        ticket = .preparing(progress: representation.progressPercent.map { Double($0) / 100 },
                                            retryAfter: nil)
                    case .unavailable:
                        ticket = .dead
                    case .ready, .failed, .closed:
                        preparing = nil
                        phase = .failed(representation.progressText ?? "This source is still preparing.")
                        return false
                    }
                    let waited = Double(Perf.since(preparingStarted)) / 1000
                    switch playbackSession.ticketAnswered(ticket, waited: waited) {
                    case .open:
                        return false
                    case .decide(let decision):
                        preparing = nil
                        clearTransientHearthNotice()
                        apply(decision, after: ticket == .dead
                              ? "Hearth source \(expectedCandidateIndex) answered unavailable"
                              : "Hearth source \(expectedCandidateIndex) still preparing after \(Int(waited))s")
                        return false
                    case .wait(let delay, let status):
                        preparing = status
                        try await Task.sleep(for: delay)
                        guard candidateIndex == expectedCandidateIndex else { return false }
                        guard let next = try await controller.refresh() else { return false }
                        answer = next
                    }
                case .failed(let representation):
                    preparing = nil
                    guard let failure = representation.failure else {
                        phase = .failed("This source is unavailable.")
                        return false
                    }
                    if failure.scope == .source {
                        // A source the service can't deliver: the next one at once, or the title's end state.
                        if failure.code == .notFound {
                            apply(playbackSession.ticketDead(),
                                  after: "Hearth source \(expectedCandidateIndex) not found")
                            return false
                        }
                        if representation.allowedActions.contains(.replace),
                           let next = playbackSession.nextReady() {
                            switchRelease(to: next)
                            return false
                        }
                    }
                    if retriesRemaining > 0, failure.scope != nil, failure.code != .notFound,
                       representation.allowedActions.contains(.retry) {
                        retriesRemaining -= 1
                        let delay = max(0.25, failure.retryAt?.timeIntervalSinceNow ?? 0)
                        showTransientHearthNotice(failure.displayText, persistUntilCleared: true)
                        try await Task.sleep(for: .seconds(delay))
                        guard !Task.isCancelled, authorityIsCurrent, candidateIndex == expectedCandidateIndex else {
                            return false
                        }
                        if let next = try await controller.retry() {
                            answer = next
                            continue
                        }
                    }
                    phase = .failed(failure.displayText)
                    backend.stop()
                    return false
                }
            }
            return false
        } catch is CancellationError {
            return false
        } catch HearthPlaybackClientError.updateRequired(let message) {
            phase = .failed(message.isEmpty ? "Update Required" : message)
            backend.stop()
            return false
        } catch {
            phase = .failed("The source service is unavailable. Try again.")
            backend.stop()
            return false
        }
    }

    private func refreshHearthTrackInventory(controller: HearthPlaybackSessionController) async {
        guard let representation = await controller.representation else { return }
        hearthSessionHealthNotice = representation.healthNotices.isEmpty
            ? nil : representation.healthNotices.joined(separator: "\n")
        clearTransientHearthNotice()
        // When Hearth owns server-side track inventory (Remux / managed HLS), clear legacy /subtitles state
        // so it neither duplicates rows in the sheet nor overrides a Hearth subtitle selection on screen.
        // Direct file deliveries leave tracks empty so embedded tracks and external /subtitles stay local.
        guard let tracks = representation.tracks, tracks.hasServerTracks else {
            hearthTracks = nil
            hearthTrackHandles = [:]
            return
        }
        retireExternalSubtitleLoad()
        externalSubtitles = []
        selectedExternalSubtitleID = nil
        externalSubtitleCues = []
        externalSubtitleText = nil
        hearthTracks = tracks
        var handles: [Int: String] = [:]
        let audio = tracks.audio.enumerated().map { offset, track in
            let id = 100_000 + offset
            handles[id] = track.handle
            return MediaTrack(id: id, kind: .audio, label: track.label,
                              languageCode: track.language == "und" ? nil : track.language)
        }
        let subtitles = tracks.subtitles.enumerated().map { offset, track in
            let id = 200_000 + offset
            handles[id] = track.handle
            return MediaTrack(id: id, kind: .subtitle, label: track.label,
                              languageCode: track.language == "und" ? nil : track.language)
        }
        hearthTrackHandles = handles
        audioTracks = audio
        subtitleTracks = subtitles
        selectedAudioTrackID = tracks.audioSelection.active.flatMap { active in
            handles.first(where: { $0.value == active })?.key
        }
        selectedSubtitleTrackID = tracks.subtitleSelection.active.flatMap { active in
            handles.first(where: { $0.value == active })?.key
        }
        subtitlesAreOff = tracks.subtitleSelection.active == nil && selectedExternalSubtitleID == nil
    }

    private func recordPlaybackEvidence(_ tick: PlaybackProgress) {
        if backend.hasRenderedFirstFrame == true {
            progressEvidence.everRenderedAFrame = true
            if !reportedFirstFrame {
                reportedFirstFrame = true
                if let firstFrameSpan { Perf.end(firstFrameSpan) }
                ScreenMetrics.completeTransition(for: .player, detail: "first frame")
                firstFrameSpan = nil
                log("first frame after \(Perf.since(performanceStarted))ms")
                samplePlaybackHealth(force: true)
                PerformanceAudit.report(journey: .playback, stage: .firstFrame, route: .player,
                                        durationMs: Perf.since(performanceStarted),
                                        playback: performanceHealth.facts(
                                            at: performanceStarted.duration(to: .now),
                                            appPlaybackInstances: backend.appPlaybackInstanceCount
                                        ))
            }
        }
        if let previousProgressTime, ResumePolicy.playheadMoved(tick.time, from: previousProgressTime) {
            progressEvidence.sourceEverPlayed = true
        }
        previousProgressTime = tick.time
        if !hasStarted, progressEvidence.everRenderedAFrame || progressEvidence.sourceEverPlayed {
            hasStarted = true
            isSwitchingRelease = false
            rememberStarted()
        }
    }

    /// A playhead that moved, either way (a backward jump is a seek, and a playhead that moved at all is alive),
    /// re-arms the stall clock; once started, it also gives the reload budget back.
    private func noteAdvance(_ time: TimeInterval) {
        guard time > lastAdvanceTime + 0.25 || time < lastAdvanceTime - 1 else { return }
        lastAdvanceTime = time
        lastAdvanceAt = sessionSeconds
        if hasStarted { playbackSession.playheadMoved() }
    }

    /// The current release played. A stalled mark from an earlier failure is cleared (the only way a wrong mark
    /// clears before it expires), and a movie remembers it so the next Play resumes in the same release.
    private func rememberStarted() {
        guard let identity = candidates[candidateIndex].identity else { return }
        StalledSourceStore.forget(identity)
        if episode == nil { MovieReleaseMemory.standard.record(identity, for: item.identifier) }
    }

    /// The engine's decoder verdict for the current release, recorded once per release: a software decode sinks
    /// it in every later list on this device, since the add-on's codec tag is often missing.
    private func noteDecodePath(_ telemetry: PlaybackTelemetry?) {
        guard !decodePathNoted, let software = telemetry?.softwareDecode else { return }
        decodePathNoted = true
        log("release decoding via \(software ? "software" : "hardware")")
        if software, let identity = candidates[candidateIndex].identity { SoftwareDecodeStore.remember(identity) }
    }

    /// The content a dead mark is scoped to: this title, or this episode.
    private var deadContentKey: String {
        DeadStreamStore.contentKey(item.identifier, season: episode?.season, episode: episode?.episode)
    }

    /// Follow the engine's decoder switch for this load, so the view covers AVKit's glyph for the path being left.
    private func refreshDecoderSwitchPresentation() {
        let switching = backend.isSwitchingDecoder
        guard switching != isSwitchingDecoder else { return }
        log(switching ? "decoder switch: covering the player until the new path shows a frame"
                      : "decoder switch: done")
        isSwitchingDecoder = switching
    }

    private func refreshExternalSubtitle(at time: TimeInterval) {
        let adjustedTime = time - subtitleTimingOffset
        let next: String?
        if selectedExternalSubtitleID != nil {
            next = externalSubtitleCues.first(where: { $0.contains(adjustedTime) })?.text
        } else {
            next = backend.subtitleText(at: adjustedTime)
        }
        if externalSubtitleText != next { externalSubtitleText = next }
    }

    private func resolveSkipSegments() async {
        let initial = await loadSkipSegments(state, item, episode, nil)
        guard !Task.isCancelled, authorityIsCurrent else { return }
        skipSegments = skipSegments.adding(initial)
        for _ in 0..<40 where progress.duration <= 0 {
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard !Task.isCancelled, authorityIsCurrent else { return }
        if progress.duration > 0 {
            let aligned = await loadSkipSegments(state, item, episode, progress.duration)
            guard !Task.isCancelled, authorityIsCurrent else { return }
            skipSegments = skipSegments.adding(aligned)
        }
        // A miss starts a scan on the box whose result lands a minute or so later, so ask again while
        // the intro or credits are still unknown, the way tvOS does.
        for delay in skipRefreshDelays where !skipSegments.hasIntroAndOutro {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, authorityIsCurrent else { return }
            let refreshed = await loadSkipSegments(
                state, item, episode, progress.duration > 0 ? progress.duration : nil)
            guard !Task.isCancelled, authorityIsCurrent else { return }
            skipSegments = skipSegments.adding(refreshed)
        }
    }

    private var authorityIsCurrent: Bool {
        guard context.isCurrent(in: state, library: library),
              presentation.map(library.permitsPresentation) ?? true else { return false }
        if let session, let metadataAuthorityRevision {
            return state.pairedLibrarySession === session && session.library === library
                // Preferences must be fresh at handoff, but the session hides them during each control-first
                // refresh. Once playback owns an immutable snapshot, that transient nil is not a revocation; a
                // changed metadata authority revision, replaced session/library, or closed activity remains one.
                && PlaybackSession.retainsAuthority(
                    expectedRevision: metadataAuthorityRevision,
                    currentRevision: session.metadataAuthorityRevision
                )
        }
        return state.localLibrary === library && state.library === library
    }

    /// The playing release's file name, when its add-on named one.
    private var currentFilename: String? {
        candidates.indices.contains(candidateIndex) ? candidates[candidateIndex].filename : nil
    }

    private func applyInitialTrackSelection(audioTracks: [MediaTrack], subtitleTracks: [MediaTrack]) {
        let selection = Self.initialTrackSelection(
            audioTracks: audioTracks, subtitleTracks: subtitleTracks, preferences: preferences,
            externalSubtitles: externalSubtitles, originalLanguage: item.originalLanguage,
            keptAudioLanguage: keptAudioLanguage, filename: currentFilename
        )
        applyAutomaticAudio(selection, in: audioTracks)
        guard !subtitleSelectionIsExplicit else { return }
        switch selection.subtitle {
        case .automatic, .off:
            if !subtitlesAreOff { applySubtitlesOff(explicit: false) }
        case .track(let id):
            // A language preference is explicit. If that language is absent, disable the asset's automatic
            // subtitle selection instead of silently enabling an unrelated language.
            if selectedSubtitleTrackID != id {
                applySubtitlesOff(explicit: false)
                if let track = subtitleTracks.first(where: { $0.id == id }) {
                    applyTrackSelection(track, explicit: false)
                }
            }
        case .external(let id):
            if let subtitle = externalSubtitles.first(where: { $0.id == id }) {
                applyExternalSubtitle(subtitle, explicit: false)
            }
        }
    }

    /// Switch to the automatic audio pick unless the viewer chose a track; a language pick becomes the kept one.
    private func applyAutomaticAudio(_ selection: InitialTrackSelection, in audioTracks: [MediaTrack]) {
        guard !audioSelectionIsExplicit, let id = selection.audioTrackID,
              let track = audioTracks.first(where: { $0.id == id }) else { return }
        if selection.keepsAudioLanguage { keptAudioLanguage = TrackAutoPick.keptLanguage(track.languageCode) }
        if selectedAudioTrackID != id { applyTrackSelection(track, explicit: false) }
    }

    private func observeTrackInventory() {
        cancelTrackInventoryObservation()
        let expected = trackInventoryGeneration
        trackInventoryTask = Task { [weak self] in
            guard let self else { return }
            for await inventory in self.backend.trackInventories() {
                guard !Task.isCancelled, self.trackInventoryGeneration == expected,
                      self.authorityIsCurrent else { return }
                self.refreshTrackInventory(inventory)
            }
        }
    }

    private func cancelTrackInventoryObservation() {
        trackInventoryGeneration &+= 1
        trackInventoryTask?.cancel()
        trackInventoryTask = nil
    }

    private func refreshTrackInventory(_ inventory: PlayerTrackInventory, forceSelection: Bool = false) {
        if hearthTracks != nil {
            if !inventory.subtitles.isEmpty || !inventory.audio.isEmpty {
                applyHearthSubtitleDelivery()
            }
            return
        }
        let visibleSubtitles = Self.visibleSubtitleTracks(
            inventory.subtitles, preferences: preferences, selectedID: selectedSubtitleTrackID
        )
        let changed = audioTracks != inventory.audio || subtitleTracks != visibleSubtitles
        guard forceSelection || changed else { return }
        audioTracks = inventory.audio
        subtitleTracks = visibleSubtitles
        externalSubtitles = Self.visibleExternalSubtitles(
            availableExternalSubtitles, embedded: visibleSubtitles, preferences: preferences,
            selectedID: selectedExternalSubtitleID
        )
        applyInitialTrackSelection(audioTracks: inventory.audio, subtitleTracks: visibleSubtitles)
    }

    private var hearthLanguagesForLoad: HearthPlaybackLanguages? {
        let audio = TrackAutoPick.audioLanguagesForLoad(
            kept: keptAudioLanguage,
            preferred: [preferences.preferredAudioLanguage, item.originalLanguage].compactMap { $0 }
        )
        let subtitles = HearthTrackMatching.requestedSubtitleLanguages(
            preferred: nativeSubtitleLanguagesForNextLoad,
            shown: Set(preferences.shownSubtitleLanguages),
            interfaceLanguage: preferences.interfaceLanguage.rawValue
        )
        return HearthPlaybackLanguages(
            audio: audio.isEmpty ? nil : audio,
            subtitleLanguages: subtitles.isEmpty ? nil : subtitles,
            originalLanguage: item.originalLanguage
        )
    }

    private func autoPickHearthSubtitleIfNeeded(
        controller: HearthPlaybackSessionController, expectedCandidateIndex: Int,
        startAt requestedStartAt: TimeInterval?
    ) async {
        guard !didAutoPickHearthSubtitle, let tracks = hearthTracks else { return }
        didAutoPickHearthSubtitle = true
        var viewer = Self.trackViewer(
            preferences: preferences, originalLanguage: item.originalLanguage,
            viewerLanguages: [preferences.interfaceLanguage.rawValue]
        )
        if let kept = keptSubtitleLanguages {
            viewer.subtitleIsExplicit = true
            viewer.subtitleLanguage = kept.first
        }
        guard let picked = HearthTrackMatching.autoPickSubtitle(tracks: tracks, viewer: viewer,
                                                                filename: currentFilename),
              let representation = await controller.representation,
              representation.allowedActions.contains(.selectTracks) else { return }
        guard let selected = try? await controller.select(subtitle: picked.handle, startAt: requestedStartAt),
              !Task.isCancelled, authorityIsCurrent, candidateIndex == expectedCandidateIndex else { return }
        if case .delivery(let delivery) = selected {
            hearthDeliveryURL = delivery.url
            hearthDeliveryExpiresAt = delivery.expiresAt
            await refreshHearthTrackInventory(controller: controller)
        }
    }

    private func syncHearthHeartbeat() {
        guard phase == .paused, let hearthPlayback, hearthDeliveryURL != nil,
              !hearthSessionExpired else {
            hearthHeartbeatTask?.cancel()
            hearthHeartbeatTask = nil
            return
        }
        guard hearthHeartbeatTask == nil else { return }
        let expectedAttempt = openAttempt
        hearthHeartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                let status = await hearthPlayback.heartbeat()
                guard let self, !Task.isCancelled, self.authorityIsCurrent,
                      self.openAttempt == expectedAttempt, self.phase == .paused else { return }
                if status == .expired {
                    self.hearthSessionExpired = true
                    self.hearthHeartbeatTask = nil
                    self.log("Hearth session expired while paused — will renew on resume")
                    return
                }
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    private var isHearthDeliveryExpiring: Bool {
        hearthDeliveryExpiresAt.map { $0.timeIntervalSinceNow <= 60 } ?? false
    }

    private func renewExpiredHearthSessionIfNeeded() -> Bool {
        guard hearthSessionExpired || isHearthDeliveryExpiring, hearthDeliveryURL != nil else { return false }
        log("renewing expired Hearth session on resume")
        reloadHearthDelivery(freshLink: true)
        return true
    }

    private func reloadAfterStall(expectedAttempt: Int, reloadGrace: TimeInterval) async {
        if let hearthPlayback, hearthDeliveryURL != nil {
            let expired = hearthSessionExpired || isHearthDeliveryExpiring
                ? true : await hearthPlayback.heartbeat() == .expired
            guard authorityIsCurrent, openAttempt == expectedAttempt, !finished else { return }
            if expired {
                log("Hearth session expired during stall — renewing in place")
                reloadHearthDelivery(freshLink: true)
                return
            }
        }
        guard authorityIsCurrent, openAttempt == expectedAttempt, !finished else { return }
        appliedHearthSidecarURL = nil
        _ = await backend.resync()
        // The grace counts from when the reload finished: reopening a remote source can outlast it.
        guard openAttempt == expectedAttempt else { return }
        applyHearthSubtitleDelivery()
        stallGraceUntil = sessionSeconds + reloadGrace
        lastAdvanceAt = sessionSeconds
        finishedStallReloads += 1
    }

    private func applyHearthSubtitleDelivery() {
        guard let tracks = hearthTracks else { return }
        if let activeAudio = tracks.audioSelection.active,
           let track = tracks.audio.first(where: { $0.handle == activeAudio }),
           let matched = HearthTrackMatching.matchingTrack(
               for: track, in: tracks.audio, available: backend.audioTracks
           ),
           backend.aether?.engine.activeAudioTrackIndex != matched.id {
            backend.selectTrack(matched)
        }
        guard !tracks.subtitles.isEmpty || addonVideo == nil else { return }
        retireExternalSubtitleLoad()
        selectedExternalSubtitleID = nil
        externalSubtitleCues = []
        externalSubtitleText = nil
        guard let active = tracks.subtitleSelection.active,
              let track = tracks.subtitles.first(where: { $0.handle == active }) else {
            appliedHearthSidecarURL = nil
            backend.clearSubtitle()
            return
        }
        switch track.delivery {
        case .sidecar(let url, _, _):
            if appliedHearthSidecarURL != url {
                appliedHearthSidecarURL = url
                backend.selectHearthSidecar(url)
            }
        case .embedded, nil:
            appliedHearthSidecarURL = nil
            if let matched = HearthTrackMatching.matchingTrack(
                for: track, in: tracks.subtitles, available: backend.subtitleTracks
            ) {
                backend.selectTrack(matched)
            }
        }
    }

    static func initialTrackSelection(
        audioTracks: [MediaTrack], subtitleTracks: [MediaTrack], preferences: PairedPlaybackPreferences?,
        externalSubtitles: [MobileExternalSubtitle] = [], originalLanguage: String? = nil,
        keptAudioLanguage: String? = nil, viewerLanguages: [String] = Locale.preferredLanguages,
        filename: String? = nil
    ) -> InitialTrackSelection {
        let viewer = trackViewer(preferences: preferences, originalLanguage: originalLanguage,
                                 viewerLanguages: viewerLanguages)
        let audioPick = TrackAutoPick.audio(audioTracks.map(TrackSelection.audioCandidate), kept: keptAudioLanguage,
                                            viewer: viewer)
        let audioID = audioPick.map { audioTracks[$0.index].id }
        let activeAudio = audioTracks.first { $0.id == audioID }
            ?? audioTracks.first { $0.isDefault }
            ?? audioTracks.first
        // Add-on subtitles arrive with the plan, before the engine opens, so the external inventory is final here.
        let outcome = TrackAutoPick.subtitle(
            viewer: viewer, activeAudioLanguage: activeAudio?.languageCode,
            embedded: subtitleTracks.map {
                .init(language: $0.languageCode, isForced: $0.isForced,
                      isHearingImpaired: $0.isHearingImpaired, isCommentary: $0.isCommentary,
                      isBitmap: $0.isBitmapSubtitle, isDefault: $0.isDefault)
            },
            external: externalSubtitles.map {
                .init(language: $0.language, isPartial: $0.isPartial, hashMatch: $0.hashMatch)
            },
            externalInventorySettled: true, filename: filename
        )
        let subtitle: InitialSubtitleSelection = switch outcome {
        case .pick(.embedded(let index)): .track(subtitleTracks[index].id)
        case .pick(.external(let index)): .external(externalSubtitles[index].id)
        // Automatic with nothing to show leaves the asset's own selection; an explicit choice with no match is Off.
        case .pending: .automatic
        case .settled: .off
        }
        return InitialTrackSelection(audioTrackID: audioID, keepsAudioLanguage: audioPick.map(TrackAutoPick.settles)
                                         ?? false, subtitle: subtitle)
    }

    static func trackViewer(preferences: PairedPlaybackPreferences?, originalLanguage: String?,
                            viewerLanguages: [String] = Locale.preferredLanguages) -> TrackAutoPick.Viewer {
        let (language, explicit): (String?, Bool) = switch preferences?.subtitlePreference ?? .automatic {
        case .automatic: (nil, false)
        case .off: (nil, true)
        case .language(let language): (language, true)
        }
        return .init(preferredAudioLanguage: preferences?.preferredAudioLanguage, subtitleLanguage: language,
                     subtitleIsExplicit: explicit,
                     interfaceLanguage: preferences?.interfaceLanguage.rawValue ?? viewerLanguages.first ?? "en",
                     originalLanguage: originalLanguage)
    }

    static func nativeSubtitleLanguages(for preferences: PairedPlaybackPreferences) -> [String] {
        switch preferences.subtitlePreference {
        case .automatic: [preferences.interfaceLanguage.rawValue]
        case .off: []
        case .language(let language): [LanguageCatalog.renditionIdentifier(language)]
        }
    }

    /// The embedded subtitles the picker lists, by the menu rule Apple TV uses (`TrackMenuPresentation`): ranked
    /// within a language before the per-language cap, the viewer's language first, the selected track kept.
    static func visibleSubtitleTracks(
        _ tracks: [MediaTrack], preferences: PairedPlaybackPreferences, selectedID: Int? = nil
    ) -> [MediaTrack] {
        TrackMenuPresentation.visibleSubtitles(
            tracks, shownLanguages: preferences.shownSubtitleLanguages,
            maximumPerLanguage: preferences.maxSubtitlesPerLanguage,
            preferredLanguage: menuLanguage(preferences), selectedID: selectedID
        )
    }

    static func visibleExternalSubtitles(
        _ subtitles: [MobileExternalSubtitle], embedded: [MediaTrack] = [],
        preferences: PairedPlaybackPreferences, selectedID: String? = nil
    ) -> [MobileExternalSubtitle] {
        _ = embedded // Kept for source compatibility; inventories intentionally have independent caps.
        return TrackMenuPresentation.visibleExternalIndices(
            languages: subtitles.map(\.language), shownLanguages: preferences.shownSubtitleLanguages,
            maximumPerLanguage: preferences.maxSubtitlesPerLanguage, preferredLanguage: menuLanguage(preferences),
            selectedIndex: selectedID.flatMap { id in subtitles.firstIndex { $0.id == id } }
        ).map { subtitles[$0] }
    }

    /// The language the picker lists first: the chosen subtitle language, else the interface language.
    private static func menuLanguage(_ preferences: PairedPlaybackPreferences) -> String {
        if case .language(let language) = preferences.subtitlePreference { return language }
        return preferences.interfaceLanguage.rawValue
    }

    // Player lifecycle and remote-play arbitration are intentionally one serialized poll.
    // swiftlint:disable:next cyclomatic_complexity
    private func monitorState() async {
        while !Task.isCancelled, !finished {
            guard authorityIsCurrent else { return loseAuthority() }
            if await pauseForPlaybackElsewhere() {
                try? await Task.sleep(for: .milliseconds(400))
                continue
            }
            let engineState = backend.state
            refreshDecoderSwitchPresentation()
            samplePlaybackHealth(force: false)
            if engineState != loggedEngineState {
                log("engine \(loggedEngineState.map(Self.stateName) ?? "opened") → \(Self.stateName(engineState))")
                loggedEngineState = engineState
            }
            if measureStartupDelivery() { return }
            if neverStarted(state: engineState) {
                apply(playbackSession.startTimedOut(), after: "start timeout: no frame and no moving playhead")
                return
            }
            switch backend.state {
            case .playing:
                if phase != .playing { phase = .playing }
                emitPlaybackActivityProgress(.playing, force: lastEmittedActivityState != .playing)
                if judgeForeignAudio() { return }
            case .paused where playbackSession.isHolding:
                break   // the session's hold to buffer, not the viewer's pause
            case .paused:
                let transitioned = phase != .paused
                if transitioned { phase = .paused }
                if lastEmittedActivityState != .paused {
                    emitPlaybackActivityProgress(.paused, force: true)
                }
                onPrefetchWindow(false, playingBingeGroup)
                if transitioned {
                    _ = await saveProgress(progress, immediately: true)
                }
            case .failed:
                let failure = backend.failure
                apply(playbackSession.failed(failure), after: "engine failed failure=\(PlaybackSession.describe(failure))")
                return
            case .ended:
                let completion = backend.completionGeneration
                if completionFence.claim(completion) {
                    await completeNaturally()
                    return
                }
            case .idle, .loading, .buffering: break
            }
            if checkStall(engineState) { return }
            try? await Task.sleep(for: .milliseconds(400))
        }
    }

    /// A started release whose playhead has frozen → the shared ladder (`PlaybackSession.stalled`): wait, reload in
    /// place, move once to a release that fits, or end. This player has no download-wait screen, so a release still
    /// downloading is nursed in place instead. Returns whether the release was left, so its monitor stops.
    private func checkStall(_ engineState: MobilePlaybackState) -> Bool {
        let now = sessionSeconds
        let timing = PlaybackSession.StallTiming.standard
        // A pause freezes the playhead legitimately, before a start the start timeout is the judge, and a picture
        // held on the last frame is a stream that ran out, not one that stalled.
        let atEnd = progress.duration > 0 && progress.time >= progress.duration - PlaybackFallback.endSlack
        guard hasStarted, phase == .playing, engineState != .paused, engineState != .ended, !atEnd else {
            lastAdvanceAt = now
            return false
        }
        let reported = backend.stall
        if seekExcusesFreeze(reported, at: now, patience: timing.seekPatience) {
            lastAdvanceAt = now
            return false
        }
        guard now > stallGraceUntil else { return false }
        let telemetry = backend.telemetry()
        let frozenFor = now - lastAdvanceAt
        let decision = playbackSession.stalled(
            .init(frozenFor: frozenFor, reported: reported, arriving: StallPolicy.arriving(telemetry),
                  softwareDecode: telemetry?.softwareDecode == true, bufferSeconds: telemetry?.bufferSeconds,
                  everRenderedAFrame: progressEvidence.everRenderedAFrame, playhead: progress.time,
                  startedAt: loadResumeAt),
            timing: timing)
        return answer(decision, reported: reported, frozenFor: frozenFor, buffered: telemetry?.bufferSeconds)
    }

    /// A seek the engine is serving is never a stall, but only for so long: past the bound it is one.
    private func seekExcusesFreeze(_ reported: PlaybackStall?, at now: TimeInterval, patience: TimeInterval) -> Bool {
        guard reported == .seeking else {
            seekingSince = nil
            return false
        }
        let since = seekingSince ?? now
        seekingSince = since
        return now - since < patience
    }

    /// Perform the shared ladder's answer to a frozen playhead. Returns whether the release was left.
    private func answer(_ decision: PlaybackSession.StallDecision, reported: PlaybackStall?,
                        frozenFor: TimeInterval, buffered: Double?) -> Bool {
        let timing = PlaybackSession.StallTiming.standard
        switch decision.step {
        case .watch:
            return false
        case .waitOutBufferedFreeze(let first):
            if first { log("frozen \(Int(frozenFor))s with \(Int(buffered ?? 0))s buffered — waiting") }
            return false
        case .reload(let attempt):
            log("stalled \(Int(frozenFor))s (\(StallPolicy.describe(reported))) → reloading in place, attempt \(attempt)")
            stallGraceUntil = sessionSeconds + timing.reloadGrace
            lastAdvanceAt = sessionSeconds
            let reloading = openAttempt
            Task { [weak self] in
                await self?.reloadAfterStall(expectedAttempt: reloading, reloadGrace: timing.reloadGrace)
            }
            return false
        case .next(let next):
            if decision.marksStalled, let identity = candidates[candidateIndex].identity {
                StalledSourceStore.remember(identity)
            }
            let cause = StallPolicy.describe(reported) + (decision.decodeBound ? ", decode-bound" : "")
            log("stalled \(Int(frozenFor))s (\(cause)) → switching once to candidate \(next + 1) at the playhead")
            switchRelease(to: next)
            return true
        case .end(let reason):
            fail(reason)
            return true
        }
    }

    /// The title reached its end, or credits that run to it were skipped: save it as finished, then hand over.
    private func completeNaturally() async {
        guard !finished else { return }
        finalReceiptWasNatural = true
        finalReceiptProgress = naturalCompletionProgress()
        captureFinalReceipt()
        let receipt = await finish()
        guard authorityIsCurrent else { return loseAuthority() }
        guard receipt else { return }
        await onNaturalCompletion(playingBingeGroup)
    }

    /// Reads backend health at most once every two seconds on the already-existing lifecycle monitor. Aether's
    /// source snapshot is produced at 1 Hz and AVPlayer access logs/ranges require bounded traversal, so doing this
    /// on the 250 ms progress stream would both duplicate data and perturb the playback being measured. First frame
    /// and finish force one event-boundary snapshot independently of this cadence.
    private func samplePlaybackHealth(force: Bool) {
        guard force || reportedFirstFrame else { return }
        let instant = now()
        guard performanceHealthCadence.claim(at: instant, force: force) else { return }
        let telemetry = backend.telemetry()
        noteDecodePath(telemetry)
        performanceHealth.sample(
            telemetry, stall: backend.stall, at: performanceStarted.duration(to: .now)
        )
    }

    /// Judge what the origin delivered in the current source's first `DeliveryRate.startupWindow` seconds, once.
    /// A shortfall against the release's own bitrate is remembered for this network, so the next automatic Play
    /// picks a release the link can carry (`automaticChoice`). Nothing is downloaded to measure it: these are the
    /// bytes the engine was pulling anyway.
    /// Far below what the release needs, the session moves once to the best ready release that fits
    /// (`PlaybackSession.shortfallSwitch`); returns whether it did, so the monitor of the release left stops.
    /// Each tick also tells the session whether the source is filling, which is what earns a slow first frame
    /// its longer start deadline.
    private func measureStartupDelivery() -> Bool {
        let bytes = backend.sourceBytesFetched
        let telemetry = backend.telemetry()
        playbackSession.sample(originBytes: bytes, bufferSeconds: telemetry?.bufferSeconds,
                               playedMbps: telemetry?.playedBitrateMbps, at: sessionSeconds)
        holdToBuffer(telemetry)
        let waiting = phase != .paused
            && (!hasStarted || backend.state == .buffering || backend.stall == .rebuffering)
        let status = playbackSession.bufferStatus(bufferSeconds: telemetry?.bufferSeconds, waiting: waiting,
                                                  paused: phase == .paused,
                                                  softwareDecode: telemetry?.softwareDecode == true,
                                                  duration: backend.duration, position: progress.time,
                                                  at: sessionSeconds)
        if status != bufferStatus { bufferStatus = status }
        // A pause holds the judgement off, so it never reads as a slow link.
        guard let measured = playbackSession.originDelivered(
            bytes: bytes, at: sessionSeconds, duration: backend.duration,
            paused: backend.state == .paused || phase == .paused
        ) else { return false }
        let current = candidates[candidateIndex]
        log("origin delivered \(String(format: "%.1f", measured)) Mbps in its first "
            + "\(Int(DeliveryRate.startupWindow))s; this release needs more")
        recordDeliveryRate(
            measured,
            .init(needsPreparation: current.measurementNeedsPreparation ?? (current.readiness == .preparable))
        )
        guard let next = playbackSession.shortfallSwitch(measured: measured, duration: backend.duration) else {
            return false
        }
        log("switching once to candidate \(next + 1), which fits the measured rate")
        switchRelease(to: next)
        return true
    }

    /// After an underrun on a link a little short of the release, pause the engine until the lead covers the
    /// shortfall, then play on (`PlaybackSession.holdToBuffer`, as on tvOS). `phase` stays `.playing`: the hold is
    /// not the viewer's pause, and a paused engine is never judged a stall. The viewer's own play/pause ends it.
    private func holdToBuffer(_ telemetry: PlaybackTelemetry?) {
        let step = playbackSession.holdToBuffer(
            bufferSeconds: telemetry?.bufferSeconds, enginePaused: backend.state == .paused,
            started: hasStarted && phase == .playing, softwareDecode: telemetry?.softwareDecode == true,
            duration: backend.duration, position: progress.time, at: sessionSeconds
        )
        switch step {
        case .none:
            return
        case .begin(let target):
            log("ran dry on a short link — holding until \(Int(target.rounded(.up)))s are buffered")
            backend.pause()
        case .release:
            log("hold over with \(Int(telemetry?.bufferSeconds ?? 0))s buffered — playing on")
            backend.play()
        }
    }

    /// The shared session's clock: seconds since this session began, on the injected clock.
    private var sessionSeconds: TimeInterval {
        let elapsed = clockOrigin.duration(to: now())
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    /// An opened source that has shown no frame and no moving playhead within the start timeout. The engine can
    /// report `.playing` (or keep loading) with nothing behind it; without this the viewer is left on a black
    /// picture at 0:00 indefinitely. A pause re-anchors the clock so time spent paused is never counted.
    func neverStarted(state: MobilePlaybackState) -> Bool {
        guard !hasStarted, let openedAt else { return false }
        if state == .paused || phase == .paused {
            self.openedAt = now()
            return false
        }
        let elapsed = openedAt.duration(to: now())
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return playbackSession.hasTimedOutStarting(state: state, started: false, elapsed: seconds)
    }

    /// Same profile-scoped arbitration as tvOS: pause once for each newer remote play, persist immediately, and
    /// leave resuming on this device as an explicit user decision.
    private func pauseForPlaybackElsewhere() async -> Bool {
        guard let session, var watch = remotePause,
              let play = watch.next(session.remotePlays, now: Date()) else { return false }
        remotePause = watch
        playbackSession.endHold()
        backend.pause()
        phase = .paused
        emitPlaybackActivityProgress(.paused, force: true)
        _ = await saveProgress(progress, immediately: true)
        let name = session.playTargets.first(where: { $0.id == play.device })?.name
            .map(Pairing.cleanLabel) ?? ""
        playElsewhereNotice = name.isEmpty ? .anotherDevice : .named(name)
        return true
    }

    /// Serializes ordinary progress receipts and makes the active one independently awaitable by finalization.
    /// The unstructured MainActor task does not inherit a later cancellation of the backend progress loop.
    private func saveProgress(_ tick: PlaybackProgress, immediately: Bool) async -> Bool {
        if let progressPersistenceTask { _ = await progressPersistenceTask.value }
        guard !finished, authorityIsCurrent,
              let fraction = PlaybackProgressPersistencePolicy.fraction(
                  duration: persistenceDuration(for: tick), time: tick.time,
                  content: episode == nil ? .movie : .episode,
                  evidence: evidence(at: tick)
              ) else { return false }
        let attempt = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            return await self.persistProgressReceipt { [weak self] in
                guard let self, !Task.isCancelled else { return false }
                return await self.persistProgress(fraction, tick: tick, immediately: immediately)
            }
        }
        progressPersistenceAttempt = attempt
        progressPersistenceTask = task
        let accepted = await task.value
        if progressPersistenceAttempt == attempt {
            progressPersistenceTask = nil
            progressPersistenceAttempt = nil
        }
        return accepted
    }

    private func persistProgress(_ fraction: Double, tick: PlaybackProgress, immediately: Bool) async -> Bool {
        guard authorityIsCurrent else { return false }
        if let addonVideo {
            guard !addonIsLive else { return true }
            await onAddonProgress?(addonVideo, fraction, tick.time)
            return acceptPersistedProgress(true, fraction: fraction)
        }
        if let episode {
            if let session, session.library === library, let projection = session.episodes {
                let accepted = await session.recordEpisodePlayback(
                    series: item, coord: episode, progress: fraction, seconds: tick.time,
                    playing: phase == .playing, expectedViewing: persistedViewing.viewing,
                    schedulesImmediately: immediately, in: projection, from: library,
                    whilePresenting: presentation
                )
                return acceptPersistedProgress(accepted, fraction: fraction)
            } else if state.localLibrary === library, let projection = state.localEpisodes {
                let accepted = await persistLocalEpisodeProgress(
                    projection, episode: episode, fraction: fraction, tick: tick, immediately: immediately
                )
                return acceptPersistedProgress(accepted, fraction: fraction)
            }
            return false
        }
        let accepted = await library.updateProgress(
            item.identifier, to: fraction, timeSeconds: tick.time,
            playing: phase == .playing, syncsSoon: immediately,
            expectedViewing: persistedViewing.viewing, whilePresenting: presentation
        )
        return acceptPersistedProgress(accepted, fraction: fraction)
    }

    private func persistLocalEpisodeProgress(
        _ projection: EpisodeLibraryModel, episode: EpisodeCoord,
        fraction: Double, tick: PlaybackProgress, immediately: Bool
    ) async -> Bool {
        let playing = phase == .playing
        do {
            if try await projection.record(
                series: item, season: episode.season, episode: episode.episode,
                progress: fraction, seconds: tick.time, playing: playing,
                expectedViewing: persistedViewing.viewing, restampsUnchanged: immediately
            ) {
                await state.publishLocalEpisodeChanges(from: projection)
                return true
            }
            guard !immediately,
                  let held = await projection.playbackReceipt(for: item.identifier, coord: episode),
                  !held.isSuppressedByReset,
                  held.viewing == persistedViewing.viewing,
                  held.progress == fraction, held.seconds == tick.time,
                  held.playing == playing else { return false }
            return true
        } catch { return false }
    }

    private func persistenceDuration(for tick: PlaybackProgress) -> TimeInterval {
        PlaybackProgressPersistencePolicy.duration(source: tick.duration, expected: expectedRuntime)
    }

    private func persistenceDuration(
        for tick: PlaybackProgress, evidence: PlaybackProgressPersistencePolicy.Evidence
    ) -> TimeInterval {
        // Unknown-duration EOF is already authoritative in the shared fraction policy. Do not replace its zero
        // denominator: doing so could turn a valid zero-position EOF signal into an ineligible ordinary fraction.
        evidence.naturallyFinished ? tick.duration : persistenceDuration(for: tick)
    }

    private func acceptPersistedProgress(_ accepted: Bool, fraction: Double) -> Bool {
        guard accepted, authorityIsCurrent else { return false }
        var viewing = persistedViewing.viewing
        if persistedViewing.progress >= LibraryRecord.watchedThreshold,
           fraction < LibraryRecord.watchedThreshold {
            viewing += 1
        }
        persistedViewing = .init(progress: fraction, viewing: viewing)
        return true
    }

    /// A natural AVPlayer end is stronger evidence than a periodic tick. Capture its normalized final progress before
    /// retiring the backend so a rejected write can retry against the same receipt without inventing new evidence.
    private func naturalCompletionProgress() -> PlaybackProgress {
        let itemDuration = backend.duration
        let seconds = Self.completionSeconds(
            itemDuration: itemDuration, progressDuration: progress.duration, progressTime: progress.time
        )
        return PlaybackProgress(time: seconds, duration: seconds)
    }

    private func captureFinalReceipt() {
        guard finalReceiptSnapshot == nil else { return }
        let natural = finalReceiptWasNatural
        let last = finalReceiptProgress ?? progress
        finalReceiptSnapshot = FinalReceiptSnapshot(
            progress: last,
            evidence: natural ? .init(naturallyFinished: true) : evidence(at: last)
        )
    }

    /// The playback evidence for a save at `tick`, with the credits judged as the TV judges them: leaving in the end
    /// credits counts as finishing the title.
    private func evidence(at tick: PlaybackProgress) -> PlaybackProgressPersistencePolicy.Evidence {
        var evidence = progressEvidence
        let chapters = backend.aetherEngine?.mediaChapters.map { (name: $0.name, start: $0.startSeconds) } ?? []
        evidence.creditsReached = WatchCompletion.reachedCredits(
            time: tick.time, duration: tick.duration, outro: skipSegments.byKind[.outro]?.start, chapters: chapters
        )
        return evidence
    }

    /// A read is needed only at the final boundary, and episode lookup is an exact O(1) projection read. A later
    /// viewing is a different playback claim: it must stop this retired session without either overwriting that
    /// viewing or allowing the stale session to hand off to another episode.
    private func finalReceiptDurability(
        _ fraction: Double, snapshot: FinalReceiptSnapshot, readsStore: Bool = false
    ) async -> FinalReceiptDurability {
        guard authorityIsCurrent else { return .authorityLost }
        let progress: Double?
        let seconds: Double?
        let playing: Bool?
        let viewing: Int?
        let isSuppressedByReset: Bool
        if let episode {
            let projection: EpisodeLibraryModel?
            if let session, session.library === library {
                projection = session.episodes
            } else if state.localLibrary === library {
                projection = state.localEpisodes
            } else {
                projection = nil
            }
            let selection = await projection?.playbackReceipt(for: item.identifier, coord: episode)
            progress = selection?.progress
            seconds = selection?.seconds
            playing = selection?.playing
            viewing = selection?.viewing
            isSuppressedByReset = selection?.isSuppressedByReset == true
        } else {
            let record = readsStore
                ? await library.durableRecord(item.identifier)
                : library.record(item.identifier)
            progress = record?.progress.value
            seconds = record?.timeSeconds
            playing = record?.playing
            viewing = record.map { $0.viewing ?? 0 }
            isSuppressedByReset = false
        }
        guard authorityIsCurrent else { return .authorityLost }
        let desiredViewing = expectedViewing(for: fraction)
        if let viewing, viewing > desiredViewing { return .superseded }
        if isSuppressedByReset { return .needsWrite }
        return PlaybackReceiptCoverage.covers(
            progress: progress, seconds: seconds, playing: playing, viewing: viewing,
            desiredProgress: fraction, desiredSeconds: snapshot.progress.time,
            desiredViewing: desiredViewing
        ) ? .durable : .needsWrite
    }

    private func expectedViewing(for desiredProgress: Double) -> Int {
        PlaybackReceiptCoverage.viewing(
            prior: persistedViewing.viewing, priorProgress: persistedViewing.progress, progress: desiredProgress
        )
    }

    // Coalesce all teardown/Next/EOF callers onto one production save. A failed attempt is deliberately forgotten so
    // the visible Try Again action can re-enter the durable store; a successful receipt is retained for idempotence.
    // The outcome branches are the security boundary: no evidence, durable no-op, accepted write, rejection,
    // superseding viewing, and authority loss must remain distinguishable.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func ensureFinalReceipt() async -> FinalReceiptOutcome {
        guard authorityIsCurrent else {
            finalReceiptFailure = nil
            loseAuthority()
            return .authorityLost
        }
        // A cadence write may have entered a replay viewing immediately before EOF/Next. Let it publish the
        // session-owned identity before deciding that the resulting higher viewing belongs to another player.
        if let progressPersistenceTask { _ = await progressPersistenceTask.value }
        guard authorityIsCurrent else {
            finalReceiptFailure = nil
            loseAuthority()
            return .authorityLost
        }
        if hasFinalReceipt { return .accepted }
        if let addonVideo {
            guard !addonIsLive else {
                hasFinalReceipt = true
                return .accepted
            }
            captureFinalReceipt()
            if let snapshot = finalReceiptSnapshot,
               let fraction = PlaybackProgressPersistencePolicy.fraction(
                   duration: persistenceDuration(for: snapshot.progress, evidence: snapshot.evidence),
                   time: snapshot.progress.time,
                   content: .movie, evidence: snapshot.evidence
               ) {
                let receipt = AddonPlaybackReceipt(
                    video: addonVideo, progress: fraction, seconds: snapshot.progress.time,
                    completed: snapshot.evidence.naturallyFinished || fraction >= 0.9,
                    endedAt: Int64(Date().timeIntervalSince1970 * 1_000)
                )
                await onAddonReceipt?(receipt)
            }
            hasFinalReceipt = true
            return .accepted
        }
        if let finalReceiptTask { return await finalReceiptTask.value }
        captureFinalReceipt()
        guard let snapshot = finalReceiptSnapshot else { return .rejected }
        let attempt = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return FinalReceiptOutcome.rejected }
            guard self.authorityIsCurrent else { return .authorityLost }
            guard let fraction = PlaybackProgressPersistencePolicy.fraction(
                duration: self.persistenceDuration(for: snapshot.progress, evidence: snapshot.evidence),
                time: snapshot.progress.time,
                content: self.episode == nil ? .movie : .episode, evidence: snapshot.evidence
            ) else {
                // Opening a release and immediately choosing Next/Done creates no trustworthy playback evidence.
                // There is no mutation to acknowledge, so this is a successful no-write receipt.
                return self.authorityIsCurrent ? .accepted : .authorityLost
            }
            switch await self.finalReceiptDurability(fraction, snapshot: snapshot) {
            case .durable: return .accepted
            case .superseded: return .superseded
            case .authorityLost: return .authorityLost
            case .needsWrite: break
            }
            _ = await self.persistFinalReceipt { [weak self] in
                guard let self, !Task.isCancelled, self.authorityIsCurrent else { return false }
                return await self.persistProgress(fraction, tick: snapshot.progress, immediately: true)
            }
            guard self.authorityIsCurrent else { return .authorityLost }
            switch await self.finalReceiptDurability(fraction, snapshot: snapshot, readsStore: true) {
            case .durable: return .accepted
            case .superseded: return .superseded
            case .authorityLost: return .authorityLost
            case .needsWrite: return .rejected
            }
        }
        finalReceiptAttempt = attempt
        finalReceiptTask = task
        let outcome = await task.value
        guard finalReceiptAttempt == attempt else { return hasFinalReceipt ? .accepted : outcome }
        finalReceiptTask = nil
        finalReceiptAttempt = nil
        switch outcome {
        case .accepted:
            hasFinalReceipt = true
            finalReceiptFailure = nil
        case .rejected:
            finalReceiptFailure = "Your progress couldn’t be saved. Try again before continuing."
            FailureAudit.report(operation: .receipt, kind: .storage, route: .receiptApply,
                                errorClass: .unknown, module: .player)
        case .superseded:
            finalReceiptFailure = nil
            phase = .superseded
        case .authorityLost:
            finalReceiptFailure = nil
            loseAuthority()
        }
        return outcome
    }

    static func completionSeconds(itemDuration: Double?, progressDuration: Double,
                                  progressTime: Double) -> Double {
        for value in [itemDuration, progressDuration, progressTime] {
            if let value, value.isFinite, value > 0 { return value }
        }
        return 0
    }

    private func loseAuthority() {
        if phase != .authorityLost { log("authority lost — showing Profile changed") }
        finishPlaybackActivity(completed: false)
        onPrefetchWindow(false, playingBingeGroup)
        phase = .authorityLost
        playbackTask?.cancel()
        stateTask?.cancel()
        cancelTrackInventoryObservation()
        skipTask?.cancel()
        finalReceiptRecoveryTask?.cancel()
        finalReceiptRecoveryTask = nil
        tearDownPlayback()
    }

    private func fail(_ reason: PlaybackSession.EndReason) {
        log("ended: \(reason.logName) — showing the failure card")
        finishPlaybackActivity(completed: false)
        preparing = nil
        endReason = reason
        phase = .failed(reason.message)
        FailureAudit.report(operation: .playback, kind: .other,
                            errorClass: .mediaError, module: .player)
        tearDownPlayback()
    }

    private func preparePlaybackActivitySession() async {
        guard activitySession == nil, !addonIsLive, !finished else { return }
        let profileID: String
        if let session {
            guard session.activeProfile?.role != .visitor else { return }
            profileID = session.activeProfile?.id.rawValue ?? "owner"
        } else {
            profileID = "owner"
        }

        let created: AddonPlaybackActivitySession
        if let video = addonVideo {
            created = AddonPlaybackActivitySession(
                service: state.addonActivity,
                profileID: profileID,
                policyCheck: { [weak self] in self?.authorityIsCurrent == true },
                content: video.content,
                video: video,
                locator: .addonVideo(video)
            )
        } else {
            guard state.addonActivity.hasEnabledAddon(profileID: profileID, scope: .player)
                || state.addonActivity.hasEnabledAddon(profileID: profileID, scope: .library) else { return }
            guard let imdbID = await state.resolveIMDbIDForActivity(item.identifier),
                  !imdbID.isEmpty, !Task.isCancelled, !finished, authorityIsCurrent else { return }
            let content = AddonContentIdentity.tmdb(item.identifier)
            let video: AddonVideoIdentity
            let locator: AddonActivityLocator
            if let episode {
                video = AddonVideoIdentity(content: content, id: "episode:\(episode.season):\(episode.episode)")
                locator = .tmdbEpisode(imdbID: imdbID, season: episode.season, episode: episode.episode)
            } else {
                video = AddonVideoIdentity(content: content, id: "movie")
                locator = .tmdbMovie(imdbID: imdbID, includeVideo: true)
            }
            created = AddonPlaybackActivitySession(
                service: state.addonActivity,
                profileID: profileID,
                policyCheck: { [weak self] in self?.authorityIsCurrent == true },
                content: content,
                video: video,
                locator: locator
            )
        }

        guard activitySession == nil, !finished, authorityIsCurrent else { return }
        activitySession = created
        if phase == .playing {
            lastEmittedActivityState = .playing
            created.emitPlay(positionSeconds: progress.time, durationSeconds: progress.duration)
        }
    }

    private func emitPlaybackActivityProgress(_ state: AddonActivityProgressState, force: Bool) {
        guard let activitySession else { return }
        lastEmittedActivityState = state
        activitySession.emitProgress(
            state: state,
            positionSeconds: progress.time,
            durationSeconds: progress.duration,
            force: force
        )
    }

    private func finishPlaybackActivity(completed: Bool) {
        activitySetupTask?.cancel()
        activitySetupTask = nil
        guard let session = activitySession else { return }
        activitySession = nil
        let position = progress.time.isFinite ? max(0, progress.time) : 0
        let duration = progress.duration.isFinite ? max(0, progress.duration) : 0
        if completed {
            session.emitCompletion(positionSeconds: position, durationSeconds: duration)
        } else {
            session.end(positionSeconds: position, durationSeconds: duration)
        }
    }

    /// Perform the shared session's next step.
    private func apply(_ decision: PlaybackSession.Decision, after event: String? = nil) {
        log((event.map { "\($0) → " } ?? "") + decision.logName)
        if decision.condemnsCurrent, let identity = candidates[candidateIndex].identity {
            DeadStreamStore.standard.markDead(identity: identity, content: deadContentKey)
        }
        switch decision.step {
        case .end(let reason):
            fail(reason)
        case .next(let next):
            switchRelease(to: next)
        case .open:
            break
        }
    }

    /// What `judgeForeignAudio` has seen of the current release's audio list.
    private struct ForeignAudioWatch {
        var languages: [String?] = []
        var since: TimeInterval = 0
        var judged = false
    }

    /// How long the engine's audio list must stand still before it is judged: it fills in as the file is read, and a
    /// list read half-way would call a release foreign when the matching track simply had not arrived yet.
    static let foreignAudioSettle: TimeInterval = 1.5

    /// Whether the current release's audio has been judged (`judgeForeignAudio`), whatever the answer.
    var foreignAudioJudged: Bool { foreignAudio.judged }

    /// An automatic pick that can only be heard in a language nobody asked for moves on, as on the Apple TV. The
    /// verdict is `TrackAutoPick.foreignOnlyAudio`, judged once per release after the list has settled while playing;
    /// what follows is `PlaybackSession.audioUnsuitable`, which keeps a release the viewer chose. Without the title's
    /// original language nothing is judged, since a film heard in its own language would read as foreign. Returns
    /// whether it moved to another release.
    private func judgeForeignAudio() -> Bool {
        guard !foreignAudio.judged, let original = item.originalLanguage else { return false }
        let languages = backend.audioTracks.map(\.languageCode)
        guard !languages.isEmpty else { return false }
        guard languages == foreignAudio.languages else {
            foreignAudio.languages = languages
            foreignAudio.since = sessionSeconds
            return false
        }
        guard sessionSeconds - foreignAudio.since >= Self.foreignAudioSettle else { return false }
        foreignAudio.judged = true
        guard let found = TrackAutoPick.foreignOnlyAudio(
            trackLanguages: languages, original: original,
            preferred: [preferences.preferredAudioLanguage].compactMap { $0 }, kept: keptAudioLanguage
        ) else { return false }
        let decision = playbackSession.audioUnsuitable()
        apply(decision, after: "source \(candidateIndex) opened with \(found.summary)")
        if case .next = decision.step { return true }
        return false
    }

    /// "Try another source" while the current one prepares with no progress (`SourceAvailability.Preparing`); the
    /// shared session picks which (`PlaybackSession.tryAnother`).
    func tryAnotherSource() {
        guard preparing != nil, !finished else { return }
        let decision = playbackSession.tryAnother()
        if case .next(let next) = decision.step { playbackSession.viewerChosen.insert(next) }
        apply(decision, after: "viewer asked for another source while source \(candidateIndex) prepared")
    }

    /// Add the title (the series, for an episode) to the Watchlist from the end state.
    func addToWatchlist() async {
        await library.setWatchlist(item, listed: true, whilePresenting: presentation)
    }

    /// Move forward to `next`, retiring everything that belonged to the release being left.
    private func switchRelease(to next: Int) {
        let current = candidates[candidateIndex]
        preparing = nil
        playbackSession.move(to: next)
        isSwitchingRelease = true
        onPrefetchWindow(false, current.bingeGroup)
        let resumeAt = progress.time.isFinite ? max(startAt, progress.time) : startAt
        playbackTask?.cancel()
        stateTask?.cancel()
        cancelTrackInventoryObservation()
        skipTask?.cancel()
        backend.stop()
        isSwitchingDecoder = false
        phase = .preparing
        audioTracks = []
        foreignAudio = ForeignAudioWatch()
        subtitleTracks = []
        hearthDeliveryURL = nil
        hearthDeliveryExpiresAt = nil
        hearthTracks = nil
        hearthTrackHandles = [:]
        hearthSessionHealthNotice = nil
        hearthSessionExpired = false
        didAutoPickHearthSubtitle = false
        appliedHearthSidecarURL = nil
        hearthHeartbeatTask?.cancel()
        hearthHeartbeatTask = nil
        clearTransientHearthNotice()
        selectedAudioTrackID = nil
        selectedSubtitleTrackID = nil
        subtitlesAreOff = false
        audioSelectionIsExplicit = false
        subtitleSelectionIsExplicit = false
        decodePathNoted = false
        retireExternalSubtitleLoad()
        selectedExternalSubtitleID = nil
        externalSubtitleCues = []
        externalSubtitleText = nil
        subtitleTimingOffset = 0
        externalSubtitles = availableExternalSubtitles
        retireAutoSkip()
        progressEvidence = .init()
        previousProgressTime = nil
        hasStarted = false
        bufferStatus = nil
        openedAt = nil
        let candidate = candidates[next].stream
        playbackTask = Task { [weak self] in await self?.start(candidate: candidate, at: resumeAt) }
    }

    private func configureAudioSession() {
        audioSessionLease = MobileAudioSessionOwnership.shared.acquire()
    }

    /// One device-log line per step, keyed by a prefix of this session's random id so one playback's lines join.
    /// Never a URL, ticket, header or release name: only indices, codecs, states and Den's own messages.
    private func log(_ message: String) {
        DenLog.shared.info(.player, "mobile play[\(id.uuidString.prefix(8))] \(message)")
    }

    static func stateName(_ state: MobilePlaybackState) -> String {
        switch state {
        case .idle: "idle"
        case .loading: "loading"
        case .buffering: "buffering"
        case .playing: "playing"
        case .paused: "paused"
        case .ended: "ended"
        case .failed: "failed"
        }
    }

    static func phaseName(_ phase: Phase) -> String {
        switch phase {
        case .preparing: "preparing"
        case .playing: "playing"
        case .paused: "paused"
        case .retired: "retired"
        case .failed: "failed"
        case .superseded: "superseded"
        case .authorityLost: "authorityLost"
        }
    }

    private func retireExternalSubtitleLoad() {
        subtitleSelectionGeneration &+= 1
        externalSubtitleLoadTask?.cancel()
        externalSubtitleLoadTask = nil
        pendingExternalSubtitleID = nil
        failedExternalSubtitle = nil
    }

    private func retireAutoSkip() {
        activeSkip = nil
        autoSkipPrompt = nil
        skipSegments = .none
        autoSkipPolicy.reset()
    }

    private func tearDownPlayback() {
        guard !teardownScheduled else { return }
        teardownScheduled = true
        if firstFrameSpan != nil, ScreenMetrics.activeTransitionRoute == .player {
            ScreenMetrics.cancelTransition()
        }
        firstFrameSpan.map(Perf.discard)
        firstFrameSpan = nil
        retireAutoSkip()
        if let hearthPlayback { Task { await hearthPlayback.close() } }
        cancelTrackInventoryObservation()
        prepareForDismissal()
        let retirement = backend.retirementPlan()
        AVPlayerRetirementQueue.shared.retire(
            id: id, detach: retirement.detach, finalize: retirement.finalize
        )
        guard let audioSessionLease else { return }
        self.audioSessionLease = nil
        MobileAudioSessionOwnership.shared.release(audioSessionLease)
    }
}
