import DenKit
import Foundation
import Observation

/// The devices that hold the library, as the library log's `devices` group lists them (den-spec library-v2 §3):
/// `<d>.name`, `<d>.kind` and `<d>.seen` for each stamp device id `d`, and a TV's `<d>.pending`. Display-safe fields
/// are cached in `UserDefaults` so Settings shows the list offline; play capabilities live in the device-only
/// Keychain, and credential-bearing pending URLs are live sync state only. `SettingsLogBridge` mirrors the complete
/// in-memory directory both ways. This TV writes its own entries under its device id.
@MainActor
@Observable
final class LibraryDevices {
    typealias Device = LibraryDeviceDirectory.Device

    /// Portable wire state; this shell owns only persistence and this TV's self-publication.
    private var directory: LibraryDeviceDirectory
    /// Offline display metadata for `<d>.pending`; URLs themselves are never cached in defaults.
    private var pendingCounts: [String: Int]
    /// The library association of an in-memory play capability whose Keychain write has not succeeded yet.
    private var unprotectedPlayLibrary: String?
    /// Whether this TV lists itself. Taken off the list — here or elsewhere — it stops until the next launch, which is
    /// the next time it opens the library.
    private var listsSelf = true

    /// The addons waiting for approval on this TV, as `<d>.pending` publishes them: another device shows that this TV
    /// still has one to approve, and approval stays here. Set by `AppModel`.
    var pendingAddons: @MainActor () -> [String] = { [] }
    private let defaults: UserDefaults
    private let now: () -> Date
    private let deviceIdentity: LibraryDeviceIdentityProvider
    private let secure: any SecureStore
    /// The id of the library this TV holds (`LibraryWire.Keys.id`), nil before it has one: the household play key
    /// is made for one library key and remade for the next.
    private let libraryID: () -> String?

    static let entriesKey = "den.libraryDevices"
    static let removedKey = "den.libraryDevices.removed"
    static let pendingCountsKey = "den.libraryDevices.pendingCounts"
    /// The stamp device id `LibraryLogSync` makes once per installation.
    static let deviceIDKey = LibraryDeviceIdentity.defaultsKey
    /// The name the person gave this TV.
    static let nameKey = "den.tvName"
    /// The library id the published play key was made for.
    static let playKeyLibraryKey = "den.libraryDevices.playKeyLibrary"
    /// What this TV calls itself until it is given a name.
    static let defaultName = "Apple TV"
    static let selfKind = "tv"
    /// `<d>.seen` is rewritten at most once in this long.
    static let seenInterval: TimeInterval = 24 * 60 * 60

    private struct ProtectedPlayCapability: Codable {
        let library: String
        let play: String
    }

    private enum ProtectedPlayRead {
        case value(String)
        case missing
        case failed
    }

