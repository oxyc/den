import DenKit
import SwiftUI

/// Settings → Content → Parental controls (UX-07). The maturity ceiling and its protecting PIN,
/// promoted out of Advanced so a parent doesn't scroll past codec knobs to reach it. Setting or
/// raising the ceiling requires the PIN once one exists.
struct ParentalControlsView: View {
    @Environment(AppModel.self) private var app
    @State private var pendingCeiling: String?
    @State private var pinEntry = ""
    @State private var pinError = false
    @State private var newPIN = ""
    @State private var currentPIN = ""
    @State private var changePINError: ParentalControls.PINMutationResult?
    @State private var setPINError: ParentalControls.PINMutationResult?
    @State private var acceptPIN = ""
    @State private var acceptError: ParentalControls.PINMutationResult?
    @State private var keepPINError: ParentalControls.PINMutationResult?
    @State private var pinOperationNotice: ParentalControls.PINMutationResult?
    @State private var ceilingPIN = ""
    @State private var ceilingError = false
    /// Set while "Keep this TV's PIN" waits for confirmation.
    @State private var confirmingKeep: Bool?
    /// Set while "Keep this TV's limit" waits for confirmation.
    @State private var confirmingKeepCeiling: Bool?
    /// Set while "Remove PIN" waits for confirmation.
    @State private var confirmingRemovePIN: Bool?

    private func maturityLabel(_ level: String) -> String {
        ["none": "None", "pg13": "PG-13", "r": "R"][level] ?? level
    }

    var body: some View {
        let controls = app.parentalControls
        SettingsScreen("Parental controls") {
            Form {
                ceilingSection(controls)
                if let held = controls.heldCeiling { heldCeilingSection(controls, held: held) }
                if controls.pinChangeWaiting { heldPINSection(controls) }
                pinSection(controls)
                if let pinOperationNotice, let message = pinFailureMessage(pinOperationNotice) {
                    Section { StatusRow.failure(message, id: "pin_operation_notice") }
                }
            }
        }
        .accessibilityIdentifier("parental_controls_settings")
        .confirmDelete($confirmingKeep, title: "Keep this TV's PIN?", confirmLabel: "Keep",
                       message: { _ in "The other device's change is discarded, and this TV's PIN goes back to your "
                           + "other devices." },
                       perform: { _ in
                           let result = app.parentalControls.dropPINChangeResult()
                           keepPINError = result == .changed ? nil : result
                           if result == .changed { pinOperationNotice = nil }
                           if result == .noPendingChange {
                               app.parentalControls.reload()
                               pinOperationNotice = result
                           }
                       })
        .confirmDelete($confirmingKeepCeiling, title: "Keep this TV's limit?", confirmLabel: "Keep",
                       message: { _ in "The other device's change is discarded, and this TV's limit goes back to your "
                           + "other devices." },
                       perform: { _ in app.parentalControls.dropCeilingChange() })
        .confirmDelete($confirmingRemovePIN, title: "Remove the PIN?",
                       message: { _ in "Anyone can then change the limit and unlock blocked titles, here and on your "
                           + "other devices." },
                       perform: { _ in
                           let result = app.parentalControls.changePINResult(current: currentPIN, to: "")
                           changePINError = result == .changed || result == .changedPendingCleanup ? nil : result
                           if result == .changedPendingCleanup { keepPINError = result }
                           if result == .changed { pinOperationNotice = nil }
                           if result == .changed || result == .changedPendingCleanup {
                               currentPIN = ""; newPIN = ""
                           }
                       })
    }

    @ViewBuilder
    private func ceilingSection(_ controls: ParentalControls) -> some View {
        Section {
            ForEach(ParentalControls.choices, id: \.self) { level in
                SelectRow(maturityLabel(level), isSelected: (controls.ceiling ?? "none") == level) {
                    if controls.hasPIN {
                        pendingCeiling = level; pinEntry = ""; pinError = false
                    } else {
                        controls.setCeiling(level, pin: nil)
                    }
                }
                .accessibilityIdentifier("maturity_\(level)")
            }
            if let pending = pendingCeiling {
                SecureInputRow(prompt: "Parental PIN", text: $pinEntry).accessibilityIdentifier("parental_pin_field")
                PrimaryActionButton(title: "Unlock") {
                    if controls.setCeiling(pending, pin: pinEntry) {
                        pendingCeiling = nil
                    } else { pinError = true }
                }
                .accessibilityIdentifier("parental_unlock")
                if pinError {
                    StatusRow.failure("Wrong PIN.", id: "parental_pin_error")
                }
            }
        } header: {
            Text("Maturity ceiling")
        } footer: {
            Text("Titles rated above the ceiling, in the US or in your region, can't be played or previewed "
                 + "without the PIN. A title with neither rating isn't blocked.")
        }
    }

    @ViewBuilder
    private func heldCeilingSection(_ controls: ParentalControls, held: String) -> some View {
        Section {
            SecureInputRow(prompt: "Parental PIN", text: $ceilingPIN).accessibilityIdentifier("accept_ceiling_pin")
            ActionButtonRow {
                PrimaryActionButton(title: "Accept") {
                    ceilingError = !controls.acceptCeilingChange(pin: ceilingPIN)
                    ceilingPIN = ""
                }
                .disabled(ceilingPIN.isEmpty)
                .accessibilityIdentifier("accept_ceiling_change")
                DestructiveActionButton(title: "Keep this TV's limit") { confirmingKeepCeiling = true }
                    .accessibilityIdentifier("keep_ceiling")
            }
            if ceilingError {
                StatusRow.failure("Wrong PIN.", id: "accept_ceiling_error")
            }
        } header: {
            Text("Limit changed on another device")
        } footer: {
            Text("Another of your devices set the limit to \(maturityLabel(held)). Enter the PIN to accept it.")
        }
    }

