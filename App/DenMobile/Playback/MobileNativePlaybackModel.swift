import AVFoundation
import Combine
import DenKit
import DenLibraryClient
import Foundation
import Observation
import UIKit
// The handoff coordinator. The authority-bound session it opens is in MobileNativePlayerSession.swift, which keeps
// the subtitle-timing lease's fields file-private.
// swiftlint:disable file_length

typealias MobilePlayerRetirementQueue = AVPlayerRetirementQueue
typealias MobileFinalReceiptPersistence = @MainActor @Sendable (
    @escaping @MainActor @Sendable () async -> Bool
) async -> Bool
typealias MobileNextEpisodeSkipWarm = @MainActor @Sendable (
    MobileAppState, MediaItem, EpisodeCoord, TimeInterval?
) async -> SkipSegments
typealias MobileCurrentPlaySkipLoad = @MainActor @Sendable (
    MobileAppState, MediaItem, EpisodeCoord?, TimeInterval?
) async -> SkipSegments
typealias MobilePlaybackPerformanceReporter = @MainActor @Sendable (
    PerformanceAudit.Stage, PerformanceAudit.Playback
) -> Void

struct MobileEpisodeRuntimeContext: Sendable, Equatable {
    let exact: [EpisodeCoord: Int]
    let seriesFallback: Int?
    private let airDates: [EpisodeCoord: Date]

    init(episodes: [Episode], seriesFallback: Int?) {
        airDates = episodes.reduce(into: [:]) { result, episode in
            guard let airDate = episode.airDate else { return }
            result[EpisodeCoord(season: episode.seasonNumber, episode: episode.episodeNumber)] = airDate
        }
        exact = episodes.reduce(into: [:]) { result, episode in
            guard let runtime = episode.runtime, runtime > 0 else { return }
            result[EpisodeCoord(season: episode.seasonNumber, episode: episode.episodeNumber)] = runtime
        }
        self.seriesFallback = seriesFallback.flatMap { $0 > 0 ? $0 : nil }
    }

    func runtimeMinutes(for episode: EpisodeCoord) -> Int? { exact[episode] ?? seriesFallback }

    func airWindow(for episode: EpisodeCoord) -> AirWindow { AirWindow.of(airDate: airDates[episode]) }
}

@MainActor
protocol MobileSharePlayPlayerCoordinating: AnyObject {
    /// Coordinates every player the publisher emits with the group session until the token is cancelled.
    func follow(_ players: AnyPublisher<AVPlayer?, Never>) -> AnyCancellable
}

extension DenSharePlayCenter: MobileSharePlayPlayerCoordinating {}

/// `setActive` is an XPC round trip to mediaserverd. Keep it off the UI actor and serialize it so a rapid reopen's
/// activation is ordered after an older session's release rather than being undone by it.
private enum MobilePlaybackAudioSession {
    static let queue = DispatchQueue(label: "fi.oxy.den.mobile.audio-session", qos: .userInitiated)

    static func activate() {
        queue.async {
            do {
                let audio = AVAudioSession.sharedInstance()
                try audio.setCategory(.playback, mode: .moviePlayback,
                                      options: MobileNativePlayerSession.audioSessionCategoryOptions)
                try audio.setActive(true)
            } catch {
                DenLog.shared.warning(.player, "mobile audio activation failed: \(error.localizedDescription)")
            }
        }
    }

    static func deactivate() {
        queue.async {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                DenLog.shared.warning(.player, "mobile audio session teardown failed: \(error.localizedDescription)")
            }
        }
    }
}

@MainActor
final class MobileAudioSessionOwnership {
    static let shared = MobileAudioSessionOwnership(
        activate: MobilePlaybackAudioSession.activate,
        deactivate: MobilePlaybackAudioSession.deactivate
    )
    private var owners = Set<UUID>()
    private let activate: () -> Void
    private let deactivate: () -> Void

    init(activate: @escaping () -> Void, deactivate: @escaping () -> Void) {
        self.activate = activate
        self.deactivate = deactivate
    }

    func acquire() -> UUID {
        let lease = UUID()
        let wasEmpty = owners.isEmpty
        owners.insert(lease)
        if wasEmpty { activate() }
        return lease
    }

    func release(_ lease: UUID) {
        guard owners.remove(lease) != nil, owners.isEmpty else { return }
        deactivate()
    }
}

@MainActor
enum MobilePlaybackFinalizer {
    static func finish(retire: () -> Void, save: () async -> Bool) async -> Bool {
        // The receipt is captured by the caller before this boundary. Release the decoder, media item and audio
        // lease before a filesystem/XPC save can stall; persistence only needs that immutable value and authority.
        retire()
        return await save()
    }
}

/// Own the dismissed player only through finalization. The coordinator's unstructured task retains this holder,
/// not the decoder/session graph, and `finish()` drops that graph before its lightweight recovery receipt is
/// published back into coordinator state.
@MainActor
private final class MobileDismissedPlayerRetirement {
    private var session: MobileNativePlayerSession?

    init(_ session: MobileNativePlayerSession) {
        self.session = session
    }

    func finish() async -> MobileDismissedFinalReceipt? {
        guard let session else { return nil }
        defer { self.session = nil }
        guard !(await session.finish()) else { return nil }
        return session.dismissedFinalReceipt()
    }
}

@MainActor
@Observable
// The coordinator owns source selection, authority fencing and handoff lifetime as one serialized state machine.
// swiftlint:disable:next type_body_length
final class MobileNativePlaybackCoordinator {
    enum Phase: Equatable {
        case idle
        case resolving
        case choosing
        case unavailable(String)
        case failed(String)
    }

    /// What Play can promise for one title (or episode), from the source list last resolved for it.
    struct PlayAvailability: Equatable {
        let item: MediaIdentifier
        let episode: EpisodeCoord?
        let button: SourceAvailability.PlayButton
        /// The best tier among the sources that need preparing (`SourceAvailability.bestPreparationTier`).
        var preparationTier: SourceAvailabilityTier?
    }

