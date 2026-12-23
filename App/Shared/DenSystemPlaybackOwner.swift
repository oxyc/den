@preconcurrency import AVFoundation
@preconcurrency import AVKit
import AetherEngine
import Combine
import CoreMedia

enum DenSystemPlaybackRoute: Equatable {
    case none
    case native
    case software
}

/// Pure ownership ledger used by the real controller owner and deterministic tests. A route replacement
/// changes the generation even when the route kind is unchanged: two software layers are two sessions.
struct DenSystemPlaybackOwnership: Equatable {
    private(set) var generation: UInt64 = 0
    private(set) var route: DenSystemPlaybackRoute = .none
    private(set) var isPictureInPictureActive = false
    private(set) var isStopped = false
    private(set) var pictureInPictureFailureGeneration: UInt64?

    var controllerCount: Int { route == .none || isStopped ? 0 : 1 }

    mutating func replace(with route: DenSystemPlaybackRoute) -> UInt64 {
        generation &+= 1
        self.route = isStopped ? .none : route
        isPictureInPictureActive = false
        pictureInPictureFailureGeneration = nil
        return generation
    }

    @discardableResult
    mutating func setPictureInPictureFailed(generation: UInt64) -> Bool {
        guard !isStopped, generation == self.generation, route != .none else { return false }
        isPictureInPictureActive = false
        pictureInPictureFailureGeneration = generation
        return true
    }

    mutating func clearPictureInPictureFailure() {
        pictureInPictureFailureGeneration = nil
    }

    @discardableResult
    mutating func didStopPictureInPicture(generation: UInt64) -> Bool {
        setPictureInPictureActive(false, generation: generation)
    }

    @discardableResult
    mutating func failedToStartPictureInPicture(generation: UInt64) -> Bool {
        setPictureInPictureFailed(generation: generation)
    }

    @discardableResult
    mutating func setPictureInPictureActive(_ active: Bool, generation: UInt64) -> Bool {
        guard !isStopped, generation == self.generation, route != .none else { return false }
        isPictureInPictureActive = active
        return true
    }

    mutating func stop() {
        generation &+= 1
        route = .none
        isPictureInPictureActive = false
        pictureInPictureFailureGeneration = nil
        isStopped = true
    }
}

struct DenPictureInPictureFailure: Identifiable, Equatable {
    let generation: UInt64
    var id: UInt64 { generation }
}

struct DenSystemPlaybackPresentation: Equatable {
    var route: DenSystemPlaybackRoute
    var airPlayPictureStaysLocal: Bool
    var screenMirrored: Bool

    var showsAudioOnlyAirPlayNotice: Bool {
        route == .software && airPlayPictureStaysLocal && !screenMirrored
    }
}

/// Session-scoped ownership for picture routes which leave Den's view hierarchy.
///
/// Aether can replace its native player/layer with a software sample-buffer layer while a release is
/// opening. Keeping the controller here, next to that route publication, prevents a view recreation or a
/// late delegate callback from reviving a controller belonging to the previous route/session.
@MainActor
final class DenSystemPlaybackOwner: NSObject, ObservableObject {
    typealias Route = DenSystemPlaybackRoute

    @Published private(set) var route: Route = .none
    @Published private(set) var isPictureInPictureAvailable = false
    @Published private(set) var isPictureInPictureActive = false
    @Published private(set) var airPlayPictureStaysLocal = false
    @Published private(set) var pictureInPictureFailure: DenPictureInPictureFailure?

