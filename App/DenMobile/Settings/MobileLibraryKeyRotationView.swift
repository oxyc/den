import DenLibraryClient
import SwiftUI

/// Touch presentation for the shared, crash-safe household key-rotation state machine.
/// Secrets remain inside the client; this view carries only the Owner PIN and display-safe outcomes.
struct MobileLibraryKeyRotationView: View {
    let state: MobileAppState
    let session: PairedLibrarySession
    @State private var ownerPIN = ""
    @State private var result: PairedLibrarySession.LibraryKeyRotationResult?
    @State private var confirmation: Confirmation?

    private enum Confirmation: String, Identifiable {
        case reset, adoptHeld
        var id: String { rawValue }
    }

    var body: some View {
        Form {
            Section {
                Label("Move the encrypted library to a new key", systemImage: "lock.rotation")
                Text("Devices that only know the old library key can no longer read or change the library. Every other device must pair again.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            switch session.libraryKeyRotationRecovery {
            case .none:
                resetSection
            case .interruptedLegacy, .interruptedProfile:
                interruptedSection
            case .heldSuccessor:
                heldSection
            case .unavailable:
                Section("Saved reset") {
                    Label("Unlock this device and try again. The saved reset state will not be replaced or discarded.",
                          systemImage: "exclamationmark.shield")
                        .foregroundStyle(MobileTheme.accent)
                    Button("Check Again") {
                        result = nil
                        Task { await state.checkHouseholdKeyRotationRecovery() }
                    }
                    .disabled(state.householdKeyRotationInFlight)
                    .accessibilityIdentifier("mobile_rotation_check_again")
                }
            }

            if state.householdKeyRotationInFlight {
                Section {
                    ProgressView("Finishing the library-key reset…")
                } footer: {
                    Text("You can leave this screen. Den keeps the recovery journal and resumes safely after launch.")
                }
            }

            if let result, result != .reset {
                Section("Result") {
                    Label(resultMessage(result), systemImage: resultSymbol(result))
                        .foregroundStyle(result == .cancelled ? .secondary : MobileTheme.accent)
                        .accessibilityIdentifier("mobile_rotation_result")
                }
            }

            if result == .reset {
                Section("Finished") {
                    Label("Library key reset", systemImage: "checkmark.shield.fill")
                        .foregroundStyle(.green)
                    Text(
                        "Pair your other web, LG, Samsung, Apple TV, iPhone, and iPad devices again. "
                            + "Then make a new recovery code from the active Owner profile."
                    )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("mobile_rotation_success")
            }
        }
        .navigationTitle("Library Key")
        .navigationBarTitleDisplayMode(.inline)
        .alert(item: $confirmation) { confirmation in
            switch confirmation {
            case .reset:
                Alert(
                    title: Text("Reset library key?"),
                    message: Text(
                        "Your library, watch history, settings, profiles, and episode progress move to a new key. "
                            + "Existing recovery codes stop working and every other device must pair again."
                    ),
                    primaryButton: .destructive(Text("Reset")) { runReset() },
                    secondaryButton: .cancel()
                )
            case .adoptHeld:
                Alert(
                    title: Text("Use the saved new key?"),
                    message: Text(
                        "Choose this only if you started the reset on this iPhone or iPad. "
                            + "If another device reset the key, pair with that device instead."
                    ),
                    primaryButton: .destructive(Text("Use New Key")) { adoptHeld() },
                    secondaryButton: .cancel()
                )
            }
        }
    }

    @ViewBuilder private var resetSection: some View {
        Section {
            if profileHousehold {
                SecureField("Owner PIN", text: $ownerPIN)
                    .keyboardType(.numberPad)
                    .textContentType(.password)
                    .accessibilityIdentifier("mobile_rotation_owner_pin")
            }
            Button("Reset Library Key", role: .destructive) { confirmation = .reset }
                .disabled(state.householdKeyRotationInFlight || (profileHousehold && ownerPIN.isEmpty))
                .accessibilityIdentifier("mobile_reset_library_key")
        } header: {
            Text("Reset access")
        } footer: {
            Text("This revokes the old Den library key. Change credentials separately at TMDB or other services if a removed device saw them.")
        }
    }

    @ViewBuilder private var interruptedSection: some View {
        Section {
            if requiresOwnerPINForRecovery {
                SecureField("Owner PIN", text: $ownerPIN)
                    .keyboardType(.numberPad)
                    .textContentType(.password)
                    .accessibilityIdentifier("mobile_rotation_resume_owner_pin")
            }
            Button("Finish Interrupted Reset") { finishInterrupted() }
                .disabled(state.householdKeyRotationInFlight || (requiresOwnerPINForRecovery && ownerPIN.isEmpty))
                .accessibilityIdentifier("mobile_finish_library_key_reset")
        } header: {
            Text("Saved reset")
        } footer: {
            Text("Den preserved the transaction journal before changing the old library. Finishing reconciles its remote outcome before any key is adopted.")
        }
    }

    private var heldSection: some View {
        Section {
            Label("Den could not prove which device retired the old library. The possible successor key is preserved on this device.",
                  systemImage: "questionmark.diamond")
            Button("Use New Key", role: .destructive) { confirmation = .adoptHeld }
                .disabled(state.householdKeyRotationInFlight)
                .accessibilityIdentifier("mobile_use_held_library_key")
        } header: {
            Text("Reset outcome unknown")
        }
    }

    private var profileHousehold: Bool { session.activeProfile != nil }
    private var requiresOwnerPINForRecovery: Bool {
        session.libraryKeyRotationRecovery == .interruptedProfile && !session.hasSavedLibraryKeyRotation
    }

    private func runReset() {
        result = nil
        let pin = ownerPIN
        ownerPIN = ""
        Task { result = await state.rotateHouseholdKey(on: session, ownerPIN: pin.isEmpty ? nil : pin) }
    }

    private func finishInterrupted() {
        result = nil
        let pin = ownerPIN
        ownerPIN = ""
        Task { result = await state.finishHouseholdKeyRotation(on: session, ownerPIN: pin.isEmpty ? nil : pin) }
    }

    private func adoptHeld() {
        result = nil
        Task { result = await state.adoptHeldHouseholdKeyRotation(on: session) }
    }

    private func resultMessage(_ result: PairedLibrarySession.LibraryKeyRotationResult) -> String {
        switch result {
        case .reset: "Library key reset."
        case .cancelled: "The reset was safely released before the library moved."
        case .incorrectPIN: "That Owner PIN is incorrect."
        case .recoveryRequired: "The reset is saved but not finished. Try Finish Interrupted Reset."
        case .heldSuccessor: "The outcome is unknown. Review the saved key before using it."
        case .anotherDeviceMustFinish: "Another device passed the retirement point and must finish this reset."
        case .authorityLost: "The household or Owner authority changed. Nothing was overwritten."
        case .unavailable: "Den couldn’t finish. Saved recovery state was left untouched."
        case .busy: "Another household operation is still finishing."
        case .kidCreationPending: String(localized: "Finish the saved Kid creation before resetting the household key.")
        }
    }

    private func resultSymbol(_ result: PairedLibrarySession.LibraryKeyRotationResult) -> String {
        result == .cancelled ? "info.circle" : "exclamationmark.triangle.fill"
    }
}
