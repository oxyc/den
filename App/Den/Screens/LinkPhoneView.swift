import DenKit
import SwiftUI

/// Settings → Linked devices (EPIC-companion-phone / COMP-06 + COMP-09). Link a phone, tablet or computer to this
/// TV by scanning a QR (or typing the code) in Den on the web; afterwards it can add to your watchlist, add
/// plugins, and Play on TV from anywhere. **Multiple devices** can be linked — each keeps its own inbox
/// (`CompanionLinks`), and the TV drains them all.
struct LinkPhoneView: View {
    @Environment(AppModel.self) private var app
    @Environment(CompanionLinks.self) private var links
    @Environment(Router.self) private var router
    @Environment(\.isPresented) private var isPresented
    @Environment(\.scenePhase) private var scenePhase
    @State private var link: CompanionLinkModel?
    /// Device inbox-key awaiting an unlink confirmation (unlinking is one press otherwise).
    @State private var pendingUnlink: String?
    /// Device awaiting a remove-from-list confirmation.
    @State private var pendingRemoveDevice: LibraryDevices.Device?
    @State private var confirmingRekey = false
    /// nil until a rekey finished; then whether it did.
    @State private var rekeyed: Bool?
    /// A profile household resets with a fresh Owner PIN (profiles-v1 §9.1), behind the profiles gate.
    @State private var rekeyPIN = ""
    @State private var profileResetNotice: String?
    @State private var joinCode = ""
    @State private var confirmingJoin = false
    @State private var joinPhase: JoinPhase?
    @State private var joinOwner = LibraryJoinOperationOwner()
    /// Set while "Use the new key" waits for its confirmation.
    @State private var pendingAdoptHeld: Bool?
    /// nil until "Use the new key" finished; then whether it did.
    @State private var adoptedHeld: Bool?

    enum JoinPhase: Equatable {
        case joining
        /// Joined the library of the named TV.
        case joined(String)
        case failed(String)
    }

