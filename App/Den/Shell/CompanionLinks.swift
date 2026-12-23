import DenKit
import Foundation
import Observation

/// The devices (phones/tablets) linked to this TV (EPIC-companion-phone). Each link mints its own
/// inbox on den-edge, so the set is a list of `inboxKey`s the TV drains together — linking a second
/// device *adds* to the set rather than replacing the first.
///
/// Persisted as JSON in this TV's Keychain (the keys are push tokens) — not iCloud's, since the links are this TV's
/// (`SecretKey.isDeviceOnly`). `@Observable`, so
/// Settings and the manage screen reflect a link/unlink immediately (the previous single-key design
/// read the Keychain once and never refreshed — the "Not linked" label went stale).
@MainActor
@Observable
final class CompanionLinks {
    struct Device: Codable, Identifiable, Equatable, Sendable {
        let inboxKey: String
        let linkedAt: Date
        /// What the device called itself when it linked ("Mac", "iPhone"). nil for links made before
        /// devices said, which decode unchanged.
        var name: String?
        /// Stable library stamp device id. nil for links made before pairing exchanged identity.
        var deviceID: String?
        /// The link key, base64, of a device joined through pairing (den-spec pairing v1): it opens the device's
        /// sealed inbox messages. nil for links made with a six-character code.
        var linkKey: String?
        /// True when this TV joined another host and sends to that host's inbox. Missing is an old incoming link.
        var outgoing: Bool?
        /// The last local identity successfully delivered through this outgoing link. Missing causes an upgrade resend.
        var sentIdentityName: String?
        var sentIdentityDeviceID: String?
        var id: String { inboxKey }
        /// A paired device reads the record log with the library key it holds. One that isn't was linked with a
        /// six-character code, which den-edge no longer serves (`AppModel.retireSixCharacterLinks`).
        var isPaired: Bool { linkKey != nil }
        var isOutgoing: Bool { outgoing == true }
    }

    private(set) var devices: [Device]
    private let store: any SecureStore
    private let clock: () -> Date
    private static let key: SecretKey = .companionInboxKey

    init(store: any SecureStore = AppSecrets.secureStore, now: @escaping () -> Date = { Date() }) {
        self.store = store
        self.clock = now
        self.devices = Self.load(store)
    }

    var incomingDevices: [Device] { devices.filter { !$0.isOutgoing } }
    var isLinked: Bool { !incomingDevices.isEmpty }
    var inboxKeys: [String] { incomingDevices.map(\.inboxKey) }
    /// The links made with a six-character code, to be retired.
    var unpairedKeys: [String] { incomingDevices.filter { !$0.isPaired }.map(\.inboxKey) }
    /// Each paired device's link key, by its credential.
    var linkKeys: [String: Data] {
        incomingDevices.reduce(into: [:]) { keys, device in
            keys[device.inboxKey] = device.linkKey.flatMap { Data(base64Encoded: $0) }
        }
    }

    /// Add a newly-linked device (idempotent on the key); `linkKey` for one joined through pairing.
    func add(inboxKey: String, name: String? = nil, deviceID: String? = nil, linkKey: Data? = nil) {
        guard !inboxKey.isEmpty, !devices.contains(where: { $0.inboxKey == inboxKey }) else { return }
        devices.append(Device(inboxKey: inboxKey, linkedAt: clock(), name: name, deviceID: deviceID,
                              linkKey: linkKey?.base64EncodedString()))
        persist()
    }

    /// Keep the outbound link and authenticated host identity separately from set:devices, which can arrive later.
    func addHost(inboxKey: String, name: String, deviceID: String?, linkKey: Data) {
        guard !inboxKey.isEmpty, deviceID.map(Pairing.isStampDeviceID) ?? true else { return }
        if let index = devices.firstIndex(where: { $0.inboxKey == inboxKey }) {
            devices[index].name = name
            if let deviceID { devices[index].deviceID = deviceID }
            devices[index].linkKey = linkKey.base64EncodedString()
            devices[index].outgoing = true
        } else {
            devices.append(Device(inboxKey: inboxKey, linkedAt: clock(), name: name, deviceID: deviceID,
                                  linkKey: linkKey.base64EncodedString(), outgoing: true))
        }
        persist()
    }