    @ViewBuilder
    private func heldPINSection(_ controls: ParentalControls) -> some View {
        Section {
            SecureInputRow(prompt: "Current PIN", text: $acceptPIN).accessibilityIdentifier("accept_pin_field")
            ActionButtonRow {
                PrimaryActionButton(title: "Accept new PIN") {
                    let result = controls.acceptPINChangeResult(current: acceptPIN)
                    acceptError = result == .changed || result == .changedPendingCleanup ? nil : result
                    if result == .changed { keepPINError = nil }
                    if result == .changed { pinOperationNotice = nil }
                    if result == .changedPendingCleanup { keepPINError = result }
                    if result == .changed || result == .changedPendingCleanup { acceptPIN = "" }
                    if result == .noPendingChange {
                        controls.reload()
                        pinOperationNotice = result
                    }
                }
                .disabled(acceptPIN.isEmpty)
                .accessibilityIdentifier("accept_pin_change")
                DestructiveActionButton(title: "Keep this TV's PIN") { confirmingKeep = true }
                    .accessibilityIdentifier("keep_pin")
            }
            if let acceptError, let message = pinFailureMessage(acceptError) {
                StatusRow.failure(message, id: "accept_pin_error")
            }
            if let keepPINError, let message = pinFailureMessage(keepPINError) {
                StatusRow.failure(message, id: "keep_pin_error")
            }
        } header: {
            Text("PIN changed on another device")
        } footer: {
            Text("Another of your devices changed this PIN. Enter the current PIN to accept the change.")
        }
    }

    @ViewBuilder
    private func pinSection(_ controls: ParentalControls) -> some View {
        if controls.hasPIN {
            Section {
                SecureInputRow(prompt: "Current PIN", text: $currentPIN).accessibilityIdentifier("current_pin_field")
                SecureInputRow(prompt: "New 4-digit PIN", text: $newPIN).accessibilityIdentifier("new_pin_field")
                ActionButtonRow {
                    PrimaryActionButton(title: "Change PIN") {
                        let result = controls.changePINResult(current: currentPIN, to: newPIN)
                        changePINError = result == .changed || result == .changedPendingCleanup ? nil : result
                        if result == .changedPendingCleanup { keepPINError = result }
                        if result == .changed { pinOperationNotice = nil }
                        if result == .changed || result == .changedPendingCleanup {
                            currentPIN = ""; newPIN = ""
                        }
                    }
                    .disabled(!ParentalControls.isValidPIN(newPIN) || currentPIN.isEmpty)
                    .accessibilityIdentifier("change_pin_button")
                    DestructiveActionButton(title: "Remove PIN") { confirmingRemovePIN = true }
                        .disabled(currentPIN.isEmpty || controls.restrictedProfileExists())
                        .accessibilityIdentifier("remove_pin_button")
                }
                if let changePINError, let message = pinFailureMessage(changePINError) {
                    StatusRow.failure(message, id: "change_pin_error")
                }
            } header: {
                Text("PIN")
            } footer: {
                Text(controls.restrictedProfileExists()
                     ? "A PIN protects the maturity ceiling and leaving a restricted profile. It can be changed, "
                         + "but not removed while a restricted profile exists."
                     : "A PIN protects the maturity ceiling.")
            }
        } else {
            Section {
                SecureInputRow(prompt: "Set a 4-digit PIN", text: $newPIN).accessibilityIdentifier("set_pin_field")
                PrimaryActionButton(title: "Set PIN") {
                    let result = controls.setPINResult(newPIN)
                    setPINError = result == .changed ? nil : result
                    if result == .changed { newPIN = "" }
                    if result == .changed { pinOperationNotice = nil }
                    if result == .stateChanged {
                        controls.reload()
                        pinOperationNotice = result
                    }
                }
                .disabled(!ParentalControls.isValidPIN(newPIN)).accessibilityIdentifier("set_pin_button")
                if let setPINError, let message = pinFailureMessage(setPINError) {
                    StatusRow.failure(message, id: "set_pin_error")
                }
            } header: {
                Text("PIN")
            } footer: {
                Text("Four digits.")
            }
        }
    }

    private func pinFailureMessage(_ result: ParentalControls.PINMutationResult) -> String? {
        switch result {
        case .changed: nil
        case .invalidPIN: String(localized: "Enter a 4-digit PIN.")
        case .incorrectPIN: String(localized: "The current PIN was incorrect.")
        case .restrictedProfile:
            String(localized: "The PIN can’t be removed while a restricted profile exists.")
        case .operationPending:
            String(localized: "Another profile operation is finishing. Retry in a moment.")
        case .stateChanged:
            String(localized: "The PIN state changed. Sync and try again.")
        case .secureStorageUnavailable:
            String(localized: "Secure storage is unavailable. Retry after the device unlocks it.")
        case .changedPendingCleanup:
            String(localized: "The PIN changed, but Den couldn’t clear the waiting change. Choose Keep this TV’s PIN to finish.")
        case .noPendingChange:
            String(localized: "That PIN change is no longer waiting. Sync and try again.")
        }
    }
}
