import DenKit
import DenLibraryClient
import SwiftUI

/// Settings › Linked devices › Recovery code (den-spec wire/recovery-code.md §6, §8): make a code, show it once, have
/// its last group typed back before it goes live, show what den-edge counts of it, turn it off — and open a library
/// with one. The code is held in this screen's memory only, until it closes; it never reaches `DenLog`.
struct RecoveryCodeView: View {
    @Environment(AppModel.self) private var app
    @Environment(CompanionLinks.self) private var links
    @Environment(Router.self) private var router
    @Environment(\.isPresented) private var isPresented
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = RecoveryCodeModel()
    @State private var confirmingNew = false
    @State private var pendingTurnOff: Bool?
    @State private var redeemCode = ""
    @State private var confirmingSwitch: RecoveryCodeService.Redemption?
    @State private var redemptionTask: Task<Void, Never>?
    @State private var redemptionGeneration = 0
    @State private var adoptionOwner = LibraryJoinOperationOwner()

    var body: some View {
        SettingsScreen("Recovery code", description: "A recovery code opens your library on a new device when none of "
                       + "yours is at hand: every TV lost or reset, or a new Apple ID. It's made on this TV; Den keeps "
                       + "only a sealed copy of your library key that the code opens.") {
            Form {
                switch model.phase {
                case .show:
                    codeSection
                case .confirming:
                    confirmingSection
                case .lost(let message):
                    Section {
                        PrimaryActionButton(title: "Close") { Task { await model.close(app) } }
                            .accessibilityIdentifier("recovery_lost_close")
                    } footer: {
                        Text(message)
                    }
                default:
                    statusSection
                }
                redeemSection
            }
        }
        .accessibilityIdentifier("recovery_code_screen")
        .task { await model.load(app) }
        // The code ends when the screen is popped, another tab is chosen (the screen stays pushed under Settings), or
        // the app leaves the foreground, where a TV app can sit suspended for days. Not on `onDisappear`: the
        // full-screen keyboard the last group is typed in may cover the screen.
        .onChange(of: isPresented) { _, presented in
            presentationHooks.screenVisibilityChanged(isPresented: presented)
        }
        .onChange(of: router.selection) { _, tab in
            presentationHooks.routerSelectionChanged(tab)
        }
        .onChange(of: scenePhase) { _, phase in
            presentationHooks.scenePhaseChanged(phase)
        }
        .onChange(of: LibraryJoinOperationOwner.authorizationID(app: app, links: links)) { _, _ in
            presentationHooks.authorityReplaced()
        }
        .alert("Make a new recovery code?", isPresented: $confirmingNew) {
            Button("Make a new code") { model.make(app) }
            Button("Cancel", role: .cancel) { confirmingNew = false }
        } message: {
            Text("Your current code stops working.")
        }
        .confirmDelete($pendingTurnOff, title: "Turn off your recovery code?", confirmLabel: "Turn off",
                       message: { _ in "It stops opening your library. Anyone who already used it keeps what they "
                           + "opened: reset the library key to cut them off." },
                       perform: { _ in Task { await model.turnOff(app) } })
        .alert(model.holdsLibrary() ? "Switch this TV to that library?" : "Open that library on this TV?",
               isPresented: Binding(get: { confirmingSwitch != nil },
                                    set: { if !$0 { confirmingSwitch = nil } })) {
            Button(model.holdsLibrary() ? "Switch" : "Open") {
                if let redemption = confirmingSwitch { beginAdoption(redemption) }
                confirmingSwitch = nil
            }
            Button("Cancel", role: .cancel) { confirmingSwitch = nil }
        } message: {
            Text("This TV's titles, settings and plugins are merged into it. Every device paired to this TV will need "
                 + "to pair again.")
        }
    }

    @ViewBuilder private var statusSection: some View {
        Section {
            if model.phase == .making {
                StatusRow.working("Working…", id: "recovery_making")
            } else if model.waits {
                // A row to hold focus, so Menu pops to Linked devices while making waits for the library update.
                PrimaryActionButton(title: "Check again") { Task { await model.load(app) } }
                    .accessibilityIdentifier("recovery_check_again")
            } else if model.status?.live != nil {
                PrimaryActionButton(title: "Make a new code") { confirmingNew = true }
                    .accessibilityIdentifier("recovery_make_new")
                DestructiveActionButton(title: "Turn off") { pendingTurnOff = true }
                    .accessibilityIdentifier("recovery_turn_off")
            } else {
                PrimaryActionButton(title: "Make a recovery code") { model.make(app) }
                    .disabled(model.status == nil && !model.loaded)
                    .accessibilityIdentifier("recovery_make")
            }
        } header: {
            Text(model.statusText).textCase(nil).accessibilityIdentifier("recovery_status")
        } footer: {
            Text(model.footer)
        }
    }

