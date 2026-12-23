import DenKit
import SwiftUI
import UIKit

/// Tears down UIKit's shared keyboard once the screen that built it is off screen.
///
/// While a keyboard exists, UIKit asks it, for every interactive view that leaves a window, whether that view belongs
/// to a password-AutoFill group (`-[UIView _didMoveFromWindow:toWindow:]` → `isMemberOfPossibleAutofillGroup:`), and
/// that check soft-links AutoFillUI. tvOS ships no AutoFillUI, and UIKit's soft-link keeps only a handle that loaded,
/// so each check retries the dlopen and fails again — twice per removed view, on the main thread. The keyboard is
/// built the first time any text field takes input and, left alone, lives for the rest of the session, so every tab
/// switch, pushed page and recycled cell after that paid for it. UIKit only drops it in
/// `+[UIKeyboardImpl releaseSharedInstance]`; the next text field to take input builds a fresh one.
@MainActor
enum KeyboardRelease {
    private static let selector = NSSelectorFromString("releaseSharedInstance")
    /// Set by `UIResponder.denReportFirstResponder` for the duration of one `textInputIsEditing` lookup.
    fileprivate static weak var firstResponder: UIResponder?

    static func run() {
        // The full-screen keyboard covers the screen that opened it, so that screen can go off screen while its field
        // is still taking input; the release waits for the screen's next disappearance.
        guard !textInputIsEditing else {
            DenLog.shared.info(.perf, "keyboard release: skipped, a text field is still editing")
            return
        }
        guard let keyboard = NSClassFromString("UIKeyboardImpl") as? NSObject.Type,
              keyboard.responds(to: selector) else {
            DenLog.shared.info(.perf, "keyboard release: UIKeyboardImpl.releaseSharedInstance is unavailable")
            return
        }
        keyboard.perform(selector)
    }

    private static var textInputIsEditing: Bool {
        defer { firstResponder = nil }
        UIApplication.shared.sendAction(#selector(UIResponder.denReportFirstResponder), to: nil, from: nil, for: nil)
        return firstResponder is UITextInput
    }
}

private extension UIResponder {
    /// Sent with a nil target, so UIKit delivers it to the first responder.
    @objc func denReportFirstResponder() {
        KeyboardRelease.firstResponder = self
    }
}

extension View {
    /// Releases the system keyboard when this screen goes off screen (see `KeyboardRelease`). Applied by the screens
    /// that host text input — `SettingsScreen`, Search, the title page — so an input placed in them is covered.
    func releasesKeyboardOnDisappear() -> some View {
        onDisappear { KeyboardRelease.run() }
    }
}
