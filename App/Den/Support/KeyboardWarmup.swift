import DenKit
import Foundation

/// Loads the system frameworks behind the on-screen keyboard on a background thread, once launch has settled.
///
/// The Search tab's field builds the system keyboard the first time it appears, and UIKit loads these frameworks
/// for it then, on the main thread, inside that frame: the keyboard UI and the dictation stack. Loaded here first,
/// UIKit's own loads find them already in the process. (AutoFillUI is not one of them: tvOS doesn't ship it, so it
/// can't be loaded ahead — `KeyboardRelease` deals with UIKit's retries of it.)
enum KeyboardWarmup {
    private static let frameworks = [
        "/System/Library/PrivateFrameworks/TextInputUI.framework/TextInputUI",
        "/System/Library/PrivateFrameworks/AssistantServices.framework/AssistantServices",
    ]

    static func start(after delay: Duration = .seconds(5)) {
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: delay)
            for path in frameworks where dlopen(path, RTLD_LAZY) == nil {
                // Only a missed warm-up: UIKit loads the framework itself when the keyboard needs it.
                DenLog.shared.info(.perf, "keyboard warm-up: \(String(cString: dlerror()))")
            }
        }
    }
}