    private(set) var phase: Phase = .idle
    private(set) var choices: [MobilePlaybackSource] = []
    /// Set by each resolved list (`SourceAvailability.playButton`); never fetched for the button's sake.
    private(set) var playAvailability: PlayAvailability?
    private(set) var isReleasePickerPresented = false
    private(set) var sourceNotice: MobileSourceNotice?
    private(set) var cinemaRecoveryAvailable = false
    var sourceRefreshNotice: String? { sourceNotice?.message }
    private(set) var handoffFailure: String?
    private(set) var dismissedFinalReceiptFailure: String?
    var player: MobileNativePlayerSession?
    @ObservationIgnored private let backendFactory: @MainActor () -> MobilePlaybackBackend
    @ObservationIgnored private let persistFinalReceipt: MobileFinalReceiptPersistence
    @ObservationIgnored private let persistProgressReceipt: MobileFinalReceiptPersistence
    @ObservationIgnored private let sharePlay: MobileSharePlayPlayerCoordinating
    @ObservationIgnored private let nextEpisodeSkipWarm: MobileNextEpisodeSkipWarm
    @ObservationIgnored private let performanceReporter: MobilePlaybackPerformanceReporter
    private var generation: UInt64 = 0
    private var pending: Pending?
    private var active: Pending?
    private var activeChoices: [MobilePlaybackSource] = []
    private var consecutiveAutoAdvances = 0
    @ObservationIgnored private var handoffTask: Task<Void, Never>?
    private var handoff: Handoff?
    @ObservationIgnored private var nextWarmTask: Task<Void, Never>?
    private var nextWarmGeneration: UInt64 = 0
    private var nextWarmAttempt: (sessionID: UUID, group: String)?
    private var speculativePlaybackWorkActive = true
    @ObservationIgnored private var dismissedFinalReceipt: MobileDismissedFinalReceipt?
    @ObservationIgnored private var dismissedFinalReceiptTask: Task<Void, Never>?
    var dismissedFinalReceiptRetryAvailable: Bool { dismissedFinalReceipt?.canRetry == true }
    var resolvedStartAt: TimeInterval? { pending?.startAt }
    /// How long the source lookup in flight has waited (den-core `source_wait`); nil when none is out.
    private(set) var sourceWait: SourceWaitPhase?
    /// The clock the wait policy runs on. Injected by tests so no test sleeps.
    @ObservationIgnored var sourceWaitTimer = SourceWaitTimer()
    @ObservationIgnored private var sourceLookup: Task<SourceLookupEnd<MobilePlaybackSourceResolution>, Never>?
    @ObservationIgnored private var sourceLookupOwner: UUID?
    /// 0 for a lookup a viewer started, 1 for its one automatic retry.
    @ObservationIgnored private var sourceAttempt = 0
    @ObservationIgnored private var runsAutomaticRetry = false
    /// The lookup a reconnection may run once more: the picker's, the refresh behind a playing release, or a
    /// change of release. Never a handoff, which owns its own failure path.
    @ObservationIgnored private var replaySourceLookup: (@MainActor () async -> Void)?
    @ObservationIgnored private var automaticSourceRetry: Task<Void, Never>?
    private struct Pending {
        let id: UUID
        let state: MobileAppState
        let library: LibraryModel
        let context: MobileContentContext
        let presentation: LibraryModel.PresentationLease
        let item: MediaItem
        let episode: EpisodeCoord?
        let startAt: TimeInterval
        let expectedRuntime: TimeInterval?
        let runtimeContext: MobileEpisodeRuntimeContext?
        let request: MobilePlaybackSourceRequest
        let resolver: any MobilePlaybackSourceResolving
    }
    private struct Handoff: Equatable {
        let id: UUID
        let sessionID: UUID
        let playbackID: UUID
        let sourceID: String
        let bingeGroup: String?
        let resolution: Resolution
    }
    private enum ResolutionMode: Equatable {
        case manualPicker
        case automatic
        case handoff

        var automaticallyChooses: Bool { self == .automatic }
        var isManualPicker: Bool { self == .manualPicker }
        var isHandoff: Bool { self == .handoff }
    }
    private static let handoffResolutionFailure =
        "Den couldn’t verify whether another episode follows. Try again."

    init(
        backendFactory: @escaping @MainActor () -> MobilePlaybackBackend = { MobilePlaybackBackend() },
        persistFinalReceipt: @escaping MobileFinalReceiptPersistence = { operation in await operation() },
        persistProgressReceipt: @escaping MobileFinalReceiptPersistence = { operation in await operation() },
        sharePlay: MobileSharePlayPlayerCoordinating = DenSharePlayCenter.shared,
        nextEpisodeSkipWarm: @escaping MobileNextEpisodeSkipWarm = { state, item, episode, duration in
            await state.skipSegments(for: item, episode: episode, duration: duration)
        },
        performanceReporter: @escaping MobilePlaybackPerformanceReporter = { stage, playback in
            PerformanceAudit.report(journey: .playback, stage: stage, route: .player, playback: playback)
        }
    ) {
        self.backendFactory = backendFactory
        self.persistFinalReceipt = persistFinalReceipt
        self.persistProgressReceipt = persistProgressReceipt
        self.sharePlay = sharePlay
        self.nextEpisodeSkipWarm = nextEpisodeSkipWarm
        self.performanceReporter = performanceReporter
    }

    func makeAddonBackend() -> MobilePlaybackBackend { backendFactory() }
    var sharePlayForAddon: MobileSharePlayPlayerCoordinating { sharePlay }

    func presentAddonPlayer(_ session: MobileNativePlayerSession) {
        let replaced = player
        player = session
        active = nil
        pending = nil
        activeChoices = []
        isReleasePickerPresented = false
        phase = .idle
        if let replaced, replaced !== session {
            replaced.prepareForDismissal()
        }
    }
    // Public composition seam used by detail views; grouping these independent inputs would only obscure call sites.
    // swiftlint:disable:next function_parameter_count
    func begin(
        item: MediaItem, episode: EpisodeCoord?, runtimeMinutes: Int?, state: MobileAppState,
        library: LibraryModel, context: MobileContentContext, automaticallyChoose: Bool = false, fresh: Bool = false,
        allowCinemaRecordings: Bool = false,
        runtimeContext: MobileEpisodeRuntimeContext? = nil
    ) async {
        cancelHandoff()
        handoffFailure = nil
        consecutiveAutoAdvances = 0
        // Playing a followed title takes it off Home's follows row.
        state.followUpdates.opened(item.identifier, state: state, library: library)
        _ = await begin(
            item: item, episode: episode, runtimeMinutes: runtimeMinutes, state: state,
            library: library, context: context,
            resolutionMode: automaticallyChoose ? .automatic : .manualPicker, fresh: fresh,
            allowCinemaRecordings: allowCinemaRecordings, handoffID: nil,
            hearthContinuityID: nil, runtimeContext: runtimeContext
        )
    }

