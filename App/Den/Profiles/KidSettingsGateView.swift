import SwiftUI

/// A Kid's Settings are the full ones (its own services, region and filters), so opening them asks for the Owner PIN
/// - the one that returns a Kid to Owner. The unlock lasts for the viewing session only: `ParentalControls` drops it
/// on every profile change, so Settings are asked for again each time the Kid is entered.
struct KidSettingsGateView: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @State private var pin = ""
    @State private var wrong = false
    @State private var pinFocusRequest = 0

    var body: some View {
        SettingsScreen("Settings", description: "Enter the Owner PIN to open this profile’s settings.") {
            Form {
                Section {
                    ProfilePINInput(text: $pin, focusRequest: pinFocusRequest, onComplete: unlock)
                        .accessibilityIdentifier("kid_settings_pin")
                    PrimaryActionButton(title: "Open Settings") { unlock() }
                        .disabled(pin.isEmpty)
                        .accessibilityIdentifier("kid_settings_unlock")
                    if wrong { StatusRow.failure("Wrong PIN.", id: "kid_settings_error") }
                }
            }
        }
        .accessibilityIdentifier("kid_settings_gate")
    }

    private func unlock() {
        guard !pin.isEmpty else { return }
        let entered = pin
        pin = ""
        wrong = !app.parentalControls.unlockSettings(pin: entered)
        if wrong {
            router.cancelPendingSettingsRoute()
            pinFocusRequest += 1
        }
    }
}