    private static let cachedFields: Set<String> = ["name", "kind", "seen", "format", "control", "played"]

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = { Date() },
         libraryID: @escaping () -> String? = { nil },
         secure: any SecureStore = AppSecrets.secureStore,
         deviceIdentity: LibraryDeviceIdentityProvider? = nil) {
        self.defaults = defaults
        self.now = now
        self.libraryID = libraryID
        self.secure = secure
        self.deviceIdentity = deviceIdentity ?? { LibraryDeviceIdentity.resolution(in: defaults) }
        selfName = Self.cleanName(defaults.string(forKey: Self.nameKey))
        var entries: [String: ConfigValue] = [:]
        let hadCachedEntries = defaults.data(forKey: Self.entriesKey) != nil
        if let data = defaults.data(forKey: Self.entriesKey) {
            do {
                entries = try JSONDecoder().decode([String: ConfigValue].self, from: data)
            } catch {
                DenLog.shared.error(.library, "the library's device list doesn't decode: \(error)")
            }
        }
        directory = LibraryDeviceDirectory(
            entries: entries,
            tombstones: Set(defaults.stringArray(forKey: Self.removedKey) ?? [])
        )
        pendingCounts = defaults.dictionary(forKey: Self.pendingCountsKey)?.reduce(into: [:]) { counts, entry in
            if let count = entry.value as? Int, count > 0 { counts[entry.key] = count }
        } ?? [:]
        unprotectedPlayLibrary = nil

        let identity = self.deviceIdentity()
        let migratedAliases = directory.migrateAliases(identity)
        refreshPendingCounts()
        migrateLegacyPlayCapability(for: identity.id)
        let heldLegacyLibraryMarker = defaults.object(forKey: Self.playKeyLibraryKey) != nil
        if unprotectedPlayLibrary == nil { defaults.removeObject(forKey: Self.playKeyLibraryKey) }
        // Rewrite every pre-existing cache once. Besides migrating valid legacy fields, this drops an undecodable
        // old blob rather than leaving bytes that may contain a play key or credential-bearing pending URL.
        if migratedAliases || hadCachedEntries || heldLegacyLibraryMarker { persist() }
    }

    /// This TV's stamp device id, once the library log has made one.
    var selfID: String? { deviceIdentity().id }

    /// What this TV calls itself: its `<d>.name`, the label it gives in pairing, and what "Play on …" says elsewhere.
    private(set) var selfName: String

    /// Name this TV. An empty name goes back to the default. The new name reaches the other devices with the next sync.
    func rename(_ raw: String) {
        let name = Self.cleanName(raw)
        guard name != selfName else { return }
        selfName = name
        if name == Self.defaultName {
            defaults.removeObject(forKey: Self.nameKey)
        } else {
            defaults.set(name, forKey: Self.nameKey)
        }
    }

    /// Pairing's label rules (pairing-v1 §3): trimmed, no control characters, at most 40 scalars, never empty.
    private static func cleanName(_ raw: String?) -> String {
        let name = Pairing.cleanLabel(raw ?? "")
        return name.isEmpty ? defaultName : name
    }

    /// The household play key this TV publishes as `<d>.play` (den-spec inbox-v1 §5); nil before it holds a library.
    var selfPlayKey: Data? {
        guard let library = libraryID() else { return nil }
        switch protectedPlayCapability(for: library) {
        case .value(let play): return Pairing.playKey(play)
        case .failed:
            guard unprotectedPlayLibrary == library else { return nil }
            return selfID.flatMap { directory.playKey(for: $0) }
        case .missing:
            guard unprotectedPlayLibrary == library else { return nil }
            return selfID.flatMap { directory.playKey(for: $0) }
        }
    }

    /// Record that a play sent from another device started here (`<d>.played`), so senders offer this TV first.
    func markPlayed() {
        guard let id = selfID else { return }
        if set("\(id).played", .int(Int(now().timeIntervalSince1970 * 1000))) { persist() }
    }

    /// The installation's stable stamp device id, creating the same 16-character identity LibraryLogSync would.
    /// Pairing needs it before the next log write so labels never have to stand in for identity.
    func ensureSelfID() -> String {
        deviceIdentity().id
    }

    /// The listed devices: this TV first, then the most recently seen.
    var devices: [Device] {
        directory.devices(localID: selfID).map { device in
            guard device.pendingCount == 0, let cached = pendingCounts[device.id] else { return device }
            return Device(id: device.id, name: device.name, kind: device.kind, seen: device.seen,
                          format: device.format, pendingCount: cached,
                          controlVersion: device.controlVersion, played: device.played)
        }
    }

    /// The group as the log carries it: every entry, each removed one as nil. This TV's own entries are written
    /// first (while it lists itself), `seen` only when the last one is a day old.
    func settings() -> [String: ConfigValue?] {
        migrateAliasedEntries()
        if listsSelf, let id = selfID { listSelf(id) }
        return directory.managedValues
    }

    /// Entries another device wrote. A known field of the wrong type (`name`/`kind` not a string, `seen` not an
    /// int) is ignored; a field this TV doesn't know is kept as it came. Removals all apply, however many.
    func apply(_ changes: [String: ConfigValue?]) {
        let identity = deviceIdentity()
        let result = directory.apply(changes, identity: identity)
        for name in result.rejected {
            if LibraryDeviceDirectory.split(name) == nil {
                DenLog.shared.error(.library, "library log: a devices entry isn't <device>.<field> — ignored")
            } else {
                DenLog.shared.error(.library, "library log: devices \(name) has the wrong type — ignored")
            }
        }
        if result.removedDeviceIDs.contains(identity.id) {
            // A ready build that sees itself removed must list itself in the very next batch, not wait for a
            // relaunch: it may still hold tracker work, and the switch must continue to see that holder.
            listsSelf = true
            unprotectedPlayLibrary = nil
            _ = secure.set(nil, for: .householdPlayCapability)
            listSelf(identity.id)
        }
        if result.changed { persist() }
    }

    /// Collapse cached/logged rows written under a pre-migration id into the current device row and retain
    /// tombstones for the old names, so another device cannot keep presenting this installation twice.
    private func migrateAliasedEntries() {
        if directory.migrateAliases(deviceIdentity()) { persist() }
    }

    /// Take a device off the list. It still holds the library key; it lists itself again when it next opens the
    /// library.
    func remove(_ id: String) {
        _ = directory.remove(id)
        pendingCounts[id] = nil
        if id == selfID {
            listsSelf = true
            unprotectedPlayLibrary = nil
            _ = secure.set(nil, for: .householdPlayCapability)
        }
        persist()
    }

    private func listSelf(_ id: String) {
        var changed = set("\(id).name", .string(selfName))
        changed = set("\(id).kind", .string(Self.selfKind)) || changed
        changed = publishPlayKey(id) || changed
        let nowMS = Int(now().timeIntervalSince1970 * 1000)
        let fresh: Bool
        if case .int(let seen)? = directory.value("seen", for: id) {
            fresh = seen <= nowMS && Double(nowMS - seen) < Self.seenInterval * 1000
        } else {
            fresh = false
        }
        if !fresh { changed = set("\(id).seen", .int(nowMS)) || changed }
        changed = set("\(id).format", .int(LibraryDocument.format)) || changed
        // 2: the household transport (inbox-v1 §5) and play results (den-spec play-results-v1 §6).
        changed = set("\(id).control", .int(2)) || changed
        // Retire readiness fields written solely to coordinate the removed v2→v3 handoff.
        for field in ["facade", "delivers", "connectedAt:simkl", "connectedAt:trakt",
                      "waiting:simkl", "waiting:trakt", "handoff:simkl", "handoff:trakt"]
            where directory.value(field, for: id) != nil {
            _ = directory.clear(field, for: id)
            changed = true
        }
        // Written only while something waits, and cleared once nothing does, so a TV with no offers carries no entry.
        let pending = pendingAddons().sorted()
        if !pending.isEmpty {
            changed = set("\(id).pending", .stringArray(pending)) || changed
        } else if directory.value("pending", for: id) != nil {
            _ = directory.clear("pending", for: id)
            changed = true
        }
        if changed { persist() }
    }

    /// Keep `<d>.play` for the library this TV holds: a fresh random key for each library key, since a device shut out
    /// by a reset still knows the old one (inbox-v1 §5). Nothing before the TV holds a library.
    private func publishPlayKey(_ id: String) -> Bool {
        guard let library = libraryID() else { return false }
        switch protectedPlayCapability(for: library) {
        case .value(let play): return set("\(id).play", .string(play))
        case .failed: return false // never mint a replacement over a Keychain item we could not read
        case .missing:
            // A legacy cached key remains live for this launch even when its first Keychain write failed.
            if unprotectedPlayLibrary == library, case .string(let held)? = directory.value("play", for: id),
               Pairing.playKey(held) != nil {
                if protect(play: held, for: library) {
                    unprotectedPlayLibrary = nil
                    defaults.removeObject(forKey: Self.playKeyLibraryKey)
                    persist()
                }
                return false
            }
            let play = Pairing.newPlayKey()
            if !protect(play: play, for: library) {
                unprotectedPlayLibrary = library
                defaults.set(library, forKey: Self.playKeyLibraryKey)
            }
            return set("\(id).play", .string(play))
        }
    }

    private func migrateLegacyPlayCapability(for id: String) {
        guard case .string(let play)? = directory.value("play", for: id), Pairing.playKey(play) != nil,
              let library = defaults.string(forKey: Self.playKeyLibraryKey) ?? libraryID()
        else { return }
        switch protectedPlayCapability(for: library) {
        case .value(let protected):
            // Once present, protected storage is authoritative over a stale defaults cache.
            _ = directory.set("play", for: id, to: .string(protected))
        case .missing:
            if !protect(play: play, for: library) { unprotectedPlayLibrary = library }
        case .failed:
            // Keep the decoded value available to this launch without overwriting an item we could not inspect.
            unprotectedPlayLibrary = library
        }
    }

    @discardableResult
    private func protect(play: String, for library: String) -> Bool {
        guard Pairing.playKey(play) != nil,
              let data = try? JSONEncoder().encode(ProtectedPlayCapability(library: library, play: play))
        else { return false }
        let encoded = String(decoding: data, as: UTF8.self)
        return secure.set(encoded, for: .householdPlayCapability)
            && secure.read(.householdPlayCapability) == .value(encoded)
    }

    private func protectedPlayCapability(for library: String) -> ProtectedPlayRead {
        switch secure.read(.householdPlayCapability) {
        case .failed: return .failed
        case .missing: return .missing
        case .value(let raw):
            guard let stored = decodedPlayCapability(raw), Pairing.playKey(stored.play) != nil else { return .failed }
            guard stored.library == library else { return .missing }
            return .value(stored.play)
        }
    }

    /// The stored capability decoded, kept beside the text it came from: the inbox asks for `selfPlayKey` on every
    /// tick, and the item only changes when a library key does.
    @ObservationIgnored private var lastDecodedPlay: (raw: String, stored: ProtectedPlayCapability?)?

    private func decodedPlayCapability(_ raw: String) -> ProtectedPlayCapability? {
        if let lastDecodedPlay, lastDecodedPlay.raw == raw { return lastDecodedPlay.stored }
        let stored = raw.data(using: .utf8).flatMap { try? JSONDecoder().decode(ProtectedPlayCapability.self, from: $0) }
        lastDecodedPlay = (raw, stored)
        return stored
    }

    private func set(_ name: String, _ value: ConfigValue) -> Bool {
        guard let parts = LibraryDeviceDirectory.split(name) else { return false }
        return directory.set(parts.field, for: parts.id, to: value)
    }

    private func persist() {
        refreshPendingCounts()
        // The defaults cache is intentionally display-only. The complete directory remains in memory and flows to
        // `SettingsRow`; omitting a key from this cache neither emits a tombstone nor removes it from the log.
        let displayEntries = directory.entries.filter { name, _ in
            guard let parts = LibraryDeviceDirectory.split(name) else { return false }
            if Self.cachedFields.contains(parts.field) { return true }
            // Preserve only this installation's legacy play key while its device-only Keychain migration is
            // pending. Every remote capability and pending URL is still scrubbed immediately. The marker lets a
            // later launch prove which library the held key belongs to and retry without breaking linked clients.
            return parts.id == selfID && parts.field == "play" && unprotectedPlayLibrary != nil
        }
        do {
            defaults.set(try JSONEncoder().encode(displayEntries), forKey: Self.entriesKey)
        } catch {
            DenLog.shared.error(.library, "the library's device list couldn't be encoded: \(error)")
        }
        if pendingCounts.isEmpty {
            defaults.removeObject(forKey: Self.pendingCountsKey)
        } else {
            defaults.set(pendingCounts, forKey: Self.pendingCountsKey)
        }
        if directory.tombstones.isEmpty {
            defaults.removeObject(forKey: Self.removedKey)
        } else {
            defaults.set(directory.tombstones.sorted(), forKey: Self.removedKey)
        }
    }

    private func refreshPendingCounts() {
        for name in directory.tombstones {
            guard let parts = LibraryDeviceDirectory.split(name), parts.field == "pending" else { continue }
            pendingCounts[parts.id] = nil
        }
        for (name, value) in directory.entries {
            guard let parts = LibraryDeviceDirectory.split(name), parts.field == "pending",
                  case .stringArray(let urls) = value else { continue }
            pendingCounts[parts.id] = urls.isEmpty ? nil : urls.count
        }
    }
}