    @ViewBuilder private var codeSection: some View {
        Section {
            TextInputRow(prompt: "Last 4 characters", text: $model.typed)
                .accessibilityIdentifier("recovery_confirm_group")
            ActionButtonRow {
                Button("I've saved it") { Task { await model.save(app) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.phase == .confirming || model.typed.count < 4)
                    .accessibilityIdentifier("recovery_saved")
                Button("Cancel") { Task { await model.cancel() } }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("recovery_cancel")
            }
        } header: {
            // The code renders in a plain band, not a plated row: it isn't a button.
            VStack(alignment: .leading, spacing: 12) {
                Text("Anyone with this code can open your library. Write it down or keep it in a password manager. "
                     + "Den can't show it again.")
                    .font(.callout).foregroundStyle(.secondary)
                if let code = model.prepared?.code {
                    UserCodeDisplay(code, id: "recovery_code")
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 8)
                }
                Text("To confirm you saved it, type its last group.").font(.callout).foregroundStyle(.secondary)
            }
            .textCase(nil)
        } footer: {
            if let message = model.message { Text(message) }
        }
    }

    private var confirmingSection: some View {
        StatusRow.working("Saving…", id: "recovery_confirming")
    }

    @ViewBuilder private var redeemSection: some View {
        Section {
            TextInputRow(prompt: "XXXX-XXXX-XXXX-XXXX-XXXX-XXXX", text: $redeemCode)
                .accessibilityIdentifier("recovery_redeem_code")
            PrimaryActionButton(title: "Open with code") {
                beginRedeem()
            }
            .disabled(redeemCode.trimmingCharacters(in: .whitespaces).isEmpty || model.redeeming)
            .accessibilityIdentifier("recovery_redeem")
            if model.redeeming {
                StatusRow.working("Working…", id: "recovery_redeeming")
            }
        } header: {
            Text("Open with a recovery code")
        } footer: {
            Text(model.redeemMessage ?? app.libraryFormat.joinBlocked
                 ?? "Type a recovery code to open its library on this TV.")
        }
    }

    private func beginRedeem() {
        guard !model.redeeming else { return }
        redemptionGeneration &+= 1
        let expected = redemptionGeneration
        let submitted = redeemCode
        redemptionTask?.cancel()
        redemptionTask = Task {
            let redemption = await model.redeem(submitted, app: app)
            guard !Task.isCancelled, redemptionGeneration == expected else { return }
            redemptionTask = nil
            if let redemption {
                redeemCode = ""
                confirmingSwitch = redemption
            }
        }
    }

    private func beginAdoption(_ redemption: RecoveryCodeService.Redemption) {
        adoptionOwner.start(app: app, links: links) { lease in
            await model.adopt(redemption, app: app, lease: lease)
        }
    }

    private func resumeRecovery() {
        guard isPresented, router.selection == Router.settingsTag, scenePhase == .active else { return }
        Task { await model.load(app) }
    }

    private var presentationHooks: LibraryJoinPresentationHooks {
        LibraryJoinPresentationHooks(resume: resumeRecovery, end: leaveRecovery)
    }

    private func leaveRecovery(_ reason: RecoveryCodePresentationLifecycle.EndReason) {
        redemptionGeneration &+= 1
        redemptionTask?.cancel()
        redemptionTask = nil
        redeemCode = ""
        confirmingSwitch = nil
        adoptionOwner.invalidate()
        model.leaveRedemption()
        model.leave(reason)
    }
}

/// The screen's state: the code while it is shown, and what den-edge and the library say of the live one.
@MainActor
@Observable
final class RecoveryCodeModel {
    enum Phase: Equatable { case idle, making, show, confirming, lost(String) }

    private(set) var phase: Phase = .idle
    private(set) var status: RecoveryCodeService.Status?
    private(set) var loaded = false
    private(set) var waits = false
    private(set) var prepared: RecoveryCodeService.Draft?
    private(set) var message: String?
    var redeeming = false
    var redeemMessage: String?
    var typed = ""
    @ObservationIgnored private var recovery: RecoveryCodeService?
    @ObservationIgnored private var creation: RecoveryCodeService.Creation?
    @ObservationIgnored private var presentationGeneration: UInt64 = 0
    @ObservationIgnored private var loadingGeneration: UInt64?
    @ObservationIgnored private var redemptionGeneration = 0

