import DenKit
import Foundation

/// What the "Connect to your Den" step says when a server check fails, worded once for both apps.
enum DenServerSetupCopy {
    static func message(for failure: DenServerProbe.Failure) -> String {
        switch failure {
        case .invalidAddress:
            String(localized: "That isn’t a server address. Enter it like den.example.com or 192.168.1.10:8094.")
        case .unreachable:
            String(localized: """
                Den couldn’t reach that address. Check it, and that this device is on a network that can reach \
                your server, then try again.
                """)
        case .notDen:
            String(localized: """
                Something answered at that address, but not a Den server. Check the address, including any port.
                """)
        case .serverError(let status):
            String(localized: "Your Den server answered with an error (HTTP \(status)). Try again in a moment.")
        }
    }
}
