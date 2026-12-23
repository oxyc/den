import SwiftUI
import UIKit

/// Restores UINavigationController's native interactive edge-pop gesture when Den hides the system navigation
/// bar. Detail pages intentionally have no duplicate Back control, so this keeps the standard touch navigation
/// gesture interactive instead of approximating it with a drag.
struct MobileInteractivePop: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) { controller.installWhenReady() }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            installWhenReady()
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            installWhenReady()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            installWhenReady()
        }

        func installWhenReady() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let navigation = self.navigationController,
                      let gesture = navigation.interactivePopGestureRecognizer else { return }
                gesture.delegate = self
                // Keep the recognizer armed at the root. SwiftUI can otherwise leave it disabled when a lazy
                // search result pushes after this representable's first update; the delegate still prevents a
                // root-level gesture from beginning.
                gesture.isEnabled = true
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let navigationController else { return false }
            return navigationController.viewControllers.count > 1
        }
    }
}