    // Internal playback continuation keeps the coordinator's exact handoff claim across source awaits.
    @discardableResult
    // swiftlint:disable:next function_parameter_count cyclomatic_complexity function_body_length
    private func begin(
        item: MediaItem, episode: EpisodeCoord?, runtimeMinutes: Int?, state: MobileAppState,
        library: LibraryModel, context: MobileContentContext, resolutionMode: ResolutionMode, fresh: Bool,
        allowCinemaRecordings: Bool = false,
        handoffID: UUID?, hearthContinuityID: String?, runtimeContext: MobileEpisodeRuntimeContext?
    ) async -> UInt64 {
        retireNextWarm()
        generation &+= 1
        let expected = generation
        guard context.isCurrent(in: state, library: library),
              let presentation = library.presentationLease(for: item.identifier),
              item.mediaType != .person,
              item.mediaType != .tv || episode != nil else {
            fail("Select an exact episode before playing on this device.")
            return expected
        }
        let request = MobilePlaybackSourceRequest(
            item: item, episode: episode, fresh: fresh, earlyAnswer: true,
            allowCinemaRecordings: allowCinemaRecordings,
            automaticSelection: resolutionMode.automaticallyChooses,
            hearthContinuityID: hearthContinuityID
                ?? episode.map { _ in "apple-\(UUID().uuidString.lowercased())" },
            authority: state.playbackSourceAuthority(for: context),
            airWindow: episode.flatMap { runtimeContext?.airWindow(for: $0) } ?? .aired
        )
        guard request.hasExactCoordinates else {
            fail("This title doesn’t have a playable episode coordinate.")
            return expected
        }
        let canRetain = fresh && pending.map {
            $0.request.identifier == request.identifier
                && $0.request.season == request.season && $0.request.episode == request.episode
        } == true
        let retainedChoices = canRetain ? choices : []
        let retainedPending = canRetain ? pending : nil
        phase = .resolving
        if !fresh {
            choices = []
            activeChoices = []
            sourceNotice = nil
        }
        isReleasePickerPresented = false
        let startAt = await Self.resumeStart(
            item: item, episode: episode, runtimeMinutes: runtimeMinutes, runtimeContext: runtimeContext,
            state: state, library: library, context: context
        )
        guard operationIsCurrent(expected, handoffID: handoffID) else { return expected }
        guard context.isCurrent(in: state, library: library),
              library.permitsPresentation(presentation) else {
            fail("The active profile changed. Choose the title again.")
            return expected
        }
        guard request.authority == state.playbackSourceAuthority(for: context) else {
            fail("The source capability changed. Choose the title again.")
            return expected
        }
        let resolver = state.playbackSources
        let availability = state.availability
        let availabilityAuthority = availability.captureAuthority()
        if !resolutionMode.isHandoff {
            replaySourceLookup = { [weak self] in
                _ = await self?.begin(item: item, episode: episode, runtimeMinutes: runtimeMinutes, state: state,
                                      library: library, context: context, resolutionMode: resolutionMode,
                                      fresh: fresh, allowCinemaRecordings: allowCinemaRecordings,
                                      handoffID: nil, hearthContinuityID: request.hearthContinuityID,
                                      runtimeContext: runtimeContext)
            }
        }
        let result = await timedResolve(resolver, request)
        guard operationIsCurrent(expected, handoffID: handoffID) else { return expected }
        guard context.isCurrent(in: state, library: library),
              library.permitsPresentation(presentation) else {
            fail("The active profile changed. Choose the title again.")
            return expected
        }
        guard request.authority == state.playbackSourceAuthority(for: context) else {
            fail("The source capability changed. Choose the title again.")
            return expected
        }
        switch result {
        case .onlyCinemaRecordings:
            availability.confirm(item.identifier, episode: episode,
                                 state: .unavailableFor(.onlyCinemaRecordings),
                                 authority: availabilityAuthority)
            cinemaRecoveryAvailable = true
            phase = .unavailable("Only cinema recordings so far — poor picture and sound.")
            return expected
        case .sources(let resolved, let caveat):
            cinemaRecoveryAvailable = false
            sourceNotice = caveat == .none ? nil : .coverage(caveat)
            // An authoritative list heals the poster's fade, for the film or the series' episode asked for.
            if !resolved.isEmpty {
                availability.confirm(item.identifier, episode: episode, available: true,
                                     authority: availabilityAuthority)
            }
            let native = Self.validSources(resolved)
            if resolved.isEmpty {
                choices = []
                pending = nil
                if resolutionMode.isHandoff {
                    sourceNotice = nil
                    phase = .failed(Self.handoffResolutionFailure)
                } else {
                    phase = fresh || resolutionMode.isManualPicker
                        ? .choosing
                        : .unavailable("No playable release is available for this title.")
                }
                return expected
            }
            guard !native.isEmpty else {
                fail(resolutionMode.isHandoff
                     ? Self.handoffResolutionFailure
                     : "No playable release is available from the current sources.")
                return expected
            }
            choices = native
            let playButton = SourceAvailability.playButton(native.map(\.availability))
            playAvailability = PlayAvailability(
                item: item.identifier, episode: episode, button: playButton,
                preparationTier: SourceAvailability.bestPreparationTier(
                    native.map { ($0.availability, $0.facts.availabilityTier) }))
            pending = Pending(
                id: UUID(), state: state, library: library, context: context, presentation: presentation,
                item: item, episode: episode, startAt: startAt,
                expectedRuntime: Self.expectedRuntime(minutes: runtimeMinutes), runtimeContext: runtimeContext,
                request: request, resolver: resolver
            )
            phase = .choosing
            if resolutionMode.automaticallyChooses, let pick = Self.automaticChoice(
                native, runtime: Self.expectedRuntime(minutes: runtimeMinutes),
                ceilingMbps: DeliveryRateStore.ceiling(
                    .ready, network: .init(reachesHome: OriginRoutes.shared.reachesHome)
                )
            ) {
                return await choose(pick, handoffID: handoffID, viewerChosen: pick.lastPlayed)
            } else if resolutionMode.automaticallyChooses, playButton == .notAvailable {
                phase = .unavailable("Not available to play right now")
            }
        case .limited(let message):
            if resolutionMode.isHandoff {
                choices = []
                pending = nil
                sourceNotice = nil
                phase = .failed(Self.handoffResolutionFailure)
            } else {
                choices = retainedChoices
                pending = retainedPending
                sourceNotice = .limited(message)
                phase = .choosing
            }
        case .unknown(let message):
            resolveNoChoices(
                mode: resolutionMode, retainedChoices: retainedChoices, retainedPending: retainedPending,
                notice: .unknown(message), automaticPhase: .failed(message), fresh: fresh,
                publishesAutomaticNotice: true
            )
        case .unsupported(let message):
            resolveNoChoices(
                mode: resolutionMode, retainedChoices: retainedChoices, retainedPending: retainedPending,
                notice: .unsupported(message), automaticPhase: .unavailable(message), fresh: fresh,
                publishesAutomaticNotice: true
            )
        case .unavailable(let message):
            resolveNoChoices(
                mode: resolutionMode, retainedChoices: retainedChoices, retainedPending: retainedPending,
                notice: .unavailable(message), automaticPhase: .unavailable(message), fresh: fresh
            )
        case .failed(let message):
            resolveNoChoices(
                mode: resolutionMode, retainedChoices: retainedChoices, retainedPending: retainedPending,
                notice: .failed(message), automaticPhase: .failed(message), fresh: fresh
            )
        }
        return expected
    }

