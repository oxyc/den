import DenLibraryClient
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The iPhone/iPad presentation's creation owner. Keeping the service owner in a reference object makes the same
/// lifetime boundary drive the real view and its held-derivation regressions.
@MainActor
final class MobileRecoveryCreationOwner {
    private let service: RecoveryCodeService
    private var creation: RecoveryCodeService.Creation

    init(service: RecoveryCodeService) {
        self.service = service
        creation = service.creation()
    }

    var isRunning: Bool { creation.isRunning }

    @discardableResult
    func start(receive: @escaping @MainActor (RecoveryCodeService.MakeResult) -> Void) -> Bool {
        creation.start(receive: receive)
    }

    func endPresentation() { creation.invalidate() }

    func endPresentation(for phase: ScenePhase) -> Bool? {
        guard phase == .background else { return nil }
        let wasRunning = isRunning
        endPresentation()
        return wasRunning
    }

    func replaceAuthority(previous: String, current: String) -> Bool? {
        guard previous != current else { return nil }
        let wasRunning = isRunning
        creation.invalidate()
        creation = service.creation()
        return wasRunning
    }
}

struct MobileRecoveryCodeView: View {
    let service: RecoveryCodeService
    let authorizationID: String
    @Environment(\.scenePhase) private var scenePhase
    @State private var status: RecoveryCodeService.Status?
    @State private var draft: RecoveryCodeService.Draft?
    @State private var typed = ""
    @State private var message: String?
    @State private var isLoading = true
    @State private var statusUnavailable = false
    @State private var isWorking = false
    @State private var confirmsReplacement = false
    @State private var confirmsTurnOff = false
    @State private var creation: MobileRecoveryCreationOwner
    @State private var presentationGeneration: UInt64 = 0
    @State private var isVisible = false
    @State private var reloadConfirmedStatus = false

    init(service: RecoveryCodeService, authorizationID: String) {
        self.service = service
        self.authorizationID = authorizationID
        _creation = State(initialValue: MobileRecoveryCreationOwner(service: service))
    }

    var body: some View {
        Form {
            if let draft { codeSection(draft) } else { statusSection }
            if let live = status?.live, live.opens > 0, draft == nil {
                Section("Security") {
                    Label("Your own recoveries count as openings.", systemImage: "checkmark.shield")
                    Text("If you don’t recognize every opening, turn this code off now. Reset the library key from a "
                         + "linked Apple TV to revoke a device that already opened it.")
                        .foregroundStyle(.secondary)
                }
            }
            if let message {
                Section { Label(message, systemImage: "info.circle") }
            }
        }
        .navigationTitle("Recovery Code")
        .task { await load() }
        .onAppear {
            isVisible = true
            reloadStatusIfNeeded()
        }
        .onDisappear {
            isVisible = false
            endPresentation()
        }
        .onChange(of: scenePhase) { _, phase in
            if let wasMaking = creation.endPresentation(for: phase) {
                endPresentation(invalidateCreation: false, wasMaking: wasMaking)
            } else if phase == .active {
                reloadStatusIfNeeded()
            }
        }
        .onChange(of: authorizationID) { previous, current in
            if let wasMaking = creation.replaceAuthority(previous: previous, current: current) {
                cancelForAuthorityChange(wasMaking: wasMaking)
            }
        }
        .confirmationDialog("Make a new recovery code?", isPresented: $confirmsReplacement) {
            Button("Make a New Code", role: .destructive) { make() }
        } message: {
            Text("Your current code stops working after the new code is confirmed.")
        }
        .confirmationDialog("Turn off your recovery code?", isPresented: $confirmsTurnOff) {
            Button("Turn Off", role: .destructive) { Task { await turnOff() } }
        } message: {
            Text("Anyone who already opened your library keeps that access until its library key is reset.")
        }
    }

    @ViewBuilder private var statusSection: some View {
        Section {
            if isLoading {
                ProgressView("Checking recovery status…")
            } else if statusUnavailable {
                Label("Recovery status is unavailable.", systemImage: "wifi.exclamationmark")
                Button("Try Again") { Task { await load() } }
            } else if let live = status?.live {
                LabeledContent("Status", value: status?.broken == true ? "Needs replacement" : "On")
                LabeledContent("Made", value: live.createdAt.formatted(date: .abbreviated, time: .omitted))
                LabeledContent("Made on", value: live.deviceName)
                LabeledContent("Opened", value: live.opens, format: .number)
                if let last = live.lastOpenedAt {
                    LabeledContent("Last opened", value: last.formatted(date: .abbreviated, time: .shortened))
                }
                Button("Make a New Code") { confirmsReplacement = true }
                    .disabled(isWorking)
                Button("Turn Off", role: .destructive) { confirmsTurnOff = true }
                    .disabled(isWorking)
            } else {
                LabeledContent("Status", value: "Off")
                Button("Make a Recovery Code") { make() }
                    .disabled(isWorking)
            }
        } header: {
            Text("Library recovery")
        } footer: {
            Text("A recovery code opens this household library when none of its linked devices is available.")
        }
        if let notices = status?.notices, !notices.isEmpty {
            Section("Recent changes") { ForEach(notices, id: \.self, content: Text.init) }
        }
    }

