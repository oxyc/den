import DenKit
import DenLibraryClient
import SwiftUI

struct AddKidNameDraft: Equatable {
    private(set) var customName: String?

    init(recoveredName: String? = nil) {
        customName = recoveredName
    }

    func displayed(locale: Locale) -> String {
        customName ?? AppLocalization.string("Kid", locale: locale)
    }

    /// The directory has no durable default-name provenance, so creation stores exactly what the Owner sees.
    func submitted(locale: Locale) -> String {
        displayed(locale: locale)
    }

    mutating func replaceFromEditor(_ name: String) {
        customName = name
    }

    mutating func replaceFromRecovery(_ name: String) {
        customName = name
    }
}

/// Async work publishes a finite semantic answer. The mounted view resolves it against its current environment
/// locale, including when the profile language changes while the request is suspended.
enum AddKidProfileNotice: Equatable, Sendable {
    case wrongPIN
    case createFailed
    case busy
    case pending
    case secureStorage
    case recovery
    case differentHousehold

    func message(locale: Locale) -> String {
        AppLocalization.string(key, locale: locale)
    }

    var accessibilityIdentifier: String {
        switch self {
        case .wrongPIN: "kid_pin_error"
        case .createFailed: "kid_create_error"
        case .busy: "kid_create_busy"
        case .pending: "kid_create_pending"
        case .secureStorage: "kid_create_storage_error"
        case .recovery: "kid_create_recovery_error"
        case .differentHousehold: "kid_create_household_error"
        }
    }

    var offersDiscard: Bool {
        self == .recovery || self == .differentHousehold
    }

    private var key: String {
        switch self {
        case .wrongPIN: "Wrong PIN."
        case .createFailed: "The Kid couldn’t be created. Den kept the exact attempt for a safe retry."
        case .busy: "Another Kid creation is finishing. Retry in a moment."
        case .pending: "Den restored the saved Kid attempt. Retry to finish it before changing the name or age."
        case .secureStorage: "Secure storage is unavailable. Retry after the device unlocks it."
        case .recovery: "The saved Kid attempt needs recovery. Den kept it instead of deleting its library key."
        case .differentHousehold:
            "A saved Kid attempt belongs to another household. Reconnect that household to finish it."
        }
    }
}

/// Owner-only creation surface. The age is directory policy, never a Kid-editable preference, and unrated titles
/// are forced closed by den-core rather than offered as a UI choice.
struct AddKidProfileView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var name = AddKidNameDraft()
    @State private var maximumAge = 12
    @State private var pin = ""
    @State private var isWorking = false
    @State private var notice: AddKidProfileNotice?
    @State private var confirmsDiscard = false

    var body: some View {
        SettingsScreen("Add a Kid", description: "Choose the content age limit. Titles without a verified rating stay hidden.") {
            Form {
                Section {
                    TextInputRow(prompt: "Name", text: Binding(
                        get: { name.displayed(locale: locale) },
                        set: { name.replaceFromEditor($0) }
                    ))
                        .accessibilityIdentifier("kid_name")
                    NavigationLink {
                        KidMaximumAgeView(selection: $maximumAge)
                    } label: {
                        LabeledContent("Age limit", value: "\(maximumAge)")
                    }
                    SecureInputRow(prompt: "Owner PIN", text: $pin)
                        .accessibilityIdentifier("kid_owner_pin")
                    PrimaryActionButton(title: "Create Kid") { create() }
                        .disabled(isWorking || name.submitted(locale: locale).isEmpty
                                  || !ParentalControls.isValidPIN(pin))
                        .accessibilityIdentifier("kid_create")
                    if let notice {
                        StatusRow.failure(notice.message(locale: locale), id: notice.accessibilityIdentifier)
                        if notice.offersDiscard {
                            Button("Discard Saved Attempt", role: .destructive) { confirmsDiscard = true }
                                .disabled(isWorking || !ParentalControls.isValidPIN(pin))
                                .accessibilityIdentifier("kid_discard_saved_attempt")
                        }
                    }
                    if isWorking { StatusRow.working("Creating…", id: "kid_creating") }
                } header: {
                    Text("Profile")
                } footer: {
                    Text("The age limit is managed by Owner. Kid can still change personal settings such as languages and genres.")
                }
            }
        }
        .accessibilityIdentifier("add_kid_profile")
        .confirmationDialog(
            "Discard the saved Kid attempt? A remotely created profile or library may become inaccessible.",
            isPresented: $confirmsDiscard, titleVisibility: .visible
        ) {
            Button("Discard Saved Attempt", role: .destructive) { discardSavedAttempt() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func create() {
        guard !isWorking, let service = app.makeProfilesSetupService() else { return }
        let submittedPIN = pin
        let submittedName = name.submitted(locale: locale)
        pin = ""
        isWorking = true
        notice = nil
        Task { @MainActor in
            defer { isWorking = false }
            do {
                guard try await service.createKid(name: submittedName, maximumAge: maximumAge,
                                                  pin: submittedPIN) != nil else {
                    notice = .wrongPIN
                    return
                }
                await app.profileLibrarySessions?.sync()
                dismiss()
            } catch is CancellationError {
                return
            } catch KidProfileAdministrationCoordinator.AdministrationError.pendingCreation(let pendingName,
                                                                                              let pendingAge) {
                name.replaceFromRecovery(pendingName)
                maximumAge = pendingAge
                notice = .pending
            } catch KidProfileCreationEngine.CreationError.secureStorageFailed {
                notice = .secureStorage
            } catch KidProfileCreationEngine.CreationError.operationBusy {
                notice = .busy
            } catch KidProfileCreationEngine.CreationError.corruptJournal {
                notice = .recovery
            } catch KidProfileCreationEngine.CreationError.differentHousehold {
                notice = .differentHousehold
            } catch {
                notice = .createFailed
            }
        }
    }

    private func discardSavedAttempt() {
        guard !isWorking, let service = app.makeProfilesSetupService() else { return }
        let submittedPIN = pin
        pin = ""
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            do {
                if try await service.discardSavedKidAttempt(pin: submittedPIN) {
                    notice = nil
                } else {
                    notice = .wrongPIN
                }
            } catch KidProfileCreationEngine.CreationError.operationBusy {
                notice = .busy
            } catch KidProfileCreationEngine.CreationError.secureStorageFailed {
                notice = .secureStorage
            } catch {
                notice = .recovery
            }
        }
    }
}

private struct KidMaximumAgeView: View {
    @Binding var selection: Int

    var body: some View {
        SettingsScreen("Age Limit", scrollsHeader: true) {
            Form {
                Section {
                    ForEach(0...18, id: \.self) { age in
                        SelectRow("Age \(age)", isSelected: selection == age) { selection = age }
                            .accessibilityIdentifier("kid_age_\(age)")
                    }
                } header: {
                    SettingsScrollingHeader("Age Limit",
                        description: "Only titles with a verified normalized age at or below this number appear.")
                }
            }
        }
    }
}
