import DenKit
import QuartzCore
import UIKit.UIGestureRecognizerSubclass

/// How long a touch waits for the app, into the `touches …` part of each `perf: screen` line: the touch-down's own
/// event time (`UITouch.timestamp`) to the target display time of the next frame the main thread starts. It is the
/// tvOS focus line's second number with a finger in place of the remote: a main thread busy when the finger lands
/// shows up here, and what the touch then sets off (a push, a load) is timed by the screen's own journeys.
///
/// A gesture recognizer on each window reads the touch and fails at once, so it never claims or delays one. Only the
/// first finger of a touch sequence is timed; a scroll's later movement is in the frame hitches instead.
@MainActor
final class TouchLatencyProbe: NSObject {
    static let shared = TouchLatencyProbe()
    private var started = false

    /// Attach to each window as it becomes key. Once per process.
    func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey(_:)),
                                               name: UIWindow.didBecomeKeyNotification, object: nil)
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).forEach(attach)
    }

    private func attach(_ window: UIWindow) {
        guard window.gestureRecognizers?.contains(where: { $0 is TouchObserver }) != true else { return }
        window.addGestureRecognizer(TouchObserver())
    }

    @objc private func windowBecameKey(_ note: Notification) {
        (note.object as? UIWindow).map(attach)
    }
}

/// Sees each touch-down on its window and fails on it, so no other recognizer or view loses a touch to it.
private final class TouchObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
    init() {
        super.init(target: nil, action: nil)
        allowedPressTypes = []
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let first = touches.min(by: { $0.timestamp < $1.timestamp }) {
            FrameHitchMonitor.shared.timeToNextFrame(from: first.timestamp, VisitMeter.shared.recordTouch)
        }
        state = .failed
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
