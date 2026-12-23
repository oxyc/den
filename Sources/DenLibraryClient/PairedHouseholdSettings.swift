import DenKit
import Foundation
import Synchronization

/// Household settings composition for paired Apple clients.
///
/// Devices remain the only group this client writes. The Owner PIN and plugin offers are observed from the complete
/// authenticated settings snapshot solely for local authorization; neither is returned from `settings()`.
actor PairedHouseholdSettings: SettingsSyncing {
    enum PINState: Sendable, Equatable {
        case unknown
        case unavailable
        case absent
        case stored
        case invalid
    }

    enum PINVerification: Sendable, Equatable {
        case unknown
        case unavailable
        case absent
        case matches
        case incorrect
        case invalid
    }

    private struct ObservedPIN: Sendable {
        var state = PINState.unknown
        var stored: String?
    }

    private let devices: LibraryDeviceSettings
    private let addons: PairedAddonApprovalStore
    private let servers = PairedServerSettings()
    private var hydratedPlugins: Set<String> = []
    private var hydratedTrust: [String: Data] = [:]
    private nonisolated let observedPIN = Mutex(ObservedPIN())

    init(devices: LibraryDeviceSettings,
         addons: PairedAddonApprovalStore = PairedAddonApprovalStore(secure: InMemorySecureStore())) {
        self.devices = devices
        self.addons = addons
    }

    func deviceSnapshot() async -> [LibraryDeviceDirectory.Device] {
        await devices.devices()
    }

    func deviceCapabilities() async -> LibraryDeviceSettings.DeviceCapabilities {
        await devices.deviceCapabilities()
    }

    func sendPlay(_ push: PlayPush, to targetID: String, requestID: String? = nil,
                  using client: InboxClient) async -> Bool {
        await devices.sendPlay(push, to: targetID, requestID: requestID, using: client)
    }

    func sendTransport(_ push: PlaybackTransportPush, intendedTargetID: String, using client: InboxClient,
                       wakeable: @escaping @Sendable (String) async -> Bool) async
        -> LibraryDeviceSettings.RoutedTransportDispatch {
        await devices.sendTransport(push, intendedTargetID: intendedTargetID, using: client, wakeable: wakeable)
    }

    func listeningState(for receipt: LibraryDeviceSettings.WakingTransportReceipt, using client: InboxClient) async
        -> LibraryDeviceSettings.ReceiptListeningState {
        await devices.listeningState(for: receipt, using: client)
    }

    func retryTransport(_ push: PlaybackTransportPush, for receipt: LibraryDeviceSettings.WakingTransportReceipt,
                        using client: InboxClient) async -> LibraryDeviceSettings.RoutedTransportDispatch {
        await devices.retryTransport(push, for: receipt, using: client)
    }

    func renameDevice(_ name: String) async -> Bool {
        await devices.rename(name)
    }

    func removeDevice(_ id: String) async -> Bool {
        await devices.remove(id)
    }

    nonisolated var pinState: PINState { observedPIN.withLock(\.state) }

    nonisolated func invalidatePINObservation() {
        observedPIN.withLock {
            $0.state = .unavailable
            $0.stored = nil
        }
    }

    func invalidateAddonObservation() async {
        addons.invalidate()
    }

    func addonSnapshot() async -> PairedAddonApprovalStore.Snapshot? {
        await addons.snapshot()
    }

    func approveAddon(_ id: String) async -> Bool {
        await addons.approve(id)
    }

    func declineAddon(_ id: String) async -> Bool {
        await addons.decline(id)
    }

    func revokeAddon(_ id: String) async -> Bool {
        await addons.revoke(id)
    }

    func serverSnapshot() async -> [PairedServerConnection]? { await servers.snapshot() }
    func replaceServer(_ server: ConnectedServer) async -> PairedServerSettings.Receipt? {
        await servers.replace(server)
    }
    func removeServer(_ kind: ConnectedServer.Kind) async -> PairedServerSettings.Receipt? {
        await servers.remove(kind)
    }
    func rollbackServer(_ receipt: PairedServerSettings.Receipt) async { await servers.rollback(receipt) }

    nonisolated func acceptPINObservation(_ observation: AuthenticatedSettingObservation) {
        observedPIN.withLock { pin in
            switch observation {
            case .unavailable:
                pin.state = .unavailable
                pin.stored = nil
            case .absent:
                pin.state = .absent
                pin.stored = nil
            case .value(.string(let candidate)) where ParentalPINCredential.isStoredPIN(candidate):
                pin.state = .stored
                pin.stored = candidate
            case .value:
                pin.state = .invalid
                pin.stored = nil
            }
        }
    }

    /// Whether the household holds an Owner PIN that a candidate can be checked against.
    nonisolated var hasOwnerPIN: Bool {
        observedPIN.withLock { pin in
            if case .stored = pin.state { return pin.stored != nil }
            return false
        }
    }

    nonisolated func verifyOwnerPIN(_ candidate: String) -> PINVerification {
        observedPIN.withLock { pin in
            switch pin.state {
            case .unknown: return .unknown
            case .unavailable: return .unavailable
            case .absent: return .absent
            case .invalid: return .invalid
            case .stored:
                guard let stored = pin.stored else { return .invalid }
                return ParentalPINCredential.matchesStoredPIN(candidate, stored: stored) ? .matches : .incorrect
            }
        }
    }

    func settings() async -> [String: [String: ConfigValue?]] {
        var result = await devices.settings()
        for (group, values) in await servers.settings() {
            result[group, default: [:]].merge(values) { _, new in new }
        }
        return result
    }

    func apply(_ changes: [String: [String: ConfigValue?]]) async {
        await devices.apply(changes)
        await servers.apply(changes)
    }

    func hydrateSettings(_ snapshot: [String: [String: ConfigValue?]]) async {
        await devices.hydrateSettings(snapshot)
        await servers.hydrate(snapshot)
        hydratedPlugins = Set((snapshot["plugins"] ?? [:]).compactMap { key, value in
            value == .bool(true) ? key : nil
        })
        hydratedTrust = (snapshot["trust"] ?? [:]).reduce(into: [:]) { result, entry in
            guard case .string(let text)? = entry.value,
                  let key = DatasetSignature.publicKey(fromBase64: text) else { return }
            result[entry.key] = key
        }
    }

    func pulled(reachedHead: Bool, held: [String: Set<String>]) async {
        defer {
            hydratedPlugins.removeAll(keepingCapacity: false)
            hydratedTrust.removeAll(keepingCapacity: false)
        }
        await servers.authorize(reachedHead: reachedHead)
        guard reachedHead else {
            addons.invalidate()
            return
        }
        await addons.reconcile(hydratedPlugins, trustedKeys: hydratedTrust)
    }

    nonisolated var legacyManagedSettings: Set<String> { ["devices/*"] }

    nonisolated func invalidateServerAuthorization() { servers.invalidateAuthorization() }

    nonisolated func deactivate() { servers.deactivate() }
}