    private weak var engine: AetherEngine?
    private var controller: AVPictureInPictureController?
    private var softwareSource: SoftwarePiPSource?
    private weak var nativePlayer: AVPlayer?
    private var subscriptions = Set<AnyCancellable>()
    private var externalPlaybackSubscription: AnyCancellable?
    private var pictureInPicturePossibleSubscription: AnyCancellable?
    private let includesNativeRoute: Bool
    private var stopped = false
    private var ownership = DenSystemPlaybackOwnership()
    private var controllerGeneration: UInt64 = 0
    private var controllerLifecycle = DenPictureInPictureControllerLifecycle()
    private var retiringStartControllers: [ObjectIdentifier: AVPictureInPictureController] = [:]
    private var engineAirPlayPictureStaysLocal = false
    private var screenMirrorPublication = DenScreenMirrorPublicationState()
    private var nativeSubtitleRendering = DenNativeSubtitleRenderingState()
    init(engine: AetherEngine, includesNativeRoute: Bool = true) {
        self.engine = engine
        self.includesNativeRoute = includesNativeRoute
        super.init()

        engine.$softwarePiPSource
            .combineLatest(engine.$currentAVPlayer)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] software, player in
                self?.replaceRoute(software: software, player: player)
            }
            .store(in: &subscriptions)

        engine.$airPlayPictureStaysLocal
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] staysLocal in
                self?.engineAirPlayPictureStaysLocal = staysLocal
                self?.refreshPresentation()
            }
            .store(in: &subscriptions)

        engine.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard self?.route == .software else { return }
                self?.controller?.invalidatePlaybackState()
            }
            .store(in: &subscriptions)

    }

    isolated deinit { retireUnresolvedControllersForTeardown() }

    func startPictureInPicture() {
        clearPictureInPictureFailure()
        guard !stopped, isPictureInPictureAvailable, let controller,
              controller.isPictureInPicturePossible else { return }
        controller.startPictureInPicture()
    }

    func retryPictureInPicture() {
        startPictureInPicture()
    }

    func dismissPictureInPictureFailure() {
        clearPictureInPictureFailure()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        ownership.stop()
        subscriptions.removeAll()
        externalPlaybackSubscription?.cancel()
        externalPlaybackSubscription = nil
        pictureInPicturePossibleSubscription?.cancel()
        pictureInPicturePossibleSubscription = nil
        retireUnresolvedControllersForTeardown()
        isPictureInPictureActive = false
        engine?.pictureInPictureActive = false
        applyNativeSubtitleRendering(nativeSubtitleRendering.stop())
        engine?.setAirPlayReceiverShowsVideo(false)
        if screenMirrorPublication.stop() != nil { engine?.setScreenMirrored(false) }
        controller = nil
        softwareSource = nil
        nativePlayer = nil
        route = .none
        isPictureInPictureAvailable = false
        airPlayPictureStaysLocal = false
        pictureInPictureFailure = nil
    }

    func setScreenMirrored(_ mirrored: Bool) {
        guard !stopped else { return }
        guard let changed = screenMirrorPublication.update(mirrored) else { return }
        engine?.setScreenMirrored(changed)
        refreshPresentation()
    }
    func setNativePictureInPictureActive(_ active: Bool) {
        guard !stopped else { return }
        applyNativeSubtitleRendering(nativeSubtitleRendering.setPictureInPictureActive(active))
    }

    private func replaceRoute(software: SoftwarePiPSource?, player: AVPlayer?) {
        guard !stopped else { return }
        observeExternalPlayback(on: player)
        let (nextRoute, nextController) = pictureInPictureRoute(software: software, player: player)

        let sourceChanged = switch nextRoute {
        case .none: route != .none
        case .native: route != .native || player !== nativePlayer
        case .software: route != .software || software !== softwareSource
        }
        guard sourceChanged else { return }
        let replacedController = controller
        let retiringStartID = controllerLifecycle.replace(with: nextController)
        if let replacedController, retiringStartID == ObjectIdentifier(replacedController) {
            // `stopPictureInPicture()` is safe while a start is resolving, but AVKit can still deliver didStart
            // before didStop. Retain the controller and its delegate so either callback is terminally fenced.
            retiringStartControllers[ObjectIdentifier(replacedController)] = replacedController
            replacedController.stopPictureInPicture()
        } else {
            if replacedController?.isPictureInPictureActive == true {
                replacedController?.stopPictureInPicture()
            }
            replacedController?.delegate = nil
        }
        pictureInPicturePossibleSubscription?.cancel()
        pictureInPicturePossibleSubscription = nil
        if isPictureInPictureActive { relinquishExternalPicture() }
        controller = nextController
        controllerGeneration = ownership.replace(with: nextRoute)
        pictureInPictureFailure = nil
        softwareSource = software
        nativePlayer = nextRoute == .native ? player : nil
        route = nextRoute
        controller?.delegate = self
        #if os(iOS)
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        #endif
        isPictureInPictureAvailable = false
        refreshPresentation()
        if let nextController, AVPictureInPictureController.isPictureInPictureSupported() {
            pictureInPicturePossibleSubscription = nextController.publisher(for: \.isPictureInPicturePossible)
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak nextController] possible in
                    guard let self, let nextController, self.owns(nextController) else { return }
                    self.isPictureInPictureAvailable = possible
                }
        }
    }

    private func observeExternalPlayback(on player: AVPlayer?) {
        externalPlaybackSubscription?.cancel()
        externalPlaybackSubscription = nil
        guard let player else {
            setExternalPlaybackActive(false)
            return
        }
        externalPlaybackSubscription = player.publisher(for: \.isExternalPlaybackActive)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak player] active in
                guard let self, let player, self.engine?.currentAVPlayer === player else { return }
                self.setExternalPlaybackActive(active)
            }
    }

    private func pictureInPictureRoute(
        software: SoftwarePiPSource?, player: AVPlayer?
    ) -> (Route, AVPictureInPictureController?) {
        if let software {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: software.layer, playbackDelegate: self
            )
            return (.software, AVPictureInPictureController(contentSource: source))
        }
        if includesNativeRoute, player != nil, let layer = engine?.nativePlayerLayer {
            return (.native, AVPictureInPictureController(playerLayer: layer))
        }
        return (.none, nil)
    }

    private func setExternalPlaybackActive(_ active: Bool) {
        guard !stopped else { return }
        engine?.setAirPlayReceiverShowsVideo(active)
        applyNativeSubtitleRendering(nativeSubtitleRendering.setNativeExternalPlaybackActive(active))
        refreshPresentation()
    }

    private func claimExternalPicture() {
        guard ownership.setPictureInPictureActive(true, generation: controllerGeneration) else { return }
        isPictureInPictureActive = true
        engine?.pictureInPictureActive = true
        applyNativeSubtitleRendering(nativeSubtitleRendering.setPictureInPictureActive(true))
        refreshPresentation()
    }

    private func relinquishExternalPicture(updateOwnership: Bool = true) {
        if !stopped, updateOwnership {
            guard ownership.setPictureInPictureActive(false, generation: controllerGeneration) else { return }
        }
        isPictureInPictureActive = false
        engine?.pictureInPictureActive = false
        applyNativeSubtitleRendering(nativeSubtitleRendering.setPictureInPictureActive(false))
        refreshPresentation()
    }

    private func clearPictureInPictureFailure() {
        ownership.clearPictureInPictureFailure()
        pictureInPictureFailure = nil
    }

    private func publishPictureInPictureFailure() {
        guard ownership.setPictureInPictureFailed(generation: controllerGeneration) else { return }
        relinquishExternalPicture(updateOwnership: false)
        pictureInPictureFailure = .init(generation: controllerGeneration)
    }
    private func applyNativeSubtitleRendering(_ active: Bool?) {
        guard let active else { return }
        engine?.setNativeSubtitleRendering(active)
    }
    private func refreshPresentation() {
        airPlayPictureStaysLocal = DenSystemPlaybackPresentation(
            route: route,
            airPlayPictureStaysLocal: engineAirPlayPictureStaysLocal,
            screenMirrored: screenMirrorPublication.isMirrored
        ).showsAudioOnlyAirPlayNotice
    }
    private func owns(_ candidate: AVPictureInPictureController) -> Bool {
        !stopped && candidate === controller && controllerGeneration == ownership.generation
    }
    /// Transfers unresolved starts to a delegate so late success is stopped after this owner goes away.
    /// Only AVKit's terminal callback permits release; elapsed time cannot prove a late start is impossible.
    private func retireUnresolvedControllersForTeardown() {
        let unresolved = controllerLifecycle.stop()
        var candidates = retiringStartControllers
        if let controller { candidates[ObjectIdentifier(controller)] = controller }
        for (id, candidate) in candidates {
            if let phase = unresolved[id] {
                DenPictureInPictureTeardownRetainer.retainAndStop(candidate, phase: phase)
            } else {
                candidate.stopPictureInPicture()
                candidate.delegate = nil
            }
        }
        retiringStartControllers.removeAll()
    }
    private func finishRetiringStart(_ candidate: AVPictureInPictureController) {
        let id = ObjectIdentifier(candidate)
        guard retiringStartControllers.removeValue(forKey: id) === candidate else { return }
        candidate.delegate = nil
    }
}