    init(recovery: RecoveryCodeService? = nil) {
        self.recovery = recovery
    }

    var creationIsRunning: Bool { creation?.isRunning == true }

    var statusText: String {
        if waits { return "Available after the library update." }
        if !loaded { return "Checking your recovery code…" }
        guard let status else { return "Couldn't reach Den to check your recovery code." }
        if status.broken { return "Your recovery code no longer works: make a new one." }
        guard let live = status.live else { return "Off" }
        let made = live.createdAt.formatted(.dateTime.month().day().year())
        let opened = live.lastOpenedAt.map { ", last \($0.formatted(.dateTime.month().day()))" } ?? ""
        return "On · made \(made) on \(live.deviceName). Opened \(live.opens) \(live.opens == 1 ? "time" : "times")\(opened)"
            + " — your own redeems count too."
    }

    var footer: String {
        var lines: [String] = []
        if let message { lines.append(message) }
        if status?.live?.reposted == true { lines.append("Den had lost this code and was given it again, so its count started over.") }
        if (status?.live?.opens ?? 0) > 0 {
            lines.append("Opened more times than you expect? Turn it off, then reset the library key under Linked "
                         + "devices: turning it off alone doesn't take back a key already opened.")
        }
        return lines.joined(separator: "\n\n")
    }

    /// Opening this screen reconciles (§7).
    func load(_ app: AppModel) async {
        let expectedPresentation = presentationGeneration
        let expectedAuthority = authorizationID(app)
        guard loadingGeneration != expectedPresentation else { return }
        loadingGeneration = expectedPresentation
        defer {
            if loadingGeneration == expectedPresentation { loadingGeneration = nil }
        }
        let service = service(app)
        guard await app.librarySync?.recoveryKeeper() != nil else {
            guard current(expectedPresentation, authority: expectedAuthority, app: app) else { return }
            loaded = true
            return
        }
        let nextWaits = await service.makingWaits()
        guard current(expectedPresentation, authority: expectedAuthority, app: app) else { return }
        let nextStatus = await service.status()
        guard current(expectedPresentation, authority: expectedAuthority, app: app) else { return }
        waits = nextWaits
        status = nextStatus
        loaded = true
        if let notices = status?.notices, !notices.isEmpty { message = notices.joined(separator: "\n\n") }
    }

    func make(_ app: AppModel) {
        guard phase != .making, phase != .confirming, prepared == nil else { return }
        let service = service(app)
        let owner = creation ?? service.creation()
        creation = owner
        let expectedPresentation = presentationGeneration
        let expectedAuthority = authorizationID(app)
        guard owner.start(receive: { [weak self, weak app] result in
            guard let self, let app else {
                if case .ready(let draft) = result { Task { await draft.cancel() } }
                return
            }
            self.receiveMakeResult(result, presentation: expectedPresentation,
                                   authority: expectedAuthority, app: app)
        }) else { return }
        message = nil
        phase = .making
    }

    private func receiveMakeResult(_ result: RecoveryCodeService.MakeResult, presentation: UInt64,
                                   authority: String, app: AppModel) {
        guard current(presentation, authority: authority, app: app) else {
            if case .ready(let draft) = result { Task { await draft.cancel() } }
            return
        }
        switch result {
        case .ready(let draft):
            prepared = draft
            typed = ""
            phase = .show
        case .full:
            phase = .idle
            message = "Den holds too many codes for this library just now. Try again in a minute."
        case .collision:
            phase = .idle
            message = "That code collided with another. Make a new one."
        case .waits:
            phase = .idle
            waits = true
        case .unavailable(let text):
            phase = .idle
            message = text
        }
    }

    func save(_ app: AppModel) async {
        guard let made = prepared else { return }
        let expectedPresentation = presentationGeneration
        let expectedAuthority = authorizationID(app)
        let lastGroup = typed
        phase = .confirming
        message = nil
        // Confirmation owns this exact ceremony from here. Presentation cleanup forgets the secret immediately but
        // cannot revoke a compare-and-set that may already have committed.
        prepared = nil
        typed = ""
        let result = await made.confirm(lastGroup: lastGroup)
        guard current(expectedPresentation, authority: expectedAuthority, app: app) else {
            if Self.abandonsAfterPresentationEnd(result) { await made.cancel() }
            return
        }
        switch result {
        case .confirmed:
            end()
            message = "Your recovery code is on."
            let nextStatus = await service(app).status()
            guard current(expectedPresentation, authority: expectedAuthority, app: app) else { return }
            status = nextStatus
        case .incorrectGroup:
            prepared = made
            phase = .show
            message = "That isn't the last group of your code. Check what you wrote down."
        case .authorityLost:
            end()
            message = "Your profile changed. Make a new recovery code as the Owner."
        case .revocationFailed:
            end()
            message = "Your profile changed while Den was saving the code. Return as the Owner and turn it off."
        case .lost(let text):
            end()
            phase = .lost(text)
        case .failed:
            prepared = made
            phase = .show
            message = "Couldn't save that. Check that this Apple TV is online, then confirm again."
        }
    }

