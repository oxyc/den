import Foundation

/// Owns the opaque token returned by NotificationCenter's block API. NotificationCenter retains the block until
/// this exact token is removed, so relying on the block's weak target alone still leaves one app-lifetime closure
/// per retired player. The controller cancels eagerly when SwiftUI dismantles it; deinit is the final safety net.
final class CaptionSettingsObservation {
    private let center: NotificationCenter
    private var token: NSObjectProtocol?

    init(center: NotificationCenter, name: Notification.Name,
         queue: OperationQueue?, using block: @escaping @Sendable (Notification) -> Void) {
        self.center = center
        token = center.addObserver(forName: name, object: nil, queue: queue, using: block)
    }

    func cancel() {
        guard let token else { return }
        center.removeObserver(token)
        self.token = nil
    }

    deinit { cancel() }
}

extension PlayerHostController {
    /// Exactly one caption-settings observer belongs to a live controller. Kept internal so the lifecycle tests
    /// can use a private NotificationCenter rather than fan out through process-global observers from other tests.
    func startObservingCaptionSettings(center: NotificationCenter = .default,
                                       name: Notification.Name = CaptionAppearance.settingsChanged) {
        guard captionSettingsObservation == nil else { return }
        captionSettingsObservation = CaptionSettingsObservation(
            center: center, name: name, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.captionStyle = CaptionAppearance.current()
                self.applyCaptionWindowStyle()
                self.drawnCaptions = nil   // same cue, new style: draw it again
                self.refreshSubtitle()
            }
        }
    }

    func stopObservingCaptionSettings() {
        captionSettingsObservation?.cancel()
        captionSettingsObservation = nil
    }
}
