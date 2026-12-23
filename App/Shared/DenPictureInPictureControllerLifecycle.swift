import Foundation
@preconcurrency import AVKit

/// Den owns each PiP controller and consumes its delegate callbacks on the main thread. Keep lifecycle mutation
/// synchronous with callback delivery: an unstructured task could otherwise run after teardown has transferred
/// the controller to a new delegate, losing an event which AVKit already sent to the old delegate.
enum DenPiPDelegateCallbackDelivery {
    /// AVKit's Objective-C delegate completions are not annotated `Sendable`. They are used exactly once,
    /// synchronously on AVKit's main-thread callback before the delegate method returns, and never stored.
    private final class Completion<Value>: @unchecked Sendable {
        private let callback: (Value) -> Void

        init(_ callback: @escaping (Value) -> Void) {
            self.callback = callback
        }

        func call(_ value: Value) {
            callback(value)
        }
    }

    nonisolated static func deliver(_ callback: @MainActor () -> Void) {
        MainActor.assumeIsolated { callback() }
    }

    nonisolated static func deliver<Value>(
        completion: @escaping (Value) -> Void,
        callback: @MainActor (_ complete: @Sendable (Value) -> Void) -> Void
    ) {
        let completion = Completion(completion)
        let complete: @Sendable (Value) -> Void = { completion.call($0) }
        MainActor.assumeIsolated { callback(complete) }
    }
}

/// AVKit can replace a route after `willStart` but before either terminal start callback. The retiring
/// controller must stay alive with its delegate attached until that callback arrives, otherwise the system can
/// finish presenting an ownerless custom PiP window after Den has already published a replacement route.
struct DenPictureInPictureControllerLifecycle {
    enum Terminal: Equatable {
        case current
        case retiring
        case unknown
    }

    private(set) var currentID: ObjectIdentifier?
    private(set) var currentPhase: Phase = .idle
    private(set) var retiringPhases: [ObjectIdentifier: Phase] = [:]

    enum Phase: Hashable {
        case idle
        case starting
        case started
    }

    /// Returns the old controller identity when replacement must stop and retain an in-flight start.
    mutating func replace(with controller: AnyObject?) -> ObjectIdentifier? {
        let nextID = controller.map(ObjectIdentifier.init)
        guard nextID != currentID else { return nil }
        let retiringID = currentPhase == .idle ? nil : currentID
        if let retiringID { retiringPhases[retiringID] = currentPhase }
        currentID = nextID
        currentPhase = .idle
        return retiringID
    }

    @discardableResult
    mutating func willStart(_ controller: AnyObject) -> Bool {
        let id = ObjectIdentifier(controller)
        guard id == currentID, currentPhase == .idle else { return false }
        currentPhase = .starting
        return true
    }

    mutating func didStart(_ controller: AnyObject) -> Terminal {
        let id = ObjectIdentifier(controller)
        if retiringPhases[id] == .starting {
            retiringPhases[id] = .started
            return .retiring
        }
        guard id == currentID, currentPhase == .starting else { return .unknown }
        currentPhase = .started
        return .current
    }

    mutating func failedToStart(_ controller: AnyObject) -> Terminal {
        terminal(controller, allowedPhases: [.starting])
    }

    mutating func didStop(_ controller: AnyObject) -> Terminal {
        terminal(controller, allowedPhases: [.starting, .started])
    }

    /// Clears publication authority and returns controllers which still need a delegate-retained stop.
    /// Both explicit stop and owner deinitialization use this same transition.
    mutating func stop() -> [ObjectIdentifier: Phase] {
        var unresolved = retiringPhases
        if currentPhase != .idle, let currentID { unresolved[currentID] = currentPhase }
        currentID = nil
        currentPhase = .idle
        retiringPhases.removeAll()
        return unresolved
    }

    private mutating func terminal(
        _ controller: AnyObject, allowedPhases: Set<Phase>
    ) -> Terminal {
        let id = ObjectIdentifier(controller)
        if let phase = retiringPhases[id], allowedPhases.contains(phase) {
            retiringPhases.removeValue(forKey: id)
            return .retiring
        }
        guard id == currentID, allowedPhases.contains(currentPhase) else { return .unknown }
        currentPhase = .idle
        return .current
    }
}

/// Pure policy for delegate/controller retention when an owner tears down during a PiP attempt.
///
/// AVKit provides no elapsed-time contract after which a pending start cannot still succeed. Consequently a
/// missing terminal callback must retain the controller lease: releasing it would detach the only delegate
/// capable of stopping a late ownerless PiP window. A delivered terminal callback releases immediately and the
/// identity-keyed store prevents duplicate leases. Callback loss remains an explicit indefinite-lifetime limit;
/// AVKit exposes no source-supported condition under which Den could reclaim that controller safely.
struct DenPictureInPictureTeardownRetention {
    enum StartOutcome: Equatable {
        case unresolved
        case started
    }