extension DenSystemPlaybackOwner: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        DenPiPDelegateCallbackDelivery.deliver {
            guard owns(pictureInPictureController), controllerLifecycle.willStart(pictureInPictureController) else {
                return
            }
            claimExternalPicture()
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        DenPiPDelegateCallbackDelivery.deliver {
            switch controllerLifecycle.didStart(pictureInPictureController) {
            case .current:
                break
            case .retiring:
                // A replaced custom route reached didStart despite the stop requested during replacement.
                // Keep its delegate until didStop so that system PiP cannot escape Den's current authority.
                pictureInPictureController.stopPictureInPicture()
            case .unknown:
                break
            }
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        DenPiPDelegateCallbackDelivery.deliver {
            switch controllerLifecycle.didStop(pictureInPictureController) {
            case .current:
                guard owns(pictureInPictureController),
                      ownership.didStopPictureInPicture(generation: controllerGeneration) else { return }
                relinquishExternalPicture(updateOwnership: false)
            case .retiring:
                finishRetiringStart(pictureInPictureController)
            case .unknown:
                break
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError _: any Error
    ) {
        DenPiPDelegateCallbackDelivery.deliver {
            switch controllerLifecycle.failedToStart(pictureInPictureController) {
            case .current:
                guard owns(pictureInPictureController) else { return }
                publishPictureInPictureFailure()
            case .retiring:
                finishRetiringStart(pictureInPictureController)
            case .unknown:
                break
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        DenPiPDelegateCallbackDelivery.deliver(completion: completionHandler, callback: { [weak self] complete in
            guard let self, owns(pictureInPictureController) else {
                complete(false)
                return
            }
            complete(true)
        })
    }
}

extension DenSystemPlaybackOwner: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        Task { @MainActor [weak self] in
            guard let self, self.owns(pictureInPictureController) else { return }
            self.softwareSource?.setPlaying(playing)
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        MainActor.assumeIsolated {
            guard owns(pictureInPictureController) else { return .invalid }
            return softwareSource?.timeRange() ?? .invalid
        }
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        MainActor.assumeIsolated {
            guard owns(pictureInPictureController) else { return true }
            return softwareSource?.isPaused ?? true
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion: @escaping () -> Void
    ) {
        DenPiPDelegateCallbackDelivery.deliver(completion: { completion() }, callback: { [weak self] complete in
            defer { complete(()) }
            guard let self, owns(pictureInPictureController) else { return }
            softwareSource?.skip(by: skipInterval.seconds)
        })
    }
}
