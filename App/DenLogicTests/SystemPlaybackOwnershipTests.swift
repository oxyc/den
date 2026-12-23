import Foundation
import Testing
@testable import Den

@Suite("System playback ownership")
struct SystemPlaybackOwnershipTests {
    @Test("native subtitle rendering follows PiP and native AirPlay without duplicate writes")
    func nativeSubtitleRenderingTransitions() {
        var rendering = DenNativeSubtitleRenderingState()

        let pictureStarted = rendering.setPictureInPictureActive(true)
        #expect(pictureStarted == true)
        let duplicatePictureStarted = rendering.setPictureInPictureActive(true)
        #expect(duplicatePictureStarted == nil)
        let externalJoinedPicture = rendering.setNativeExternalPlaybackActive(true)
        #expect(externalJoinedPicture == nil,
                "AirPlay joining an active PiP route must not duplicate the engine write")
        let pictureStoppedUnderExternal = rendering.setPictureInPictureActive(false)
        #expect(pictureStoppedUnderExternal == nil,
                "PiP stopping must not hide subtitles while native AirPlay still owns the picture")
        let externalStopped = rendering.setNativeExternalPlaybackActive(false)
        #expect(externalStopped == false)

        let externalRestarted = rendering.setNativeExternalPlaybackActive(true)
        #expect(externalRestarted == true)
        let externalRestopped = rendering.setNativeExternalPlaybackActive(false)
        #expect(externalRestopped == false)
        let pictureRestarted = rendering.setPictureInPictureActive(true)
        #expect(pictureRestarted == true)
        let pictureRestopped = rendering.setPictureInPictureActive(false)
        #expect(pictureRestopped == false,
                "failed start, normal stop, and route replacement all retire native rendering")
        let retiredStop = rendering.stop()
        #expect(retiredStop == nil, "stopping an already retired owner adds no engine work")

        let finalPictureStarted = rendering.setPictureInPictureActive(true)
        #expect(finalPictureStarted == true)
        let activeStop = rendering.stop()
        #expect(activeStop == false, "session stop retires an active native rendition")
    }

    @Test("system subtitle limits keep sidecars and live bitmap cues in Den")
    func subtitleRouteLimits() {
        let unrestricted = DenSystemPlaybackSubtitleLimits(hasExternalSidecar: false, hasBitmap: false)
        #expect(!unrestricted.externalSidecarStaysInApp)
        #expect(!unrestricted.recordedBitmapUsesNativeText)
        #expect(!unrestricted.liveBitmapStaysInApp)
        #expect(!unrestricted.laterSubtitleSelectionMayStayInApp)

        let sidecar = DenSystemPlaybackSubtitleLimits(hasExternalSidecar: true, hasBitmap: false)
        #expect(sidecar.externalSidecarStaysInApp)
        #expect(!sidecar.recordedBitmapUsesNativeText)
        #expect(!sidecar.liveBitmapStaysInApp)

        let bitmap = DenSystemPlaybackSubtitleLimits(hasExternalSidecar: false, hasBitmap: true)
        #expect(!bitmap.externalSidecarStaysInApp)
        #expect(bitmap.recordedBitmapUsesNativeText)
        #expect(bitmap.liveBitmapStaysInApp)

        let changed = DenSystemPlaybackSubtitleLimits(
            hasExternalSidecar: false, hasBitmap: false, subtitleChangedAfterLoad: true
        )
        #expect(changed.laterSubtitleSelectionMayStayInApp,
                "a current-load manual change must not promise AVKit reordered its native rendition table")
    }

    @Test("replacement, stale callbacks, lifecycle, and stop retain one current controller")
    func replacementAndStaleCallbacks() {
        var owner = DenSystemPlaybackOwnership()
        let first = owner.replace(with: .software)
        #expect(owner.controllerCount == 1)
        let firstBecameActive = owner.setPictureInPictureActive(true, generation: first)
        #expect(firstBecameActive)

        let replacement = owner.replace(with: .software)
        #expect(owner.controllerCount == 1)
        #expect(!owner.isPictureInPictureActive)
        let staleFirstBecameActive = owner.setPictureInPictureActive(true, generation: first)
        #expect(!staleFirstBecameActive,
                "the replaced session must not revive from a late delegate callback")
        let replacementBecameActive = owner.setPictureInPictureActive(true, generation: replacement)
        #expect(replacementBecameActive)

        let native = owner.replace(with: .native)
        #expect(owner.controllerCount == 1)
        let staleReplacementBecameActive = owner.setPictureInPictureActive(true, generation: replacement)
        #expect(!staleReplacementBecameActive)
        let nativeBecameActive = owner.setPictureInPictureActive(true, generation: native)
        #expect(nativeBecameActive)

        owner.stop()
        #expect(owner.controllerCount == 0)
        let stoppedOwnerBecameActive = owner.setPictureInPictureActive(true, generation: native)
        #expect(!stoppedOwnerBecameActive)
    }

    @Test("PiP failure belongs to the exact controller generation and replacement retires it")
    func failureAuthorityAndReplacement() {
        var owner = DenSystemPlaybackOwnership()
        let first = owner.replace(with: .software)
        let firstBecameActive = owner.setPictureInPictureActive(true, generation: first)
        #expect(firstBecameActive)
        let firstDidStop = owner.didStopPictureInPicture(generation: first)
        #expect(firstDidStop)
        #expect(owner.pictureInPictureFailureGeneration == nil,
                "a normal delegate stop must only relinquish picture ownership")

        let firstFailedToStart = owner.failedToStartPictureInPicture(generation: first)
        #expect(firstFailedToStart)
        #expect(owner.pictureInPictureFailureGeneration == first,
                "the failed-start delegate outcome must publish recoverable failure")
        owner.clearPictureInPictureFailure()
        let replacement = owner.replace(with: .software)

        let staleFirstFailedToStart = owner.failedToStartPictureInPicture(generation: first)
        #expect(!staleFirstFailedToStart,
                "a late failure from the replaced controller must not present recovery")
        #expect(owner.pictureInPictureFailureGeneration == nil)
        let replacementFailedToStart = owner.failedToStartPictureInPicture(generation: replacement)
        #expect(replacementFailedToStart)
        #expect(owner.pictureInPictureFailureGeneration == replacement)

        _ = owner.replace(with: .native)
        #expect(owner.pictureInPictureFailureGeneration == nil,
                "a route/session replacement must retire the old failure and its Retry")
    }

    @Test("custom PiP replacement retains and fences a start until its terminal callback")
    // swiftlint:disable:next function_body_length
    func replacementBetweenWillStartAndTerminalCallback() {
        let firstController = NSObject()
        let replacementController = NSObject()
        var lifecycle = DenPictureInPictureControllerLifecycle()

        let firstReplacement = lifecycle.replace(with: firstController)
        #expect(firstReplacement == nil)
        let firstWillStart = lifecycle.willStart(firstController)
        #expect(firstWillStart)
        let replacedStartingController = lifecycle.replace(with: replacementController)
        #expect(replacedStartingController == ObjectIdentifier(firstController),
                "replacement must tell the production owner to stop and retain the in-flight controller")
        let retiredDidStart = lifecycle.didStart(firstController)
        #expect(retiredDidStart == .retiring,
                "a stale didStart must request another stop instead of escaping as custom PiP")
        let duplicateRetiredDidStart = lifecycle.didStart(firstController)
        #expect(duplicateRetiredDidStart == .unknown,
                "a duplicate retired didStart cannot repeat the stop transition")
        let retiredFailedAfterStart = lifecycle.failedToStart(firstController)
        #expect(retiredFailedAfterStart == .unknown,
                "failure is out of phase after the retired start already succeeded")
        let retiredDidStop = lifecycle.didStop(firstController)
        #expect(retiredDidStop == .retiring,
                "the old controller stays owned until AVKit confirms its terminal stop")
        let duplicateRetiredDidStop = lifecycle.didStop(firstController)
        #expect(duplicateRetiredDidStop == .unknown,
                "a duplicate retired stop cannot release another controller")

        let replacementWillStart = lifecycle.willStart(replacementController)
        #expect(replacementWillStart)
        let replacementFailed = lifecycle.failedToStart(replacementController)
        #expect(replacementFailed == .current,
                "only the exact replacement controller may publish recoverable failure")
        let duplicateReplacementFailed = lifecycle.failedToStart(replacementController)
        #expect(duplicateReplacementFailed == .unknown,
                "a duplicate current failure cannot republish recovery")
        let replacementDidStopAfterFailure = lifecycle.didStop(replacementController)
        #expect(replacementDidStopAfterFailure == .unknown,
                "didStop is out of phase after failedToStart completed the attempt")
        let replacementDidStartAfterFailure = lifecycle.didStart(replacementController)
        #expect(replacementDidStartAfterFailure == .unknown,
                "didStart is out of phase after failedToStart completed the attempt")
        let replacementRetryWillStart = lifecycle.willStart(replacementController)
        #expect(replacementRetryWillStart,
                "a definitive failedToStart permits a later retry attempt")
        let duplicateStaleFailure = lifecycle.failedToStart(firstController)
        #expect(duplicateStaleFailure == .unknown,
                "a duplicate stale terminal callback must remain fenced")

        var failedStart = DenPictureInPictureControllerLifecycle()
        _ = failedStart.replace(with: firstController)
        let failedFirstWillStart = failedStart.willStart(firstController)
        #expect(failedFirstWillStart)
        let failedStartReplacement = failedStart.replace(with: replacementController)
        #expect(failedStartReplacement == ObjectIdentifier(firstController))
        let retiredFailedToStart = failedStart.failedToStart(firstController)
        #expect(retiredFailedToStart == .retiring,
                "a retired failed start releases the old controller without publishing current failure")
        let failedReplacementWillStart = failedStart.willStart(replacementController)
        #expect(failedReplacementWillStart,
                "the replacement remains independently eligible after the stale failure")
    }

    @Test("current custom PiP accepts each ordered start terminal exactly once")
    func currentStartTerminalOrdering() {
        let controller = NSObject()
        var lifecycle = DenPictureInPictureControllerLifecycle()

        _ = lifecycle.replace(with: controller)
        let firstWillStart = lifecycle.willStart(controller)
        #expect(firstWillStart)
        let duplicateWillStart = lifecycle.willStart(controller)
        #expect(!duplicateWillStart, "duplicate willStart cannot open a second attempt")
        let firstDidStart = lifecycle.didStart(controller)
        #expect(firstDidStart == .current)
        let duplicateDidStart = lifecycle.didStart(controller)
        #expect(duplicateDidStart == .unknown)
        let failedAfterStart = lifecycle.failedToStart(controller)
        #expect(failedAfterStart == .unknown,
                "failedToStart is out of phase after didStart terminally resolved the start")
        let firstDidStop = lifecycle.didStop(controller)
        #expect(firstDidStop == .current)
        let duplicateDidStop = lifecycle.didStop(controller)
        #expect(duplicateDidStop == .unknown)
        let retryWillStart = lifecycle.willStart(controller)
        #expect(retryWillStart, "a definitive stop permits a later new attempt")

        let stoppedWhileStarting = NSObject()
        var earlyStop = DenPictureInPictureControllerLifecycle()
        _ = earlyStop.replace(with: stoppedWhileStarting)
        let earlyWillStart = earlyStop.willStart(stoppedWhileStarting)
        #expect(earlyWillStart)
        let earlyDidStop = earlyStop.didStop(stoppedWhileStarting)
        #expect(earlyDidStop == .current)
        let lateDidStart = earlyStop.didStart(stoppedWhileStarting)
        #expect(lateDidStart == .unknown,
                "didStop terminally resolves a start even when AVKit omits didStart")
    }

    @Test("stop and deinit retain unresolved controllers through a legal terminal callback")
    // swiftlint:disable:next function_body_length
    func teardownDuringUnresolvedStart() {
        let firstController = NSObject()
        let replacementController = NSObject()
        var lifecycle = DenPictureInPictureControllerLifecycle()

        _ = lifecycle.replace(with: firstController)
        let firstWillStart = lifecycle.willStart(firstController)
        #expect(firstWillStart)
        _ = lifecycle.replace(with: replacementController)
        let replacementWillStart = lifecycle.willStart(replacementController)
        #expect(replacementWillStart)
        let unresolved = lifecycle.stop()
        #expect(unresolved == [
            ObjectIdentifier(firstController): .starting,
            ObjectIdentifier(replacementController): .starting,
        ],
                "explicit stop and owner deinit must transfer every unresolved controller")
        let duplicateStop = lifecycle.stop()
        #expect(duplicateStop.isEmpty, "teardown is idempotent")
        let tornDownDidStart = lifecycle.didStart(firstController)
        #expect(tornDownDidStart == .unknown)
        let tornDownFailedToStart = lifecycle.failedToStart(replacementController)
        #expect(tornDownFailedToStart == .unknown,
                "the torn-down owner no longer has callback publication authority")

        var stopped = DenPictureInPictureTeardownRetention()
        let stoppedWillStart = stopped.receive(.willStart)
        #expect(stoppedWillStart == .stopAndRetain)
        let stoppedStopRequested = stopped.receive(.stopRequested)
        #expect(stoppedStopRequested == .stopAndRetain)
        let stoppedDidStart = stopped.receive(.didStart)
        #expect(stoppedDidStart == .stopAndRetain,
                "a late successful start is stopped again while the delegate stays retained")
        let stoppedFailedAfterStart = stopped.receive(.failedToStart)
        #expect(stoppedFailedAfterStart == .ignore,
                "failedToStart is out of phase after didStart succeeded, even before didStop")
        let stoppedDidStop = stopped.receive(.didStop)
        #expect(stoppedDidStop == .release)
        let stoppedDuplicateFailure = stopped.receive(.failedToStart)
        #expect(stoppedDuplicateFailure == .ignore,
                "a duplicate terminal callback cannot release a different lease")

        var alreadyStarted = DenPictureInPictureTeardownRetention(initialPhase: .started)
        let startedStopRequested = alreadyStarted.receive(.stopRequested)
        #expect(startedStopRequested == .stopAndRetain)
        #expect(alreadyStarted.phase == .stopping(.started))
        let startedFailedToStart = alreadyStarted.receive(.failedToStart)
        #expect(startedFailedToStart == .ignore,
                "failure cannot contradict the successful start while PiP may still be active")
        let duplicateStartedStop = alreadyStarted.receive(.stopRequested)
        #expect(duplicateStartedStop == .stopAndRetain,
                "duplicate teardown requests remain safe and idempotently stop again")
        let startedDidStop = alreadyStarted.receive(.didStop)
        #expect(startedDidStop == .release)
        let duplicateStartedDidStart = alreadyStarted.receive(.didStart)
        #expect(duplicateStartedDidStart == .ignore,
                "a late duplicate cannot revive a terminal retention lease")

        var callbackLost = DenPictureInPictureTeardownRetention()
        let lostStopRequested = callbackLost.receive(.stopRequested)
        #expect(lostStopRequested == .stopAndRetain)
        let lostWillStart = callbackLost.receive(.willStart)
        #expect(lostWillStart == .stopAndRetain)
        #expect(callbackLost.phase == .stopping(.unresolved),
                "elapsed time cannot safely settle a start when AVKit omitted its terminal callback")
        let lostFailedToStart = callbackLost.receive(.failedToStart)
        #expect(lostFailedToStart == .release)
        let lostDidStart = callbackLost.receive(.didStart)
        #expect(lostDidStart == .ignore)
    }

    @Test("delivered delegate terminals settle before teardown transfers lifecycle authority")
    @MainActor
    // swiftlint:disable:next function_body_length
    func deliveredTerminalBeforeTeardownHandoff() {
        let startedController = NSObject()
        let startedReplacement = NSObject()
        var started = DenPictureInPictureControllerLifecycle()
        _ = started.replace(with: startedController)
        let startedWillStart = started.willStart(startedController)
        #expect(startedWillStart)
        let startedReplacementID = started.replace(with: startedReplacement)
        #expect(startedReplacementID == ObjectIdentifier(startedController))

        DenPiPDelegateCallbackDelivery.deliver {
            let startedDidStart = started.didStart(startedController)
            #expect(startedDidStart == .retiring)
        }
        let startedTransfer = started.stop()
        #expect(startedTransfer[ObjectIdentifier(startedController)] == .started,
                "a didStart already delivered to the old delegate must transfer its settled start phase")

        var retainedStart = DenPictureInPictureTeardownRetention(initialPhase: .started)
        let retainedStopRequested = retainedStart.receive(.stopRequested)
        #expect(retainedStopRequested == .stopAndRetain)
        let retainedFailedToStart = retainedStart.receive(.failedToStart)
        #expect(retainedFailedToStart == .ignore,
                "handoff cannot regress an already delivered successful start to unresolved")
        let retainedDidStop = retainedStart.receive(.didStop)
        #expect(retainedDidStop == .release)

        let failedController = NSObject()
        let failedReplacement = NSObject()
        var failed = DenPictureInPictureControllerLifecycle()
        _ = failed.replace(with: failedController)
        let failedWillStart = failed.willStart(failedController)
        #expect(failedWillStart)
        let failedReplacementID = failed.replace(with: failedReplacement)
        #expect(failedReplacementID == ObjectIdentifier(failedController))
        DenPiPDelegateCallbackDelivery.deliver {
            let failedTerminal = failed.failedToStart(failedController)
            #expect(failedTerminal == .retiring)
        }
        let failedStop = failed.stop()
        #expect(failedStop.isEmpty,
                "a failedToStart already delivered to the old delegate leaves nothing to transfer")

        let stoppedController = NSObject()
        let stoppedReplacement = NSObject()
        var stopped = DenPictureInPictureControllerLifecycle()
        _ = stopped.replace(with: stoppedController)
        let stoppedWillStart = stopped.willStart(stoppedController)
        #expect(stoppedWillStart)
        let stoppedReplacementID = stopped.replace(with: stoppedReplacement)
        #expect(stoppedReplacementID == ObjectIdentifier(stoppedController))
        DenPiPDelegateCallbackDelivery.deliver {
            let stoppedTerminal = stopped.didStop(stoppedController)
            #expect(stoppedTerminal == .retiring)
        }
        let stoppedTransfer = stopped.stop()
        #expect(stoppedTransfer.isEmpty,
                "a didStop already delivered to the old delegate leaves nothing to transfer")
    }

    @Test("teardown retainer delegates lifecycle actions and releases only on a legal terminal callback")
    @MainActor
    func teardownRetainerPath() {
        let controller = NSObject()
        var stops = 0
        var detachments = 0
        let retainer = DenPictureInPictureTeardownRetainer(
            testing: controller,
            stop: { stops += 1 },
            detach: { detachments += 1 }
        )

        retainer.receive(.stopRequested)
        retainer.receive(.didStart)
        retainer.receive(.failedToStart)
        #expect(stops == 2, "initial teardown and late didStart both stop the exact controller")
        #expect(detachments == 0, "out-of-phase failure cannot detach an active ownerless controller")

        retainer.receive(.didStop)
        retainer.receive(.didStop)
        #expect(detachments == 1, "the exact terminal stop releases once; its duplicate is inert")
    }
}

@Suite("PiP delegate callback delivery")
struct PiPDelegateCallbackDeliveryTests {
    @Test("completion value is delivered synchronously and exactly once")
    @MainActor
    func completionDelivery() {
        var values: [Bool] = []

        DenPiPDelegateCallbackDelivery.deliver(completion: { values.append($0) }, callback: { complete in
            complete(true)
        })

        #expect(values == [true])
    }
}

@Suite("Screen mirror publication")
struct ScreenMirrorPublicationTests {
    @Test("mirroring is deduplicated and withdrawn exactly once on stop")
    func lifecycle() {
        var publication = DenScreenMirrorPublicationState()

        let initialFalse = publication.update(false)
        #expect(initialFalse == nil)
        let becameMirrored = publication.update(true)
        #expect(becameMirrored == true)
        #expect(publication.isMirrored)
        let duplicateMirrored = publication.update(true)
        #expect(duplicateMirrored == nil, "ordinary repeated screen reports add no engine work")
        let firstStop = publication.stop()
        #expect(firstStop == false, "teardown must withdraw a true mirror fact from Aether")
        #expect(!publication.isMirrored)
        let duplicateStop = publication.stop()
        #expect(duplicateStop == nil, "repeated stop cannot publish another engine write")
    }
}