    func offerCinemaRecovery() { cinemaRecoveryAvailable = true }
    func dismissCinemaRecovery() { cinemaRecoveryAvailable = false }

    private func resolveNoChoices(
        mode: ResolutionMode, retainedChoices: [MobilePlaybackSource], retainedPending: Pending?,
        notice: MobileSourceNotice, automaticPhase: Phase, fresh: Bool = false,
        publishesAutomaticNotice: Bool = false
    ) {
        choices = mode.isHandoff ? [] : retainedChoices
        pending = mode.isHandoff ? nil : retainedPending
        if mode.isHandoff {
            sourceNotice = nil
            phase = .failed(Self.handoffResolutionFailure)
        } else if fresh || mode.isManualPicker {
            sourceNotice = notice
            phase = .choosing
        } else {
            if publishesAutomaticNotice { sourceNotice = notice }
            phase = automaticPhase
        }
    }
    // Source preparation deliberately keeps every authority check adjacent to the async boundary it fences.
    func choose(_ source: MobilePlaybackSource) async {
        cancelHandoff()
        // A release picked while a refresh is out ends that refresh: its list could only replace the one chosen from.
        cancelSourceLookup()
        handoffFailure = nil
        _ = await choose(source, handoffID: nil, viewerChosen: true)
    }

    /// `viewerChosen`: the release was picked from the list or is the one this title was last played from, so it plays
    /// on whatever its audio; an automatic pick moves on from audio only in a foreign language.
    @discardableResult
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func choose(_ source: MobilePlaybackSource, handoffID: UUID?, viewerChosen: Bool) async -> UInt64 {
        guard let pending else {
            fail("That release is no longer available. Choose the title again.")
            return generation
        }
        guard choices.contains(source) else {
            fail("That release changed. Choose it again.")
            return generation
        }
        guard source.canPlay else {
            fail("That source is not ready to play yet.")
            return generation
        }
        guard pendingAuthorityIsCurrent(pending) else {
            fail("The active profile changed. Choose the title again.")
            return generation
        }
        let availableChoices = choices
        generation &+= 1
        let expected = generation
        isReleasePickerPresented = false
        phase = .resolving
        choices = []
        let resolution = await pending.resolver.prepare(choiceID: source.id, for: pending.request)
        guard operationIsCurrent(expected, handoffID: handoffID) else { return expected }
        guard pendingAuthorityIsCurrent(pending) else {
            fail("The active profile changed. Choose the title again.")
            return expected
        }
        switch resolution {
        case .plan(let plan) where plan.choice == source:
            let replacedPlayer = player
            let paired = pending.state.pairedLibrarySession
            let session = paired?.library === pending.library ? paired : nil
            let preferences: PairedPlaybackPreferences
            let authorityRevision: Int?
            if let session {
                guard session.library === pending.library,
                      let synced = session.playbackPreferences else {
                    fail("Playback settings are not freshly synced. Sync this profile and try again.")
                    return expected
                }
                preferences = synced
                authorityRevision = session.metadataAuthorityRevision
            } else {
                guard pending.state.localLibrary === pending.library else {
                    fail("The active library changed. Choose the title again.")
                    return expected
                }
                preferences = PairedPlaybackPreferences()
                authorityRevision = nil
            }
            let projection = session?.episodes ?? pending.state.localEpisodes
            let initialViewing: MobileNativePlayerSession.PlaybackViewing
            if let episode = pending.episode, let projection,
               let receipt = await projection.playbackReceipt(for: pending.item.identifier, coord: episode) {
                initialViewing = .init(progress: receipt.progress, viewing: receipt.viewing)
            } else if pending.episode == nil,
                      let record = await pending.library.durableRecord(pending.item.identifier) {
                initialViewing = .init(progress: record.progress.value, viewing: record.viewing ?? 0)
            } else {
                initialViewing = .init(progress: 0, viewing: 0)
            }
            guard operationIsCurrent(expected, handoffID: handoffID) else { return expected }
            guard pendingAuthorityIsCurrent(pending) else {
                fail("The active profile changed. Choose the title again.")
                return expected
            }
            let nextEpisode = await Self.episode(
                after: pending.episode, series: pending.item.identifier, in: projection
            )
            guard operationIsCurrent(expected, handoffID: handoffID) else { return expected }
            guard pendingAuthorityIsCurrent(pending) else {
                fail("The active profile changed. Choose the title again.")
                return expected
            }
            let replacementID = UUID()
            let playbackID = pending.id
            let replacement = MobileNativePlayerSession(
                id: replacementID,
                plan: plan, item: pending.item, episode: pending.episode, startAt: pending.startAt,
                expectedRuntime: pending.expectedRuntime,
                state: pending.state, library: pending.library, context: pending.context,
                session: session, metadataAuthorityRevision: authorityRevision,
                presentation: pending.presentation,
                preferences: preferences, nextEpisode: nextEpisode, initialViewing: initialViewing,
                firstReleaseIsViewers: viewerChosen,
                backend: backendFactory(), sharePlay: sharePlay,
                persistFinalReceipt: persistFinalReceipt,
                persistProgressReceipt: persistProgressReceipt,
                onNaturalCompletion: { [weak self] bingeGroup in
                    self?.requestNaturalCompletion(
                        sessionID: replacementID, playbackID: playbackID, source: source,
                        bingeGroup: bingeGroup
                    )
                },
                onManualNext: { [weak self] next, bingeGroup in
                    self?.requestManualAdvance(
                        to: next, sessionID: replacementID, playbackID: playbackID, source: source,
                        bingeGroup: bingeGroup
                    )
                },
                onPrefetchWindow: { [weak self] eligible, bingeGroup in
                    self?.updateNextWarm(
                        eligible: eligible, sessionID: replacementID, playbackID: playbackID,
                        bingeGroup: bingeGroup
                    )
                }
            )
            player = replacement
            active = pending
            // Preparation may consume the resolver's only authority-bound batch. Never republish display-only
            // choices after their private preparation capability has been retired.
            activeChoices = pending.resolver.canPrepareCachedChoices(for: pending.request)
                ? availableChoices : []
            self.pending = nil
            phase = .idle
            if let replacedPlayer, replacedPlayer !== replacement {
                replacedPlayer.prepareForDismissal()
                Task { await replacedPlayer.finish() }
            }
        case .plan:
            fail("That release changed. Choose it again.")
        case .unavailable(let message): phase = .unavailable(message)
        case .failed(let message): phase = .failed(message)
        }
        return expected
    }