    var body: some View {
        SettingsScreen("Linked devices") {
            Form {
                if let library = app.libraryDevices { nameSection(library) }

                if let library = app.libraryDevices, !library.devices.isEmpty {
                    Section {
                        ForEach(library.devices) { device in
                            let isSelf = device.id == library.selfID
                            let status = isSelf ? "This Apple TV"
                                : device.seen.map { "seen \($0.formatted(.dateTime.month().day()))" } ?? ""
                            Button { pendingRemoveDevice = device } label: {
                                HStack {
                                    Label(Self.deviceName(device),
                                          systemImage: device.kind == "tv" ? "appletv" : Self.symbol(for: device.name ?? ""))
                                    Spacer()
                                    Text(status).foregroundStyle(.secondary)
                                    Image(systemName: "minus.circle").foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("library_device_\(device.id)")
                            .accessibilityLabel("Remove \(Self.deviceName(device)) from the list, \(status)")
                        }
                    } header: {
                        Text("Devices with your library")
                    } footer: {
                        Text("The TVs and browsers that have opened your library.")
                    }
                }

                if !links.incomingDevices.isEmpty {
                    Section("Can control this TV") {
                        ForEach(links.incomingDevices) { device in
                            Button { pendingUnlink = device.inboxKey } label: {
                                HStack {
                                    Label(device.name ?? "Phone", systemImage: Self.symbol(for: device.name))
                                    Spacer()
                                    Text("linked \(device.linkedAt.formatted(.dateTime.month().day()))")
                                        .foregroundStyle(.secondary)
                                    Image(systemName: "minus.circle").foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("companion_unlink")
                            .accessibilityLabel("Unlink \(device.name ?? "device") linked \(device.linkedAt.formatted(.dateTime.month().day()))")
                        }
                    }
                }

                if !DenEdge.isConfigured() {
                    noServerSection
                } else {
                Section {
                    PrimaryActionButton(title: "Get a code") {
                        Task { await startLink().link() }
                    }
                    .accessibilityIdentifier("get_link_code")
                    switch link?.phase {
                    case .linked:
                        StatusRow.success("Device linked", id: "companion_linked")
                    case .failed(let message):
                        StatusRow.failure(message, id: "companion_failed")
                    default:
                        EmptyView()
                    }
                } header: {
                    // The code + QR render in a plain band (not plated rows — they aren't buttons).
                    VStack(alignment: .leading, spacing: 8) {
                        Text(links.incomingDevices.isEmpty ? "Link a device" : "Link another device").font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        if case .code(let code) = link?.phase {
                            codeInstructions(code)
                            UserCodeDisplay(code.display, id: "companion_code")
                                .frame(maxWidth: .infinity, alignment: .center)
                            StatusRow.working("Waiting for your device…", id: "companion_waiting")
                        }
                    }
                    .textCase(nil)
                } footer: {
                    Text("Get a code, then scan it on your phone or computer to link it to this TV. It will see your "
                         + "library, and can add to your watchlist and play on this TV from anywhere. You'll be "
                         + "asked to allow it here first.")
                }
                }

                Section {
                    NavigationLink(value: SettingsRoute.recoveryCode) {
                        Label("Recovery code", systemImage: "key")
                    }
                    .accessibilityIdentifier("recovery_code_row")
                } footer: {
                    Text("Opens your library on a new device when none of yours is at hand. Make one, or open a "
                         + "library with one.")
                }

                Section {
                    NavigationLink(value: SettingsRoute.assistants) {
                        Label("Assistants", systemImage: "sparkles")
                    }
                    .accessibilityIdentifier("assistants_row")
                } footer: {
                    Text("Assistants you've allowed to change your library, such as Claude. Revoke one here.")
                }

                Section {
                    NavigationLink(value: SettingsRoute.wakeController) {
                        Label("Wake controller", systemImage: "power.circle")
                    }
                    .accessibilityIdentifier("wake_controller_row")
                } footer: {
                    Text("Enroll the controller on your home server so a remote Play request can wake this Apple TV.")
                }

                Section {
                    TextInputRow(prompt: "ABCD-EFGH-JKLM", text: $joinCode)
                        .accessibilityIdentifier("join_library_code")
                    PrimaryActionButton(title: "Join") { confirmingJoin = true }
                        .disabled(Pairing.parseCode(joinCode) == nil || joinPhase == .joining || joinBlocked != nil)
                        .accessibilityIdentifier("join_library")
                    switch joinPhase {
                    case .joining?:
                        StatusRow.working("Waiting for the other TV to allow this one…", id: "join_waiting")
                    case .joined(let host)?:
                        StatusRow.success("This TV now shares \(host)'s library.", id: "join_done")
                    case .failed(let message)?:
                        StatusRow.failure(message, id: "join_failed")
                    case nil:
                        EmptyView()
                    }
                } header: {
                    Text("Join another TV's library")
                } footer: {
                    Text(joinBlocked ?? "On the other Apple TV, open Settings › Linked devices and get a code — or in Den "
                         + "on the web, Settings › Linked devices › Get a code — then type it here. This TV's titles, "
                         + "watch history, settings and plugins are merged into that library, which both then share. "
                         + "Devices paired to this TV pair again.")
                }

                if app.libraryFormat.resetUnknown {
                    Section {
                        PrimaryActionButton(title: "Use the new key") { pendingAdoptHeld = true }
                            .accessibilityIdentifier("adopt_held_key")
                        if adoptedHeld == false {
                            StatusRow.failure("Couldn't switch to the new key. Try again in a moment.",
                                              id: "adopt_held_failed")
                        }
                    } header: {
                        Text("Reset outcome unknown")
                    } footer: {
                        Text("Your library's old key no longer works, but Den can't tell whether this TV's reset retired "
                             + "it. The new key is kept on this TV, so nothing is lost. If you reset the key on this "
                             + "TV, use the new key. If another device also reset the key, pair again with a code "
                             + "from it instead.")
                    }
                }

                Section {
                    if compoundReset {
                        SecureInputRow(prompt: "Parental PIN", text: $rekeyPIN)
                            .accessibilityIdentifier("rekey_pin")
                    }
                    DestructiveActionButton(title: "Reset library key") { confirmingRekey = true }
                        .disabled(resetBlocked != nil || (compoundReset && rekeyPIN.isEmpty))
                        .accessibilityIdentifier("rekey_library")
                    if compoundReset, app.libraryFormat.format?.profileSetupInProgress == true {
                        PrimaryActionButton(title: "Finish interrupted reset") {
                            Task { await finishInterruptedReset() }
                        }
                        .disabled(rekeyPIN.isEmpty)
                        .accessibilityIdentifier("rekey_finish_interrupted")
                    }
                    if let profileResetNotice {
                        StatusRow.failure(profileResetNotice, id: "rekey_profile_notice")
                    }
                    switch rekeyed {
                    case true?:
                        StatusRow.success("Library key reset. Pair your devices again.", id: "rekey_done")
                        // The old code opened the old key; a reset offers a new one and doesn't force it (§9).
                        NavigationLink(value: SettingsRoute.recoveryCode) {
                            Label("Make a new recovery code", systemImage: "key")
                        }
                        .accessibilityIdentifier("rekey_new_recovery_code")
                    case false?:
                        StatusRow.failure("Couldn't reset the library key. Try again in a moment.", id: "rekey_failed")
                    case nil:
                        EmptyView()
                    }
                } footer: {
                    Text(resetBlocked ?? "Unlinking a device stops this TV listening to it, but it still holds your library's key. "
                         + "Resetting the key moves your library to a new one and deletes the old copy, so a device "
                         + "you unlinked can't read or change your library from then on. Keys it already saw stay "
                         + "valid: change those at TMDB and the other services. Devices paired here pair again; your "
                         + "other Apple TVs follow on their own.")
                }
            }
        }
        .alert("Reset library key?", isPresented: $confirmingRekey) {
            Button("Reset", role: .destructive) { Task { await rekey() } }
            Button("Cancel", role: .cancel) { confirmingRekey = false }
        } message: {
            Text("Your library moves to a new key, with its watch history and everything in it. A recovery code you "
                 + "made stops working. Every other device will need to pair again; your other Apple TVs on this "
                 + "iCloud account follow on their own.")
        }
        .alert("Join another TV's library?", isPresented: $confirmingJoin) {
            Button("Join") { beginJoin() }
            Button("Cancel", role: .cancel) { confirmingJoin = false }
        } message: {
            Text("This TV's titles, settings and plugins are merged into it. Every device paired to this TV will "
                 + "need to pair again.")
        }
        .accessibilityIdentifier("link_phone_screen")
        .onChange(of: isPresented) { _, presented in
            joinPresentationHooks.screenVisibilityChanged(isPresented: presented)
        }
        .onChange(of: router.selection) { _, tab in
            joinPresentationHooks.routerSelectionChanged(tab)
        }
        .onChange(of: scenePhase) { _, phase in
            joinPresentationHooks.scenePhaseChanged(phase)
        }
        .onChange(of: LibraryJoinOperationOwner.authorizationID(app: app, links: links)) { _, _ in
            joinPresentationHooks.authorityReplaced()
        }
        .alert("Allow “\(approvingDevice ?? "")”?", isPresented: approvalPrompt) {
            Button("Allow") { link?.answer(true) }
            Button("Don't Allow", role: .cancel) { link?.answer(false) }
        } message: {
            Text("It will see your library, and can add to your watchlist, add plugins and play on this TV.")
        }
        .onDisappear { link?.answer(false) }
        .confirmDelete($pendingUnlink, title: "Unlink device?", confirmLabel: "Unlink",
                       message: { _ in "This device will no longer control this TV, but it still holds your library's "
                           + "key. To shut it out of your library too, reset the library key afterwards." },
                       perform: { key in
                           links.remove(key)
                           Task { await app.forgetLink(key) }
                       })
        .confirmDelete($pendingRemoveDevice, title: "Remove from the list?",
                       message: { device in "\(Self.deviceName(device)) is only taken off this list. It still holds your "
                           + "library's key and lists itself again the next time it opens your library. To shut a "
                           + "device out, reset the library key." },
                       perform: { device in app.libraryDevices?.remove(device.id) })
        .confirmDelete($pendingAdoptHeld, title: "Use the new key?", confirmLabel: "Use the new key",
                       message: { _ in "Only if you reset the library key on this TV. If another device reset it, "
                           + "this TV would go on alone with its own copy of the library: pair again instead." },
                       perform: { _ in Task { await adoptHeld() } })
    }

    /// Take up the held reset's key (`LibraryLogSync.adoptHeld`); the notice clears with the sync that follows.
    private func adoptHeld() async {
        adoptedHeld = await app.librarySync?.adoptHeld() == true
    }

    /// Why joining another library, or resetting the key, is off for now (`LibraryFormatStatus`).
    private var joinBlocked: String? { app.libraryFormat.joinBlocked }
    private var resetBlocked: String? {
        if app.kidCreationBlocksProfileKeyReset {
            return String(localized: "Finish the saved Kid creation before resetting the household key.")
        }
        return app.libraryFormat.resetBlocked(compoundResetAvailable: app.profileKeyResetAvailable)
    }

    /// The device waiting to be allowed, by the name it gave in the pairing — which den-edge can't change.
    private var approvingDevice: String? {
        if case .approving(let device) = link?.phase { return device }
        return nil
    }

    /// Shown while a device waits; the buttons answer (Menu is the cancel button's).
    private var approvalPrompt: Binding<Bool> {
        Binding(get: { approvingDevice != nil }, set: { _ in })
    }

    /// Move the library to a new key, then drop the paired devices: they held the old key, and pair again for the
    /// new one. Six-character links never get it: pairing is the only way to the library key.
    private func rekey() async {
        if compoundReset {
            await finish(app.resetProfileHouseholdKey(pin: takePIN()))
            return
        }
        guard let sync = app.librarySync, await sync.rekey() else {
            rekeyed = false
            return
        }
        await dropPairedDevices()
        rekeyed = true
    }

    /// Paired devices hold the library key this TV had; they pair again for the one it has now.
    private func dropPairedDevices() async {
        for device in links.devices where device.isPaired {
            links.remove(device.inboxKey)
            await app.forgetLink(device.inboxKey)
        }
    }

    /// Fresh flow each time (so a second/third device can be linked). The device is filed under the credential its
    /// link key derives; it reads the library, settings and keys from the record log, so nothing is published to it.
    private func startLink() -> CompanionLinkModel {
        link?.answer(false)
        let model = CompanionLinkModel(
            client: PairingClient(http: app.http, baseURL: DenEdge.baseURL()),
            deviceID: { app.libraryDevices?.ensureSelfID() },
            libraryKey: { await app.librarySync?.resolveLibraryKey().flatMap { Data(base64Encoded: $0) } },
            onLink: { credential, device, linkKey in links.add(inboxKey: credential, name: device, linkKey: linkKey) })
        link = model
        return model
    }
}

extension LinkPhoneView {
    /// Snapshot every authority and value before the first await. A presentation replacement can then invalidate
    /// the owner without a late result reading a newer profile, sync, link set, device identity or input field.
    private func beginJoin() {
        let operation = LinkPhoneJoinOperation(
            code: joinCode,
            label: app.libraryDevices?.selfName ?? LibraryDevices.defaultName,
            pairing: PairingClient(http: app.http, baseURL: DenEdge.baseURL()),
            identity: app.libraryDevices.map {
                LibraryJoinDeviceIdentity(client: InboxClient(http: app.http, baseURL: DenEdge.baseURL()),
                                          name: $0.selfName, deviceID: $0.ensureSelfID())
            }
        )
        joinPhase = .joining
        guard joinOwner.start(app: app, links: links, operation: { lease in
            await operation.run(lease: lease) { outcome in
                switch outcome {
                case .joined(let host):
                    joinCode = ""
                    joinPhase = .joined(host)
                case .failed(let message):
                    joinPhase = .failed(message)
                }
            }
        }) else {
            joinPhase = .failed("Your profile changed. Return as the Owner and try again.")
            return
        }
    }

    private var joinPresentationHooks: LibraryJoinPresentationHooks {
        LibraryJoinPresentationHooks(resume: {}, end: leaveJoinPresentation)
    }

    private func leaveJoinPresentation(_ reason: RecoveryCodePresentationLifecycle.EndReason) {
        _ = reason
        joinOwner.invalidate()
        confirmingJoin = false
        joinCode = ""
        joinPhase = nil
        link?.answer(false)
        link = nil
    }
}

@MainActor
struct LinkPhoneJoinOperation {
    enum Outcome: Equatable { case joined(String), failed(String) }
    typealias Pair = @MainActor @Sendable () async throws -> PairingClient.JoinOutcome
    typealias Join = @MainActor @Sendable (LibraryJoinOperationOwner.Lease, Data) async -> Bool

    private let pair: Pair
    private let join: Join
    private let identity: LibraryJoinDeviceIdentity?

    init(code: String, label: String, pairing: PairingClient, identity: LibraryJoinDeviceIdentity?) {
        pair = { try await pairing.join(code: code, label: label) }
        join = { lease, key in await lease.sync.join(libraryKey: key) }
        self.identity = identity
    }

    /// Test seam at the existing pairing and durable-join suspension points.
    init(identity: LibraryJoinDeviceIdentity? = nil, pair: @escaping Pair, join: @escaping Join) {
        self.identity = identity
        self.pair = pair
        self.join = join
    }

    /// Join the library of the TV showing the typed code, then reconcile only the initiating credentials. Publishing
    /// stays inside this operation so cancellation cannot land between returning an outcome and the view applying it.
    func run(lease: LibraryJoinOperationOwner.Lease, receive: @MainActor (Outcome) -> Void) async {
        do {
            let outcome = try await pair()
            guard lease.isCurrent else { return }
            guard case .joined(let handover) = outcome else {
                receive(.failed(LinkPhoneView.joinFailure(outcome)))
                return
            }
            guard await join(lease, handover.libraryKey) else {
                guard lease.isCurrent else { return }
                receive(.failed("Couldn't switch this TV to that library. Try again in a moment."))
                return
            }
            await lease.reconcileCommittedLinks()
            await lease.reconcileCommittedHost(
                inboxKey: Pairing.linkCredential(handover.linkKey), name: handover.host,
                deviceID: handover.hostDeviceId, linkKey: handover.linkKey, identity: identity
            )
            guard lease.isCurrent else { return }
            receive(.joined(handover.host))
        } catch {
            DenLog.shared.error(.pairing, "joining a library failed: \(error)")
            guard lease.isCurrent else { return }
            receive(.failed(DenErrorCopy.message(for: error)))
        }
    }
}

/// A profile household resets through the compound flow (profiles-v1 §9.1), behind the profiles gate and a fresh
/// Owner PIN; the legacy reset above stays for a library with no profiles.
extension LinkPhoneView {
    /// What this TV is called on the other devices: "Play on <name>" when the household has more than one TV.
    fileprivate func nameSection(_ library: LibraryDevices) -> some View {
        Section {
            TextInputRow(prompt: LibraryDevices.defaultName, text: Binding(
                get: { library.selfName },
                set: { name in
                    library.rename(name)
                    app.librarySync?.scheduleSync()
                }))
                .accessibilityIdentifier("tv_name")
        } header: {
            Text("This TV's name")
        } footer: {
            Text("Your other devices offer “Play on \(library.selfName)” when there's more than one TV.")
        }
    }

    fileprivate var compoundReset: Bool { app.libraryFormat.profileTopologyPresent && app.profileKeyResetAuthorized }

    fileprivate func finishInterruptedReset() async {
        await finish(app.finishInterruptedProfileKeyReset(pin: takePIN()))
    }

    /// The PIN is used once and never kept in view state.
    fileprivate func takePIN() -> String {
        defer { rekeyPIN = "" }
        return rekeyPIN
    }

    fileprivate func finish(_ outcome: LibraryLogSync.ProfileResetOutcome) async {
        profileResetNotice = nil
        switch outcome {
        case .reset:
            await dropPairedDevices()
            rekeyed = true
        case .cancelled:
            rekeyed = nil
            profileResetNotice = "The reset was released before it finished. Nothing moved; try again."
        case .anotherDeviceMustFinish:
            rekeyed = nil
            profileResetNotice = "Another device must finish this reset."
        case .busy:
            rekeyed = nil
            profileResetNotice = String(localized: "Finish the saved Kid creation before resetting the household key.")
        case .failed:
            rekeyed = false
        }
    }
}