    /// A failed/preflight confirmation leaves a pending ceremony. All other outcomes are already settled or may be
    /// durably live, so presentation loss must not cancel them.
    static func abandonsAfterPresentationEnd(_ result: RecoveryCodeService.ConfirmResult) -> Bool {
        result == .failed || result == .incorrectGroup
    }

    /// The code leaves memory: this screen no longer holds it.
    private func end() {
        prepared = nil
        typed = ""
        phase = .idle
    }

    func cancel() async {
        guard let made = prepared else { return }
        end()
        await made.cancel()
    }

    /// Leaving ends only a still-unconfirmed presentation (§6 step 4). Creation and confirmation each retain exact
    /// cleanup ownership until their suspended work settles.
    func leave(_ reason: RecoveryCodePresentationLifecycle.EndReason = .screen) {
        presentationGeneration &+= 1
        loadingGeneration = nil
        creation?.invalidate()
        let made = prepared
        let hadCeremony = phase == .making || phase == .show || phase == .confirming
        end()
        message = reason == .authorityReplacement && hadCeremony
            ? "Your profile changed. Make a new recovery code as the Owner." : nil
        if reason == .authorityReplacement {
            status = nil
            loaded = false
            waits = false
        }
        if let made { Task { await made.cancel() } }
    }

    func close(_ app: AppModel) async {
        phase = .idle
        message = nil
        await load(app)
    }

    func turnOff(_ app: AppModel) async {
        let expectedPresentation = presentationGeneration
        let expectedAuthority = authorizationID(app)
        message = nil
        if await service(app).turnOff() {
            guard current(expectedPresentation, authority: expectedAuthority, app: app) else { return }
            let nextStatus = await service(app).status()
            guard current(expectedPresentation, authority: expectedAuthority, app: app) else { return }
            status = nextStatus
        } else {
            guard current(expectedPresentation, authority: expectedAuthority, app: app) else { return }
            message = "Couldn't turn it off. Check that this Apple TV is online."
        }
    }

    /// Whether this TV holds a library already, which opening another one would move it out of.
    func holdsLibrary() -> Bool {
        if case .value = AppSecrets.secureStore.read(.libraryKey) { return true }
        return false
    }

    /// §8 steps 1–4. The library key, or nil with `redeemMessage` saying why.
    func redeem(_ text: String, app: AppModel) async -> RecoveryCodeService.Redemption? {
        redemptionGeneration &+= 1
        let expected = redemptionGeneration
        redeeming = true
        redeemMessage = nil
        defer { if redemptionGeneration == expected { redeeming = false } }
        let result = await RecoveryCodeService.redeem(text, http: app.http, edgeURL: DenEdge.baseURL())
        guard redemptionGeneration == expected, !Task.isCancelled else { return nil }
        switch result {
        case .success(let redemption): return redemption
        case .failure(let error):
            redeemMessage = error.message
            return nil
        }
    }

    func leaveRedemption() {
        redemptionGeneration &+= 1
        redeeming = false
        redeemMessage = nil
    }

    func authorizationID(_ app: AppModel) -> String {
        guard app.activeProfile.mode == .owner, let sync = app.librarySync else { return "unavailable" }
        return "\(app.activeProfile.runtimeAuthorityID):\(ObjectIdentifier(sync))"
    }

    private func current(_ presentation: UInt64, authority: String, app: AppModel) -> Bool {
        presentationGeneration == presentation && authorizationID(app) == authority && !Task.isCancelled
    }

    private func service(_ app: AppModel) -> RecoveryCodeService {
        if let recovery { return recovery }
        let created = RecoveryCodeService(
            keeper: { await app.librarySync?.recoveryKeeper() },
            libraryKey: {
                guard let encoded = await app.librarySync?.resolveLibraryKey(),
                      let key = Data(base64Encoded: encoded), key.count == 32 else { return nil }
                return key
            },
            authority: {
                guard app.activeProfile.mode == .owner, let sync = app.librarySync else { return nil }
                return "\(app.activeProfile.runtimeAuthorityID):\(ObjectIdentifier(sync))"
            }
        )
        recovery = created
        return created
    }
}