    /// Deliver this TV's stable identity once per link and again after an upgrade or local name/id change.
    /// Failed sends stay pending and retry on the next foreground sync.
    func syncOutgoingIdentities(using client: InboxClient, name: String, deviceID: String) async {
        guard Pairing.isStampDeviceID(deviceID) else { return }
        let pending = devices.filter {
            $0.isOutgoing && ($0.sentIdentityName != name || $0.sentIdentityDeviceID != deviceID)
        }
        for device in pending {
            await syncOutgoingIdentity(device, using: client, name: name, deviceID: deviceID)
        }
    }

    /// Deliver identity to one exact committed host without sweeping unrelated links. A library join uses this so
    /// a replacement link added while the durable key move was in flight neither receives stale work nor gets its
    /// bookkeeping overwritten. Normal foreground reconciliation still calls `syncOutgoingIdentities` above.
    func syncOutgoingIdentity(for inboxKey: String, using client: InboxClient, name: String, deviceID: String) async {
        guard let device = devices.first(where: { $0.inboxKey == inboxKey }) else { return }
        await syncOutgoingIdentity(device, using: client, name: name, deviceID: deviceID)
    }

    private func syncOutgoingIdentity(_ device: Device, using client: InboxClient,
                                      name: String, deviceID: String) async {
        guard Pairing.isStampDeviceID(deviceID), device.isOutgoing,
              device.sentIdentityName != name || device.sentIdentityDeviceID != deviceID,
              let encoded = device.linkKey, let linkKey = Data(base64Encoded: encoded),
              await client.sendDevice(linkKey: linkKey, name: name, deviceID: deviceID),
              let index = devices.firstIndex(where: { $0.inboxKey == device.inboxKey }),
              devices[index] == device
        else { return }
        devices[index].sentIdentityName = name
        devices[index].sentIdentityDeviceID = deviceID
        persist()
    }

    /// Name a linked device as it calls itself. A no-op for an unknown key or an unchanged name.
    func rename(_ inboxKey: String, to name: String) {
        guard let index = devices.firstIndex(where: { $0.inboxKey == inboxKey }), devices[index].name != name else { return }
        devices[index].name = name
        persist()
    }

    /// Apply the sender-authenticated identity message for a link, preserving old name-only records.
    func identify(_ inboxKey: String, name: String, deviceID: String?) {
        guard let index = devices.firstIndex(where: { $0.inboxKey == inboxKey }) else { return }
        let changed = devices[index].name != name || (deviceID != nil && devices[index].deviceID != deviceID)
        guard changed else { return }
        devices[index].name = name
        if let deviceID { devices[index].deviceID = deviceID }
        persist()
    }

    func remove(_ inboxKey: String) {
        devices.removeAll { $0.inboxKey == inboxKey }
        persist()
    }

    func removeAll() {
        devices.removeAll()
        persist()
    }

    private func persist() {
        let json = (try? JSONEncoder().encode(devices)).flatMap { String(data: $0, encoding: .utf8) }
        store.set(devices.isEmpty ? nil : json, for: Self.key)
    }

    private static func load(_ store: any SecureStore) -> [Device] {
        guard let raw = store.string(for: Self.key), !raw.isEmpty else { return [] }
        // A legacy single raw inboxKey (pre-multi-device) is a bare token; the list is a JSON array. A list
        // that no longer decodes must not be "migrated" as if it were one key — that linked a device whose
        // inbox key was the whole JSON text.
        guard raw.hasPrefix("[") else { return [Device(inboxKey: raw, linkedAt: Date())] }
        do {
            return try JSONDecoder().decode([Device].self, from: Data(raw.utf8))
        } catch {
            DenLog.shared.error(.pairing, "linked-device list no longer decodes (\(raw.count) chars): \(error)")
            return []
        }
    }
}