    enum Phase: Equatable {
        case starting
        case started
        case stopping(StartOutcome)
        case terminal
    }

    enum Event {
        case willStart
        case didStart
        case failedToStart
        case stopRequested
        case didStop
    }

    enum Action: Equatable {
        case stopAndRetain
        case release
        case ignore
    }

    private(set) var phase: Phase

    init(initialPhase: Phase = .starting) {
        phase = initialPhase
    }

    mutating func receive(_ event: Event) -> Action {
        switch (phase, event) {
        case (.starting, .willStart):
            return .stopAndRetain
        case (.starting, .didStart):
            phase = .started
            return .stopAndRetain
        case (.starting, .stopRequested):
            phase = .stopping(.unresolved)
            return .stopAndRetain
        case (.starting, .failedToStart), (.starting, .didStop):
            phase = .terminal
            return .release

        case (.started, .stopRequested):
            phase = .stopping(.started)
            return .stopAndRetain
        case (.started, .didStop):
            phase = .terminal
            return .release

        case (.stopping(.unresolved), .willStart), (.stopping, .stopRequested):
            return .stopAndRetain
        case (.stopping(.unresolved), .didStart):
            phase = .stopping(.started)
            return .stopAndRetain
        case (.stopping(.unresolved), .failedToStart), (.stopping, .didStop):
            phase = .terminal
            return .release

        case (.started, .willStart), (.started, .didStart), (.started, .failedToStart),
             (.stopping(.started), .willStart), (.stopping(.started), .didStart),
             (.stopping(.started), .failedToStart), (.terminal, _):
            return .ignore
        }
    }
}

/// Owns only controllers whose custom PiP start was unresolved when their session owner stopped/deinitialized.
/// Main-actor serialization makes terminal callback reclamation exact for each controller identity.
@MainActor
final class DenPictureInPictureTeardownRetainer: NSObject, AVPictureInPictureControllerDelegate {
    private static var retained: [ObjectIdentifier: DenPictureInPictureTeardownRetainer] = [:]

    private let controllerID: ObjectIdentifier
    private let stopController: @MainActor () -> Void
    private let detachDelegate: @MainActor () -> Void
    private var lifecycle: DenPictureInPictureTeardownRetention

    static func retainAndStop(
        _ controller: AVPictureInPictureController,
        phase: DenPictureInPictureControllerLifecycle.Phase
    ) {
        guard phase == .starting || phase == .started else { return }
        let id = ObjectIdentifier(controller)
        guard retained[id] == nil else {
            controller.stopPictureInPicture()
            return
        }
        let initialPhase: DenPictureInPictureTeardownRetention.Phase = phase == .started ? .started : .starting
        let retainer = DenPictureInPictureTeardownRetainer(controller: controller, initialPhase: initialPhase)
        retained[id] = retainer
        controller.delegate = retainer
        retainer.receive(.stopRequested)
    }

    private init(
        controller: AVPictureInPictureController,
        initialPhase: DenPictureInPictureTeardownRetention.Phase
    ) {
        controllerID = ObjectIdentifier(controller)
        stopController = { controller.stopPictureInPicture() }
        detachDelegate = { controller.delegate = nil }
        lifecycle = DenPictureInPictureTeardownRetention(initialPhase: initialPhase)
    }

    /// Exercises the production retainer's event/action path without manufacturing an AVKit controller.
    init(
        testing controller: AnyObject,
        initialPhase: DenPictureInPictureTeardownRetention.Phase = .starting,
        stop: @escaping @MainActor () -> Void,
        detach: @escaping @MainActor () -> Void
    ) {
        controllerID = ObjectIdentifier(controller)
        stopController = stop
        detachDelegate = detach
        lifecycle = DenPictureInPictureTeardownRetention(initialPhase: initialPhase)
    }

    func receive(_ event: DenPictureInPictureTeardownRetention.Event) {
        switch lifecycle.receive(event) {
        case .stopAndRetain:
            stopController()
        case .release:
            detachDelegate()
            Self.retained.removeValue(forKey: controllerID)
        case .ignore:
            break
        }
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _: AVPictureInPictureController
    ) {
        DenPiPDelegateCallbackDelivery.deliver { self.receive(.willStart) }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _: AVPictureInPictureController
    ) {
        DenPiPDelegateCallbackDelivery.deliver { self.receive(.didStart) }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _: AVPictureInPictureController
    ) {
        DenPiPDelegateCallbackDelivery.deliver { self.receive(.didStop) }
    }

    nonisolated func pictureInPictureController(
        _: AVPictureInPictureController,
        failedToStartPictureInPictureWithError _: any Error
    ) {
        DenPiPDelegateCallbackDelivery.deliver { self.receive(.failedToStart) }
    }
}
