import UIKit

extension PlayerHostController {
    func subtitleDelayMenu() -> UIMenu {
        let adjust = UIAction(title: AppLocalization.string("Adjust subtitle timing", locale: locale),
                              image: UIImage(systemName: "arrow.left.and.right")) { [weak self] _ in
            // AVKit is still dismissing its menu during this handler. Mount the overlay on the next
            // main-loop turn so it lands above the restored player rather than behind that menu.
            DispatchQueue.main.async { self?.beginSubtitleTimingAdjustment() }
        }
        let reset = UIAction(title: AppLocalization.string("Reset timing", locale: locale),
                             attributes: .keepsMenuPresented) { [weak self] _ in
            self?.resetSubtitleDelay()
        }
        let label = AppLocalization.format("Subtitle timing · %+.1fs", locale: locale,
                                           arguments: [subtitleTimingOffset])
        return UIMenu(title: label, image: UIImage(systemName: "timer"), options: .displayInline,
                      children: [adjust, reset])
    }

    func setSubtitleDelay(to offset: Double) {
        subtitleDelay = offset - subtitleResyncOffset
        updateSubtitleTimingIndicator()
    }

    func adjustSubtitleDelay(by step: Double) { setSubtitleDelay(to: subtitleTimingOffset + step) }

    /// Reset only the viewer's tuning. A server-resynced file stays at its measured baseline.
    func resetSubtitleDelay() { setSubtitleDelay(to: subtitleResyncOffset) }
}