    func dismissPlayer() {
        cancelHandoff()
        cancelSourceLookup()
        handoffFailure = nil
        generation &+= 1
        let closing = player
        closing?.prepareForDismissal()
        player = nil
        active = nil
        pending = nil
        choices = []
        activeChoices = []
        sourceNotice = nil
        isReleasePickerPresented = false
        phase = .idle
        guard let closing else { return }
        DenLog.shared.info(.player, "mobile play[\(closing.id.uuidString.prefix(8))] player dismissed "
            + "phase=\(MobileNativePlayerSession.phaseName(closing.phase))")
        let retirement = MobileDismissedPlayerRetirement(closing)
        Task { [weak self] in
            guard let receipt = await retirement.finish() else { return }
            self?.publishDismissedFinalReceipt(receipt)
        }
    }

    /// The household's library, profile, policy or add-on projection is about to change. Every control sync
    /// re-projects the add-ons, and the notice fires before the change has landed, so this alone never ends
    /// playback: a player keeps running, and once the change has landed it stops behind its "Profile changed"
    /// card only if its own authority went with it. Source work not yet behind a player is retired.
    func playbackAuthorityWillChange() {
        guard let current = player else { return dismissPlayer() }
        Task { @MainActor [weak self] in
            guard let self, self.player === current, !current.retainsPlaybackAuthority else { return }
            DenLog.shared.info(.player, "mobile player: playback authority changed — stopping with notice")
            current.settleAuthorityLoss()
        }
    }

    /// Scene activity gates speculative network work without changing background playback or audio policy.
    func setSpeculativePlaybackWorkActive(_ active: Bool) {
        speculativePlaybackWorkActive = active
        if !active { retireNextWarm() }
    }

    func retryDismissedFinalReceipt() {
        guard dismissedFinalReceiptTask == nil, let receipt = dismissedFinalReceipt,
              receipt.canRetry else { return }
        // Alert actions dismiss their presentation. Clear the visible failure while this exact receipt is in flight;
        // rejection publishes it again, while success leaves it gone.
        dismissedFinalReceiptFailure = nil
        dismissedFinalReceiptTask = Task { @MainActor [weak self] in
            let outcome = await receipt.retry()
            guard let self else { return }
            self.dismissedFinalReceiptTask = nil
            guard self.dismissedFinalReceipt === receipt else { return }
            switch outcome {
            case .accepted, .superseded, .authorityLost:
                self.dismissedFinalReceipt = nil
                self.dismissedFinalReceiptFailure = nil
            case .rejected:
                self.dismissedFinalReceiptFailure = receipt.message
            }
        }
    }

    func abandonDismissedFinalReceipt() {
        dismissedFinalReceipt = nil
        dismissedFinalReceiptFailure = nil
    }

    private func publishDismissedFinalReceipt(_ receipt: MobileDismissedFinalReceipt) {
        // A system alert blocks another ordinary close until this receipt is retried or explicitly abandoned. Keep
        // the first failure if synthetic overlapping dismissals complete together; never silently replace its claim.
        guard dismissedFinalReceipt == nil else { return }
        dismissedFinalReceipt = receipt
        dismissedFinalReceiptFailure = receipt.message
    }

