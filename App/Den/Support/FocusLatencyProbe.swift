import DenKit
import QuartzCore
import UIKit.UIGestureRecognizerSubclass

/// How long focus takes to answer the remote, into the `focus …` part of each `perf: screen` line.
///
/// Start: the arrow press's own event time (`UIPress.timestamp`, when the press reached the system), read by a
/// gesture recognizer on the window that fails at once and never claims a press. A main thread busy when the press
/// arrives therefore counts. End: `UIFocusSystem.didUpdateNotification`, posted once the focus engine has committed
/// the move and every `didUpdateFocus` has run; then the next display-link frame, whose target display time is
/// when the move can first be on screen. Work SwiftUI does in answer to the change (`@FocusState`, `onChange`)
/// delays that frame, so it shows up in the second number.
///
/// Not timed: moves made by swiping the touch surface (no press to start from), a held arrow's repeats, and focus
/// set by the app. They are still counted as moves, so the share that went untimed is in the line.
@MainActor
final class FocusLatencyProbe: NSObject {
    static let shared = FocusLatencyProbe()
    private var matcher = FocusPressMatcher()
    private var started = false

    /// Observe focus updates, and attach to each window as it becomes key. Once per process.
    func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(self, selector: #selector(focusUpdated(_:)),
                                               name: UIFocusSystem.didUpdateNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey(_:)),
                                               name: UIWindow.didBecomeKeyNotification, object: nil)
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).forEach(attach)
    }

    private func attach(_ window: UIWindow) {
        guard window.gestureRecognizers?.contains(where: { $0 is PressObserver }) != true else { return }
        window.addGestureRecognizer(PressObserver { [weak self] press in self?.pressed(press) })
    }

    @objc private func windowBecameKey(_ note: Notification) {
        (note.object as? UIWindow).map(attach)
    }

    private func pressed(_ press: UIPress) {
        let direction: FocusPressMatcher.Direction
        switch press.type {
        case .upArrow: direction = .up
        case .downArrow: direction = .down
        case .leftArrow: direction = .left
        case .rightArrow: direction = .right
        default: return
        }
        matcher.press(direction, pressedAt: press.timestamp, deliveredAt: CACurrentMediaTime()).map(record)
    }

    @objc private func focusUpdated(_ note: Notification) {
        VisitMeter.shared.focusMoved()
        let heading = (note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext)?
            .focusHeading ?? []
        var headings = Set<FocusPressMatcher.Direction>()
        if heading.contains(.up) { headings.insert(.up) }
        if heading.contains(.down) { headings.insert(.down) }
        if heading.contains(.left) { headings.insert(.left) }
        if heading.contains(.right) { headings.insert(.right) }
        matcher.moved(headings, at: CACurrentMediaTime()).map(record)
    }

    private func record(_ match: FocusPressMatcher.Match) {
        VisitMeter.shared.recordFocus(match.milliseconds)
        FrameHitchMonitor.shared.timeToNextFrame(from: match.pressedAt, VisitMeter.shared.recordFocusFrame)
    }
}

/// Sees the window's arrow presses and fails on each, so no other recognizer or view loses one to it.
private final class PressObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private let onPress: @MainActor (UIPress) -> Void

    init(onPress: @escaping @MainActor (UIPress) -> Void) {
        self.onPress = onPress
        super.init(target: nil, action: nil)
        allowedPressTypes = [UIPress.PressType.upArrow, .downArrow, .leftArrow, .rightArrow]
            .map { NSNumber(value: $0.rawValue) }
        allowedTouchTypes = []
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) {
        presses.forEach(onPress)
        state = .failed
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