    private func codeSection(_ draft: RecoveryCodeService.Draft) -> some View {
        Section {
            Text(draft.code)
                .font(.title2.monospaced().bold())
                .frame(maxWidth: .infinity)
                .privacySensitive()
                .accessibilityLabel("Recovery code \(draft.code)")
            Button("Copy Code", systemImage: "doc.on.doc") {
                UIPasteboard.general.setItems(
                    [[UTType.utf8PlainText.identifier: draft.code]],
                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]
                )
                message = "Copied only on this device. Den asks iOS to clear it after two minutes."
            }
            .accessibilityIdentifier("mobile_recovery_copy")
            SecureField("Last 4 characters", text: $typed)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
            Button("I’ve Saved It") { Task { await confirm(draft) } }
                .buttonStyle(.borderedProminent)
                .disabled(isWorking || normalizedTyped.count < 4)
            Button("Cancel", role: .cancel) { Task { await cancel(draft) } }
                .disabled(isWorking)
        } header: {
            Text("Save this code now")
        } footer: {
            Text("Den cannot show it again. Copy keeps it on this device and expires it after two minutes. Type its "
                 + "last group to confirm that you saved it.")
        }
    }

    private var normalizedTyped: String {
        typed.filter { !$0.isWhitespace && $0 != "-" }.uppercased()
    }

    private func cancelUnconfirmedDraft() {
        guard let draft else { return }
        self.draft = nil
        typed = ""
        Task { await draft.cancel() }
    }

    private func endPresentation(invalidateCreation: Bool = true, wasMaking: Bool? = nil) {
        presentationGeneration &+= 1
        let wasMaking = wasMaking ?? creation.isRunning
        if invalidateCreation { creation.endPresentation() }
        if wasMaking { isWorking = false }
        cancelUnconfirmedDraft()
    }

    static func endsDraft(for phase: ScenePhase) -> Bool { phase == .background }

    static func endsDraft(previousAuthorizationID: String, currentAuthorizationID: String) -> Bool {
        previousAuthorizationID != currentAuthorizationID
    }

    /// Once confirmation commits, presentation loss must not turn that live code back into an abandoned draft.
    static func abandonsAfterPresentationEnd(_ result: RecoveryCodeService.ConfirmResult) -> Bool {
        result == .failed || result == .incorrectGroup
    }

    private func load() async {
        isLoading = true
        status = await service.status()
        statusUnavailable = status == nil
        isLoading = false
        if let notices = status?.notices, !notices.isEmpty { message = notices.joined(separator: "\n\n") }
    }

    private func make() {
        guard !isWorking else { return }
        message = nil
        guard creation.start(receive: receiveMakeResult) else { return }
        isWorking = true
    }

    private func receiveMakeResult(_ result: RecoveryCodeService.MakeResult) {
        switch result {
        case .ready(let value):
            typed = ""
            draft = value
        case .full:
            message = "Den holds too many recovery codes for this library right now. Try again in a minute."
        case .collision:
            message = "That code collided with another. Make a new one."
        case .waits:
            message = "Recovery becomes available after the household library finishes updating."
        case .unavailable(let text):
            message = text
        }
        isWorking = false
    }

    private func confirm(_ value: RecoveryCodeService.Draft) async {
        guard draft === value, !isWorking else { return }
        isWorking = true
        let expectedPresentation = presentationGeneration
        let lastGroup = typed
        // Confirmation now owns the ceremony. Forget the one-time secret before the compare-and-set suspends so a
        // background/disappearance cleanup can abandon only a draft that is still genuinely unconfirmed.
        draft = nil
        typed = ""
        let result = await value.confirm(lastGroup: lastGroup)
        guard presentationGeneration == expectedPresentation else {
            // A successful compare-and-set is a committed code and must survive presentation loss. A failed or
            // preflight confirmation leaves this exact ceremony pending, so it is still safe and necessary to end.
            if Self.abandonsAfterPresentationEnd(result) { await value.cancel() }
            if result == .confirmed {
                if isVisible, scenePhase == .active {
                    await refreshStatus()
                } else {
                    reloadConfirmedStatus = true
                }
            }
            isWorking = false
            return
        }
        switch result {
        case .confirmed:
            message = "Your recovery code is on."
            status = await service.status()
            statusUnavailable = status == nil
        case .incorrectGroup:
            draft = value
            message = "That isn’t the last group of the code. Check what you saved."
        case .authorityLost:
            message = "Your profile changed. Make a new recovery code as the Owner."
        case .revocationFailed:
            message = "Your profile changed while Den was saving the code. Return as the Owner and turn it off."
        case .lost(let text):
            message = text
        case .failed:
            draft = value
            message = "Couldn’t confirm the code. Check your connection and try again."
        }
        isWorking = false
    }

    private func reloadStatusIfNeeded() {
        guard reloadConfirmedStatus else { return }
        reloadConfirmedStatus = false
        Task { await refreshStatus() }
    }

    private func refreshStatus() async {
        status = await service.status()
        statusUnavailable = status == nil
    }

    private func cancel(_ value: RecoveryCodeService.Draft) async {
        guard draft === value, !isWorking else { return }
        isWorking = true
        draft = nil
        typed = ""
        await value.cancel()
        isWorking = false
    }

    private func cancelForAuthorityChange(wasMaking: Bool) {
        let hadDraft = draft != nil
        presentationGeneration &+= 1
        if wasMaking { isWorking = false }
        cancelUnconfirmedDraft()
        if hadDraft || wasMaking { message = "Your profile changed. Make a new recovery code as the Owner." }
    }

    private func turnOff() async {
        guard !isWorking else { return }
        isWorking = true
        message = nil
        if await service.turnOff() {
            status = await service.status()
            statusUnavailable = status == nil
            message = "Recovery code turned off."
        } else {
            message = "Couldn’t turn it off. Check your connection and try again."
        }
        isWorking = false
    }
}
