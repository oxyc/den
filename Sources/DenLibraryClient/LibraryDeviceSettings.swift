import CryptoKit
import DenKit
import Foundation

/// The shared `set:devices` settings bridge for companion clients.
///
/// The complete directory lives only in memory: this preserves fields written by newer clients during live
/// convergence without placing household play capabilities, pending addon URLs, or unknown future values in
/// `UserDefaults`. A caller that wants an offline list should persist only its own display-safe projection.
public actor LibraryDeviceSettings: SettingsSyncing {
    /// Opaque proof of the exact command capability used for a waking append. The raw play key never leaves this
    /// actor; its fingerprint and revision let the later retry fail closed after any replacement.
    struct WakingTransportReceipt: Sendable, Equatable {
        fileprivate let targetID: String
        fileprivate let playKeyFingerprint: Data
        fileprivate let authorityRevision: UInt64
    }
    enum ReceiptListeningState: Sendable, Equatable {
        case listening
        case notListening
        case authorityLost
    }
    struct DeviceCapabilities: Sendable {
        let devices: [LibraryDeviceDirectory.Device]
        let playTargets: [LibraryDeviceDirectory.Device]
    }
    enum RoutedTransportDispatch: Sendable, Equatable {
        case sent(targetID: String)
        /// No TV was listening; the command was queued for the exact writer, whose wake controller den-edge asks to
        /// wake it. The TV applies it when Den is back in front, inside the TV's two-minute freshness window.
        case waking(targetID: String, receipt: WakingTransportReceipt)
        /// No TV was listening and the exact writer cannot be woken: nothing was queued.
        case unreachable(targetID: String)
        case failed(targetID: String)
        case unavailable
    }
    /// Web, LG, and Samsung currently model every non-TV holder as `browser`. Publishing a new `mobile` value before
    /// those readers preserve it would silently rewrite the iOS entry to `browser` on their next heartbeat.
    public static let compatibleMobileKind = "browser"
    public static let seenInterval: TimeInterval = 24 * 60 * 60

    private let identity: LibraryDeviceIdentityResolution
    private let now: @Sendable () -> Date
    private var name: String
    private var directory: LibraryDeviceDirectory
    private var pendingRemovedDeviceIDs = Set<String>()
    private var targetAuthorityRevisions: [String: UInt64] = [:]

    public init(identity: LibraryDeviceIdentityResolution, name: String,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.identity = identity
        self.name = Self.cleanName(name)
        self.now = now
        directory = LibraryDeviceDirectory()
    }

    /// A display-safe snapshot. `LibraryDeviceDirectory.Device` deliberately contains neither play keys nor URLs.
    public func devices() -> [LibraryDeviceDirectory.Device] {
        directory.devices(localID: identity.id)
    }

    /// Display-safe devices that currently have a valid household playback capability. The capability itself
    /// stays actor-isolated and is never returned to an app view or persisted outside the encrypted library row.
    func playTargetDevices() -> [LibraryDeviceDirectory.Device] {
        deviceCapabilities().playTargets
    }

    func deviceCapabilities() -> DeviceCapabilities {
        let projected = directory.devices(localID: identity.id)
        let devices = Dictionary(uniqueKeysWithValues: projected.map { ($0.id, $0) })
        return DeviceCapabilities(
            devices: projected,
            playTargets: directory.playTargets.compactMap { devices[$0.id] }
        )
    }

    /// Resolve and use the capability in one actor-isolated operation so UI/session state never handles a raw key.
    func sendPlay(_ push: PlayPush, to targetID: String, requestID: String? = nil,
                  using client: InboxClient) async -> Bool {
        guard !Task.isCancelled, let target = directory.playTarget(for: targetID) else { return false }
        return await client.sendPlay(householdPlayKey: target.key, push: push, requestID: requestID)
    }

    /// Route transport to the exact playback writer when it is listening, or to the sole other listening TV.
    /// Multiple fallback listeners are ambiguous. With no listener at all every TV is asleep or out of Den: the
    /// command is queued for the exact writer only when `wakeable` says a wake controller can bring it back (the queued
    /// append is what makes den-edge wake it), else nothing is sent. When every probe is unavailable, retain
    /// exact-writer behavior for an older den-edge that predates `/inbox/listening`, matching Den Web's rule.
    /// Raw play keys remain actor-isolated throughout selection and dispatch; `wakeable` sees only the TV's lane.
    func sendTransport(_ push: PlaybackTransportPush, intendedTargetID: String, using client: InboxClient,
                       wakeable: @Sendable (String) async -> Bool = { _ in false }) async -> RoutedTransportDispatch {
        guard !Task.isCancelled,
              let intended = directory.playTarget(for: intendedTargetID),
              intended.controlVersion.map({ $0 >= 1 }) == true else {
            return .unavailable
        }
        let candidates = [intended] + directory.playTargets.filter {
            $0.id != intendedTargetID && $0.controlVersion.map({ $0 >= 1 }) == true
        }
        let observations = await listeningStates(for: candidates, using: client)
        var waking = false
        var selection = Self.selectTransportTarget(candidates, observations: observations)
        if selection == nil, Self.noneListening(candidates, observations: observations) {
            guard await wakeable(Pairing.assistantLane(intended.key)) else {
                return Task.isCancelled ? .unavailable : .unreachable(targetID: intended.id)
            }
            waking = true
            selection = intended
        }
        guard !Task.isCancelled, let selected = selection,
              let current = directory.playTarget(for: selected.id),
              current.controlVersion.map({ $0 >= 1 }) == true,
              current.key == selected.key else { return .unavailable }
        let sent = await client.sendTransport(householdPlayKey: selected.key, push: push)
        guard !Task.isCancelled,
              let current = directory.playTarget(for: selected.id),
              current.controlVersion.map({ $0 >= 1 }) == true,
              current.key == selected.key else { return .unavailable }
        guard sent else { return .failed(targetID: selected.id) }
        if waking { return .waking(targetID: selected.id, receipt: wakingReceipt(for: selected)) }
        return .sent(targetID: selected.id)
    }

    /// Whether the exact command capability used by the waking append is listening again.
    func listeningState(for receipt: WakingTransportReceipt, using client: InboxClient) async
        -> ReceiptListeningState {
        guard let target = exactTarget(for: receipt) else { return .authorityLost }
        let state = await client.listening(householdPlayKey: target.key)
        guard exactTarget(for: receipt) != nil else { return .authorityLost }
        return state == .listening ? .listening : .notListening
    }

    /// Append the one post-wake retry without re-entering general routing. The exact receipt is checked on both
    /// sides of the request, suppressing stale success if replacement races an append already in progress.
    func retryTransport(_ push: PlaybackTransportPush, for receipt: WakingTransportReceipt,
                        using client: InboxClient) async -> RoutedTransportDispatch {
        guard !Task.isCancelled, let target = exactTarget(for: receipt) else { return .unavailable }
        let sent = await client.sendTransport(householdPlayKey: target.key, push: push)
        guard !Task.isCancelled, exactTarget(for: receipt) != nil else { return .unavailable }
        return sent ? .sent(targetID: target.id) : .failed(targetID: target.id)
    }

    private func wakingReceipt(for target: LibraryDeviceDirectory.PlayTarget) -> WakingTransportReceipt {
        WakingTransportReceipt(
            targetID: target.id, playKeyFingerprint: Self.fingerprint(target.key),
            authorityRevision: targetAuthorityRevisions[target.id, default: 0]
        )
    }

    private func exactTarget(for receipt: WakingTransportReceipt) -> LibraryDeviceDirectory.PlayTarget? {
        guard targetAuthorityRevisions[receipt.targetID, default: 0] == receipt.authorityRevision,
              let target = directory.playTarget(for: receipt.targetID),
              target.controlVersion.map({ $0 >= 1 }) == true,
              Self.fingerprint(target.key) == receipt.playKeyFingerprint else { return nil }
        return target
    }

    private static func fingerprint(_ key: Data) -> Data { Data(SHA256.hash(data: key)) }

    /// Every probe answered and none is listening: each TV is asleep or out of Den (an older den-edge answers none).
    private static func noneListening(_ candidates: [LibraryDeviceDirectory.PlayTarget],
                                      observations: [String: InboxListeningState]) -> Bool {
        candidates.allSatisfy { observations[$0.id] == .notListening }
    }

    private func listeningStates(for candidates: [LibraryDeviceDirectory.PlayTarget], using client: InboxClient)
        async -> [String: InboxListeningState] {
        await withTaskGroup(of: (String, InboxListeningState).self) { group in
            for target in candidates {
                group.addTask { (target.id, await client.listening(householdPlayKey: target.key)) }
            }
            var observed = [String: InboxListeningState]()
            for await (id, state) in group { observed[id] = state }
            return observed
        }
    }

    private static func selectTransportTarget(
        _ candidates: [LibraryDeviceDirectory.PlayTarget], observations: [String: InboxListeningState]
    ) -> LibraryDeviceDirectory.PlayTarget? {
        guard let intended = candidates.first else { return nil }
        if observations[intended.id] == .listening { return intended }
        let listening = candidates.filter { observations[$0.id] == .listening }
        if listening.count == 1 { return listening[0] }
        if observations.count == candidates.count,
           observations.values.allSatisfy({ $0 == .unavailable }) { return intended }
        return nil
    }

    @discardableResult
    public func rename(_ value: String) -> Bool {
        let updated = Self.cleanName(value)
        guard updated != name else { return false }
        name = updated
        publishHeartbeat()
        return true
    }

    /// Forget a holder everywhere on the next log write. The local iOS holder lists itself again immediately.
    @discardableResult
    public func remove(_ id: String) -> Bool {
        guard Pairing.isStampDeviceID(id) else { return false }
        let before = targetAuthorities()
        pendingRemovedDeviceIDs.insert(id)
        let changed = directory.remove(id)
        advanceTargetAuthorities(from: before)
        return changed
    }

    public func settings() -> [String: [String: ConfigValue?]] {
        let before = targetAuthorities()
        _ = directory.migrateAliases(identity)
        publishHeartbeat()
        advanceTargetAuthorities(from: before)
        return ["devices": directory.managedValues]
    }

    public func apply(_ changes: [String: [String: ConfigValue?]]) {
        guard let devices = changes["devices"] else { return }
        let before = targetAuthorities()
        _ = directory.apply(devices, identity: identity)
        advanceTargetAuthorities(from: before)
    }

    public func hydrateSettings(_ snapshot: [String: [String: ConfigValue?]]) async {
        guard let devices = snapshot["devices"] else { return }
        let before = targetAuthorities()
        // `settings()` may already have published this device, or the user may have removed a cached holder before
        // the first network pass. Restore only names this instance has not touched, so the saved cursor cannot
        // resurrect a local edit before that edit is pushed.
        for name in devices.keys {
            guard let parts = LibraryDeviceDirectory.split(name), pendingRemovedDeviceIDs.contains(parts.id) else {
                continue
            }
            _ = directory.clear(parts.field, for: parts.id)
        }
        let untouched = devices.filter { name, _ in
            guard directory.entries[name] == nil, !directory.tombstones.contains(name) else { return false }
            guard let parts = LibraryDeviceDirectory.split(name) else { return true }
            return !pendingRemovedDeviceIDs.contains(parts.id)
        }
        _ = directory.apply(untouched, identity: identity)
        advanceTargetAuthorities(from: before)
    }

    public nonisolated var legacyManagedSettings: Set<String> { ["devices/*"] }

    private func publishHeartbeat() {
        let id = identity.id
        _ = directory.set("name", for: id, to: .string(name))
        _ = directory.set("kind", for: id, to: .string(Self.compatibleMobileKind))
        _ = directory.set("format", for: id, to: .int(LibraryDocument.format))

        let nowMS = Int(now().timeIntervalSince1970 * 1_000)
        let seenIsFresh: Bool
        if case .int(let seen)? = directory.value("seen", for: id) {
            seenIsFresh = seen <= nowMS && Double(nowMS) - Double(seen) < Self.seenInterval * 1_000
        } else {
            seenIsFresh = false
        }
        if !seenIsFresh { _ = directory.set("seen", for: id, to: .int(nowMS)) }

        // These are TV capabilities, never iOS claims. Clear a stale value if this installation id was previously
        // used by a TV build; do not manufacture tombstones for fields that have never existed.
        for field in ["play", "control", "pending"] where directory.value(field, for: id) != nil {
            _ = directory.clear(field, for: id)
        }
    }

    private struct TargetAuthority: Equatable {
        let playKey: Data
        let controlVersion: Int?
    }

    private func targetAuthorities() -> [String: TargetAuthority] {
        Dictionary(uniqueKeysWithValues: directory.playTargets.map {
            ($0.id, TargetAuthority(playKey: $0.key, controlVersion: $0.controlVersion))
        })
    }

    private func advanceTargetAuthorities(from before: [String: TargetAuthority]) {
        let after = targetAuthorities()
        for id in Set(before.keys).union(after.keys) where before[id] != after[id] {
            targetAuthorityRevisions[id, default: 0] &+= 1
        }
    }

    private static func cleanName(_ raw: String) -> String {
        let cleaned = Pairing.cleanLabel(raw)
        return cleaned.isEmpty ? "iPhone or iPad" : cleaned
    }
}