    // Replacement preserves the active player until every distinct source outcome has been classified.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func changeSource() async {
        cancelHandoff()
        handoffFailure = nil
        guard let current = player, var replay = active,
              pendingAuthorityIsCurrent(replay) else {
            fail("The active profile changed. Choose the title again.")
            return
        }
        let resume = current.progress.time.isFinite ? max(0, current.progress.time) : replay.startAt
        generation &+= 1
        let expected = generation
        replay = Pending(id: UUID(), state: replay.state, library: replay.library, context: replay.context,
                         presentation: replay.presentation,
                         item: replay.item, episode: replay.episode, startAt: resume,
                         expectedRuntime: replay.expectedRuntime, runtimeContext: replay.runtimeContext,
                         request: replay.request, resolver: replay.resolver)
        pending = replay
        isReleasePickerPresented = true
        if !activeChoices.isEmpty,
           replay.resolver.canPrepareCachedChoices(for: replay.request) {
            choices = activeChoices
            phase = .choosing
            return
        }
        activeChoices = []
        choices = []
        phase = .resolving
        replaySourceLookup = { [weak self] in await self?.changeSource() }
        let result = await timedResolve(replay.resolver, replay.request)
        guard generation == expected, !Task.isCancelled else { return }
        guard pendingAuthorityIsCurrent(replay) else {
            fail("The active profile changed. Choose the title again.")
            return
        }
        switch result {
        case .onlyCinemaRecordings:
            sourceNotice = .unavailable("Only cinema recordings so far — poor picture and sound.")
            cinemaRecoveryAvailable = true
            phase = .choosing
        case .sources(let resolved, let caveat):
            let native = Self.validSources(resolved)
            guard !native.isEmpty else { return fail("No Apple-compatible source is available.") }
            choices = native
            sourceNotice = caveat == .none ? nil : .coverage(caveat)
            pending = replay
            phase = .choosing
        case .unknown(let message):
            sourceNotice = .unknown(message)
            phase = .choosing
        case .unsupported(let message):
            sourceNotice = .unsupported(message)
            phase = .choosing
        case .limited(let message):
            sourceNotice = .limited(message)
            phase = .choosing
        case .unavailable(let message):
            sourceNotice = .unavailable(message)
            phase = .choosing
        case .failed(let message):
            sourceNotice = .failed(message)
            phase = .choosing
        }
    }

    // Rechecks the list behind the active player's release picker without surrendering playback. The current
    // choices remain selectable while the request is in flight and after a refused answer; only an authoritative
    // answer captured under the same profile/source authority may replace the list used for a later handoff.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func retryActiveSourceRefresh() async {
        cancelHandoff()
        handoffFailure = nil
        guard let current = player, let replay = active,
              pendingAuthorityIsCurrent(replay) else { return }
        let authority = replay.state.playbackSourceAuthority(for: replay.context)
        guard authority != .unavailable else { return }
        let request = MobilePlaybackSourceRequest(
            item: replay.item, episode: replay.episode, fresh: true, earlyAnswer: true, authority: authority
        )
        guard request.hasExactCoordinates else { return }

        let retainedChoices = choices
        let retainedPending = pending
        let retainedNotice = sourceNotice
        let resume = current.progress.time.isFinite ? max(0, current.progress.time) : replay.startAt
        let refreshed = Pending(
            id: replay.id, state: replay.state, library: replay.library, context: replay.context,
            presentation: replay.presentation,
            item: replay.item, episode: replay.episode, startAt: resume,
            expectedRuntime: replay.expectedRuntime, runtimeContext: replay.runtimeContext,
            request: request, resolver: replay.resolver
        )
        generation &+= 1
        let expected = generation
        isReleasePickerPresented = true
        phase = .resolving

        replaySourceLookup = { [weak self] in await self?.retryActiveSourceRefresh() }
        let result = await timedResolve(replay.resolver, request)
        guard generation == expected, !Task.isCancelled, player === current, active?.id == replay.id else { return }
        guard pendingAuthorityIsCurrent(replay),
              request.authority == replay.state.playbackSourceAuthority(for: replay.context) else {
            choices = retainedChoices
            pending = retainedPending
            sourceNotice = retainedNotice
            phase = .choosing
            return
        }

        switch result {
        case .onlyCinemaRecordings:
            sourceNotice = .unavailable("Only cinema recordings so far — poor picture and sound.")
            cinemaRecoveryAvailable = true
            phase = .choosing
        case .sources(let resolved, let caveat):
            let native = Self.validSources(resolved)
            if !resolved.isEmpty, native.isEmpty {
                sourceNotice = .unavailable("Releases were found, but none can play on this device.")
                phase = .choosing
                return
            }
            choices = native
            activeChoices = native
            pending = native.isEmpty ? nil : refreshed
            if !native.isEmpty { active = refreshed }
            sourceNotice = caveat == .none ? nil : .coverage(caveat)
            phase = .choosing
        case .unknown(let message):
            sourceNotice = .unknown(message)
            phase = .choosing
        case .unsupported(let message):
            sourceNotice = .unsupported(message)
            phase = .choosing
        case .limited(let message):
            sourceNotice = .limited(message)
            phase = .choosing
        case .unavailable(let message):
            sourceNotice = .unavailable(message)
            phase = .choosing
        case .failed(let message):
            sourceNotice = .failed(message)
            phase = .choosing
        }
    }

    private func requestNaturalCompletion(
        sessionID: UUID, playbackID: UUID, source: MobilePlaybackSource, bingeGroup: String?
    ) {
        guard let current = player, current.id == sessionID, current.source.id == source.id,
              let replay = active, replay.id == playbackID, replay.episode != nil,
              pendingAuthorityIsCurrent(replay), handoff == nil else { return }
        startHandoff(
            sessionID: sessionID, playbackID: playbackID, source: source, bingeGroup: bingeGroup
        ) { [weak self] claim in
            await self?.advanceAfterNaturalCompletion(claim: claim)
        }
    }

    private func requestManualAdvance(
        to next: EpisodeCoord, sessionID: UUID, playbackID: UUID, source: MobilePlaybackSource,
        bingeGroup: String?
    ) {
        guard let current = player, current.id == sessionID, current.source.id == source.id,
              current.nextEpisode == next, let replay = active, replay.id == playbackID,
              pendingAuthorityIsCurrent(replay), handoff == nil else { return }
        consecutiveAutoAdvances = 0
        startHandoff(
            sessionID: sessionID, playbackID: playbackID, source: source, bingeGroup: bingeGroup
        ) { [weak self] claim in
            await self?.advanceManually(to: next, claim: claim)
        }
    }

    private func startHandoff(
        sessionID: UUID, playbackID: UUID, source: MobilePlaybackSource, bingeGroup: String?,
        operation: @escaping @MainActor @Sendable (Handoff) async -> Void
    ) {
        generation &+= 1
        handoffFailure = nil
        let claim = Handoff(
            id: UUID(), sessionID: sessionID, playbackID: playbackID,
            sourceID: source.id, bingeGroup: bingeGroup, resolution: source.facts.resolution
        )
        handoff = claim
        // This task is coordinator-owned and intentionally separate from the session's stateTask. Retiring the
        // session can therefore cancel its monitor without cancelling the continuation that resolves the next one.
        handoffTask = Task { await operation(claim) }
    }

    private func advanceAfterNaturalCompletion(claim: Handoff) async {
        defer { finishHandoff(claim.id) }
        guard let (current, replay) = claimedPlayback(claim), let episode = replay.episode else { return }
        let expected = generation
        let projection = episodeProjection(for: replay)
        // The episode after the one that ended, not the series' first unwatched one: an earlier episode left
        // unfinished would otherwise send the viewer back to it.
        let sequential = await Self.episode(after: episode, series: replay.item.identifier, in: projection)
        let state = await projection?.seriesState(for: replay.item.identifier)
        guard handoffOwnsPlayer(claim, current: current, replay: replay, generation: expected) else {
            settleRetainedAuthorityLoss(current: current, replay: replay)
            return
        }
        let next: EpisodeCoord
        if let sequential, sequential != episode {
            next = sequential
        } else if state != nil {
            // The series shape is known and nothing follows this episode: the finale.
            await current.finish()
            return
        } else if let knownSequential = current.nextEpisode, knownSequential != episode {
            // The player already derived this exact coordinate from the same authority-bound episode projection.
            // A temporarily unavailable shape must not turn a known continuation into a false finale.
            next = knownSequential
        } else {
            await current.finish()
            handoffFailure = Self.handoffResolutionFailure
            return
        }
        guard next != episode else {
            // Keep the settled finale presentation, but do not keep its decoder or audio-session lease alive.
            await current.finish()
            return
        }
        guard BingePlan.shouldAutoAdvance(consecutiveAutoAdvances: consecutiveAutoAdvances) else {
            current.presentStillWatching(next: next)
            // Continue only needs the immutable next coordinate and receipt; the ended media resources can retire.
            await current.finish()
            return
        }
        await advance(to: next, claim: claim, current: current, replay: replay, automatically: true,
                      nextWasValidated: true)
    }

    private func advanceManually(to next: EpisodeCoord, claim: Handoff) async {
        defer { finishHandoff(claim.id) }
        guard let (current, replay) = claimedPlayback(claim), current.nextEpisode == next else { return }
        await advance(to: next, claim: claim, current: current, replay: replay, automatically: false,
                      nextWasValidated: false)
    }

    // Every suspension is followed by the complete generation/session/profile/source claim. A source response or
    // final save from an abandoned presentation can never clear or replace a later player.
    // swiftlint:disable:next function_parameter_count cyclomatic_complexity function_body_length
    private func advance(
        to next: EpisodeCoord, claim: Handoff, current: MobileNativePlayerSession, replay: Pending,
        automatically: Bool, nextWasValidated: Bool
    ) async {
        var expected = generation
        if !nextWasValidated {
            let sequential = await Self.episode(
                after: replay.episode, series: replay.item.identifier, in: episodeProjection(for: replay)
            )
            guard handoffOwnsPlayer(claim, current: current, replay: replay, generation: expected) else {
                settleRetainedAuthorityLoss(current: current, replay: replay)
                return
            }
            if next != sequential {
                let continued = await episodeProjection(for: replay)?.seriesState(for: replay.item.identifier)?.nextUp
                guard handoffOwnsPlayer(claim, current: current, replay: replay, generation: expected),
                      next == continued else {
                    settleRetainedAuthorityLoss(current: current, replay: replay)
                    return
                }
            }
        }

        let receipt = await current.finish()
        guard handoffOwnsPlayer(claim, current: current, replay: replay, generation: expected) else {
            settleRetainedAuthorityLoss(current: current, replay: replay)
            return
        }
        guard receipt else {
            if current.phase == .authorityLost || current.phase == .superseded { return }
            handoffFailure = current.finalReceiptFailure
                ?? "Your progress couldn’t be saved. Try again before continuing."
            return
        }

        expected = await begin(
            item: replay.item, episode: next,
            runtimeMinutes: replay.runtimeContext?.runtimeMinutes(for: next), state: replay.state,
            library: replay.library, context: replay.context, resolutionMode: .handoff, fresh: false,
            handoffID: claim.id, hearthContinuityID: replay.request.hearthContinuityID,
            runtimeContext: replay.runtimeContext
        )
        guard operationIsCurrent(expected, handoffID: claim.id),
              pendingAuthorityIsCurrent(replay),
              player === current, active?.id == replay.id else {
            settleRetainedAuthorityLoss(current: current, replay: replay)
            return
        }
        guard phase == .choosing else {
            retainHandoffFailure()
            return
        }
        guard let matching = preferredNextSource(for: claim) else {
            isReleasePickerPresented = true
            return
        }

        expected = await choose(matching, handoffID: claim.id, viewerChosen: matching.lastPlayed)
        // Ownership must be proven before inspecting authority or touching `player`: a newer begin/dismiss can
        // publish an unrelated player while this old preparation ignores cancellation and works its way back.
        guard operationIsCurrent(expected, handoffID: claim.id), handoff == claim else { return }
        if !current.retainsPlaybackAuthority {
            retireReplacementAfterAuthorityLoss(current: current, replay: replay)
            return
        }
        guard pendingAuthorityIsCurrent(replay) else {
            settleRetainedAuthorityLoss(current: current, replay: replay)
            return
        }
        guard let replacement = player, replacement !== current else {
            retainHandoffFailure()
            return
        }
        guard replacement.episode == next, replacement.source.id == matching.id,
              active?.context == replay.context else { return }
        if automatically { consecutiveAutoAdvances += 1 }
    }

    private func retainHandoffFailure() {
        switch phase {
        case .unavailable(let message), .failed(let message): handoffFailure = message
        case .idle, .resolving, .choosing: break
        }
    }

    private func preferredNextSource(for claim: Handoff) -> MobilePlaybackSource? {
        guard let pending else { return nil }
        let id = pending.resolver.continuationChoiceID(
            bingeGroup: claim.bingeGroup, preferredResolution: claim.resolution, for: pending.request
        ) ?? choices.first(where: \.canPlay)?.id
        guard let id else { return nil }
        return choices.first(where: { $0.id == id })
    }

    private func updateNextWarm(
        eligible: Bool, sessionID: UUID, playbackID: UUID, bingeGroup: String?
    ) {
        let group = bingeGroup?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard speculativePlaybackWorkActive, eligible, !group.isEmpty else {
            if nextWarmAttempt?.sessionID == sessionID { nextWarmTask?.cancel() }
            return
        }
        if let attempt = nextWarmAttempt {
            guard attempt.sessionID == sessionID, attempt.group != group else { return }
            retireNextWarm()
        }
        guard let replay = active, replay.id == playbackID, replay.episode != nil,
              let current = player, current.id == sessionID, pendingAuthorityIsCurrent(replay) else { return }
        nextWarmGeneration &+= 1
        let expected = nextWarmGeneration
        nextWarmAttempt = (sessionID, group)
        nextWarmTask = Task { [weak self] in
            guard let self, let replay = self.active, replay.id == playbackID,
                  let currentEpisode = replay.episode,
                  let projection = self.episodeProjection(for: replay) else { return }
            guard let next = await projection.nextAiredEpisode(
                after: currentEpisode, for: replay.item.identifier
            ), next.season == currentEpisode.season,
                  self.nextWarmIsCurrent(
                      expected, sessionID: sessionID, playbackID: playbackID, group: group, replay: replay
                  ) else { return }
            let request = MobilePlaybackSourceRequest(
                item: replay.item, episode: next, fresh: false, earlyAnswer: false,
                authority: replay.state.playbackSourceAuthority(for: replay.context)
            )
            guard request.authority == replay.request.authority else { return }
            // One exact SkipDB read warms the shared HTTP cache without starting a detector or retaining segment
            // state under the outgoing episode. The replacement session re-reads it under its own authority.
            let nextRuntime = replay.runtimeContext?.runtimeMinutes(for: next).map { TimeInterval($0 * 60) }
            let segments = await self.nextEpisodeSkipWarm(replay.state, replay.item, next, nextRuntime)
            guard self.nextWarmIsCurrent(
                expected, sessionID: sessionID, playbackID: playbackID, group: group, replay: replay
            ), await projection.nextAiredEpisode(after: currentEpisode, for: replay.item.identifier) == next else {
                return
            }
            self.reportNextSkip(segments)
        }
    }

    private func reportNextSkip(_ segments: SkipSegments) {
        var facts = PerformanceAudit.Playback()
        facts.nextSkipReadiness = switch SkipSegmentDiagnostics.alignment(of: segments) {
        case .autoEligible: .autoEligible
        case .manualOnly: .manualOnly
        case .mixed: .mixed
        case .unknown: .unknown
        }
        performanceReporter(.nextEpisodeSkip, facts)
    }

    private func nextWarmIsCurrent(
        _ expected: UInt64, sessionID: UUID, playbackID: UUID, group: String, replay: Pending
    ) -> Bool {
        guard !Task.isCancelled, nextWarmGeneration == expected,
              speculativePlaybackWorkActive,
              nextWarmAttempt?.sessionID == sessionID, nextWarmAttempt?.group == group,
              let current = player, current.id == sessionID, current.retainsPlaybackAuthority,
              active?.id == playbackID, replay.id == playbackID, pendingAuthorityIsCurrent(replay),
              replay.state.playbackSourceAuthority(for: replay.context) == replay.request.authority,
              replay.library.permitsPresentation(replay.presentation) else { return false }
        return true
    }

    private func retireNextWarm() {
        nextWarmGeneration &+= 1
        nextWarmTask?.cancel()
        nextWarmTask = nil
        nextWarmAttempt = nil
    }

    private func episodeProjection(for replay: Pending) -> EpisodeLibraryModel? {
        replay.state.pairedLibrarySession?.library === replay.library
            ? replay.state.pairedLibrarySession?.episodes : replay.state.localEpisodes
    }

    private func claimedPlayback(_ claim: Handoff) -> (MobileNativePlayerSession, Pending)? {
        guard handoff == claim, let current = player, current.id == claim.sessionID,
              current.source.id == claim.sourceID, let replay = active, replay.id == claim.playbackID,
              pendingAuthorityIsCurrent(replay) else { return nil }
        return (current, replay)
    }

    private func handoffOwnsPlayer(
        _ claim: Handoff, current: MobileNativePlayerSession, replay: Pending, generation expected: UInt64
    ) -> Bool {
        operationIsCurrent(expected, handoffID: claim.id) && handoff == claim
            && player === current && current.id == claim.sessionID && current.source.id == claim.sourceID
            && active?.id == replay.id && replay.id == claim.playbackID
            && current.retainsPlaybackAuthority
            && pendingAuthorityIsCurrent(replay)
    }

    private func settleRetainedAuthorityLoss(current: MobileNativePlayerSession, replay: Pending) {
        guard player === current, active?.id == replay.id,
              !current.retainsPlaybackAuthority
                || !pendingAuthorityIsCurrent(replay) else { return }
        handoffFailure = nil
        current.settleAuthorityLoss()
    }

    /// `choose` can finish preparing and publish a replacement while the outgoing player's metadata authority is
    /// revoked. The source request belonged to that old authority, so retire the unpublished continuation and keep
    /// the old presentation solely to explain why the handoff stopped.
    private func retireReplacementAfterAuthorityLoss(
        current: MobileNativePlayerSession, replay: Pending
    ) {
        guard player !== current else {
            settleRetainedAuthorityLoss(current: current, replay: replay)
            return
        }
        player?.stopWithoutSaving()
        player = current
        active = replay
        pending = nil
        choices = []
        activeChoices = []
        sourceNotice = nil
        isReleasePickerPresented = false
        phase = .idle
        handoffFailure = nil
        current.settleAuthorityLoss()
    }

    private func operationIsCurrent(_ expected: UInt64, handoffID: UUID?) -> Bool {
        guard generation == expected, !Task.isCancelled else { return false }
        return handoffID.map { handoff?.id == $0 } ?? true
    }

    private func pendingAuthorityIsCurrent(_ value: Pending) -> Bool {
        value.context.isCurrent(in: value.state, library: value.library)
            && value.library.permitsPresentation(value.presentation, for: value.item.identifier)
    }

    private func finishHandoff(_ id: UUID) {
        guard handoff?.id == id else { return }
        handoff = nil
        handoffTask = nil
    }

    private func cancelHandoff() {
        handoffTask?.cancel()
        handoffTask = nil
        handoff = nil
    }

    func cancelChoosing() {
        cancelHandoff()
        cancelSourceLookup()
        handoffFailure = nil
        if isReleasePickerPresented {
            generation &+= 1
            isReleasePickerPresented = false
            pending = nil
            choices = []
            sourceNotice = nil
            phase = .idle
            return
        }
        guard phase == .choosing || phase == .resolving else { return }
        generation &+= 1
        pending = nil
        choices = []
        activeChoices = []
        sourceNotice = nil
        isReleasePickerPresented = false
        phase = .idle
    }

    /// A retained Detail route owns source discovery only until its raw route/tab/scene activity retires. Once a
    /// player exists it belongs to the shell and must survive navigation; picker-sheet coverage is handled locally.
    func cancelPresentationRequest() {
        guard player == nil, phase == .choosing || phase == .resolving else { return }
        cancelChoosing()
    }

    func invalidate() {
        cancelHandoff()
        cancelSourceLookup()
        handoffFailure = nil
        generation &+= 1
        pending = nil
        choices = []
        activeChoices = []
        sourceNotice = nil
        isReleasePickerPresented = false
        let closing = player
        closing?.prepareForDismissal()
        player = nil
        active = nil
        if let closing { Task { await closing.finish() } }
        phase = .idle
    }

    /// One source lookup under den-core's wait policy. Starting one cancels any lookup still out, so its requests
    /// are aborted and exactly one fan-out runs; at the deadline this one is cancelled too and reads as a failed,
    /// retryable check, so the picker keeps whatever rows it had and offers Retry. The player is never touched.
    private func timedResolve(
        _ resolver: any MobilePlaybackSourceResolving, _ request: MobilePlaybackSourceRequest
    ) async -> MobilePlaybackSourceResolution {
        sourceLookup?.cancel()
        let attempt = runsAutomaticRetry ? 1 : 0
        runsAutomaticRetry = false
        sourceAttempt = attempt
        let owner = UUID()
        sourceLookupOwner = owner
        let timer = sourceWaitTimer
        let lookup = Task { @MainActor [weak self] in
            await timer.run(attempt: attempt, onPhase: { phase in
                guard let self, self.sourceLookupOwner == owner else { return }
                self.sourceWait = phase
            }, lookup: { await resolver.resolve(request) })
        }
        sourceLookup = lookup
        let end = await withTaskCancellationHandler { await lookup.value } onCancel: { lookup.cancel() }
        if sourceLookupOwner == owner {
            sourceLookup = nil
            sourceLookupOwner = nil
            sourceWait = nil
        }
        switch end {
        case .answered(let resolution): return resolution
        case .deadline: return .failed(MobileSourceMessages.deadline)
        }
    }

    /// Connectivity came back. A lookup still out, or one that failed, gets den-core's one jittered automatic
    /// retry; a settled list, a lookup that already had its retry, or a newer action in the meantime gets none.
    func connectivityRestored() {
        guard automaticSourceRetry == nil, let replay = replaySourceLookup, sourceLookupIsRecoverable,
              let delay = sourceWaitTimer.automaticRetryDelay(attempt: sourceAttempt) else { return }
        let owner = generation
        let sleep = sourceWaitTimer.sleep
        automaticSourceRetry = Task { @MainActor [weak self] in
            do { try await sleep(delay) } catch { return }
            guard let self, self.generation == owner, self.replaySourceLookup != nil else { return }
            self.automaticSourceRetry = nil
            self.runsAutomaticRetry = true
            await replay()
        }
    }

    private var sourceLookupIsRecoverable: Bool {
        if sourceLookup != nil { return true }
        if case .failed = phase { return true }
        switch sourceNotice {
        case .unknown?, .failed?, .limited?: return true
        case .coverage?, .unsupported?, .unavailable?, nil: return false
        }
    }

    /// Back, a dismissed picker or a replaced authority: nothing this coordinator asked for may publish later.
    private func cancelSourceLookup() {
        sourceLookup?.cancel()
        sourceLookup = nil
        sourceLookupOwner = nil
        sourceWait = nil
        automaticSourceRetry?.cancel()
        automaticSourceRetry = nil
        replaySourceLookup = nil
        runsAutomaticRetry = false
    }

    private func fail(_ message: String) {
        pending = nil
        choices = []
        sourceNotice = nil
        isReleasePickerPresented = false
        phase = .failed(message)
    }
}
