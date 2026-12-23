import Foundation

/// The portable projection of the encrypted `set:devices` settings group (library-v2 §3).
///
/// This type owns only wire-facing directory semantics. It deliberately knows nothing about
/// `UserDefaults`, Observation, or an app's lifecycle. In particular, a stamp device id is an
/// identity hint rather than a credential; pairing credentials never belong in this directory.
public struct LibraryDeviceDirectory: Sendable, Equatable {
    public struct Device: Identifiable, Sendable, Equatable {
        public let id: String
        public let name: String?
        public let kind: String?
        public let seen: Date?
        public let format: Int?
        /// How many addons await approval, without exposing manifest URLs that may embed credentials.
        public let pendingCount: Int
        /// Household transport protocol version; absent means play-only.
        public let controlVersion: Int?
        public let played: Date?

        public init(id: String, name: String?, kind: String?, seen: Date?, format: Int? = nil,
                    pendingCount: Int = 0, controlVersion: Int? = nil, played: Date? = nil) {
            self.id = id
            self.name = name
            self.kind = kind
            self.seen = seen
            self.format = format
            self.pendingCount = pendingCount
            self.controlVersion = controlVersion
            self.played = played
        }
    }

    /// A TV that can receive a household play. The key is intentionally absent from `Device`, so ordinary
    /// directory UI and diagnostics cannot accidentally expose this household capability.
    public struct PlayTarget: Identifiable, Sendable, Equatable {
        public let id: String
        public let name: String?
        public let key: Data
        public let controlVersion: Int?
        public let played: Date?

        public init(id: String, name: String?, key: Data, controlVersion: Int?, played: Date?) {
            self.id = id
            self.name = name
            self.key = key
            self.controlVersion = controlVersion
            self.played = played
        }
    }

    public struct ApplyResult: Sendable, Equatable {
        public let changed: Bool
        public let rejected: Set<String>
        public let removedDeviceIDs: Set<String>

        public init(changed: Bool, rejected: Set<String> = [], removedDeviceIDs: Set<String> = []) {
            self.changed = changed
            self.rejected = rejected
            self.removedDeviceIDs = removedDeviceIDs
        }
    }

    /// Every live value, including fields this build does not understand and must preserve.
    public private(set) var entries: [String: ConfigValue]
    /// Cleared setting names that remain managed until their stamped null reaches the shared row.
    public private(set) var tombstones: Set<String>

    public init(entries: [String: ConfigValue] = [:], tombstones: Set<String> = []) {
        self.entries = entries
        self.tombstones = tombstones.subtracting(entries.keys)
    }

    /// Every live value and every pending clear, in the shape `SettingsRow` consumes.
    public var managedValues: [String: ConfigValue?] {
        var values: [String: ConfigValue?] = [:]
        for (name, value) in entries { values.updateValue(value, forKey: name) }
        for name in tombstones where entries[name] == nil { values.updateValue(nil, forKey: name) }
        return values
    }

    /// A display-safe view: it never contains `<d>.play`.
    public func devices(localID: String? = nil) -> [Device] {
        let ids = Set(entries.keys.compactMap { name -> String? in
            guard let id = Self.split(name)?.id, Self.isDirectoryDeviceID(id) else { return nil }
            return id
        })
        return ids.map { id in
            Device(id: id, name: string(id, "name"), kind: string(id, "kind"),
                   seen: date(id, "seen"), format: int(id, "format"),
                   pendingCount: strings(id, "pending")?.count ?? 0,
                   controlVersion: controlVersion(id),
                   played: date(id, "played"))
        }.sorted { lhs, rhs in
            if (lhs.id == localID) != (rhs.id == localID) { return lhs.id == localID }
            return (lhs.seen ?? .distantPast, lhs.id) > (rhs.seen ?? .distantPast, rhs.id)
        }
    }

    /// A valid household-play target. Invalid, wrongly typed, or non-TV keys fail closed.
    public func playTarget(for id: String) -> PlayTarget? {
        guard Pairing.isStampDeviceID(id), string(id, "kind") == "tv", let key = playKey(for: id) else { return nil }
        return PlayTarget(id: id, name: string(id, "name"), key: key,
                          controlVersion: controlVersion(id), played: date(id, "played"))
    }

    public var playTargets: [PlayTarget] {
        devices().compactMap { playTarget(for: $0.id) }.sorted {
            ($0.played ?? .distantPast, $0.id) > ($1.played ?? .distantPast, $1.id)
        }
    }

    /// The decoded household play key, for an owner that already knows which local TV entry it is reading.
    public func playKey(for id: String) -> Data? {
        guard let encoded = string(id, "play") else { return nil }
        return Pairing.playKey(encoded)
    }

    /// Apply values after the settings-row stamp merger has selected them. Known fields are type checked;
    /// unknown fields are retained for forward compatibility. Every well-formed null is applied.
    @discardableResult
    public mutating func apply(_ changes: [String: ConfigValue?], identity: LibraryDeviceIdentityResolution)
        -> ApplyResult {
        var rejected = Set<String>()
        var removedIDs = Set<String>()
        var changed = false

        for (name, value) in changes {
            guard let parts = Self.split(name) else {
                rejected.insert(name)
                continue
            }
            if identity.aliases.contains(parts.id) {
                let currentName = Self.name(identity.id, parts.field)
                changed = clear(name) || changed
                if let value {
                    guard Self.fits(field: parts.field, value) else {
                        rejected.insert(name)
                        continue
                    }
                    if entries[currentName] == nil { changed = set(currentName, value) || changed }
                }
                continue
            }
            guard Self.isDirectoryDeviceID(parts.id) else {
                rejected.insert(name)
                continue
            }
            guard let value else {
                removedIDs.insert(parts.id)
                changed = clear(name) || changed
                continue
            }
            guard Self.fits(field: parts.field, value) else {
                rejected.insert(name)
                continue
            }
            changed = set(name, value) || changed
        }
        return ApplyResult(changed: changed, rejected: rejected, removedDeviceIDs: removedIDs)
    }

    /// Collapse rows written under earlier ids into the current row. A current value always wins, and every old
    /// name becomes a tombstone so another holder cannot keep presenting this installation twice.
    @discardableResult
    public mutating func migrateAliases(_ identity: LibraryDeviceIdentityResolution) -> Bool {
        var changed = false
        for alias in identity.aliases {
            for oldName in Array(entries.keys) {
                guard let parts = Self.split(oldName), parts.id == alias else { continue }
                let currentName = Self.name(identity.id, parts.field)
                if entries[currentName] == nil, let value = entries[oldName] {
                    changed = set(currentName, value) || changed
                }
                changed = clear(oldName) || changed
            }
        }
        return changed
    }

    /// Remove every present field plus the canonical fields older caches may still hold.
    @discardableResult
    public mutating func remove(_ id: String) -> Bool {
        guard Self.isDirectoryDeviceID(id) else { return false }
        let required = ["name", "kind", "seen", "pending", "format", "play", "control", "played"]
        let names = Set(entries.keys.filter { Self.split($0)?.id == id }
            + required.map { Self.name(id, $0) })
        var changed = false
        for name in names { changed = clear(name) || changed }
        return changed
    }

    /// Set a local device field. This shares the same validation as remote input.
    @discardableResult
    public mutating func set(_ field: String, for id: String, to value: ConfigValue) -> Bool {
        guard Pairing.isStampDeviceID(id), !field.isEmpty, Self.fits(field: field, value) else { return false }
        return set(Self.name(id, field), value)
    }

    /// Clear a local device field and retain its tombstone.
    @discardableResult
    public mutating func clear(_ field: String, for id: String) -> Bool {
        guard Pairing.isStampDeviceID(id), !field.isEmpty else { return false }
        return clear(Self.name(id, field))
    }

    public func value(_ field: String, for id: String) -> ConfigValue? {
        entries[Self.name(id, field)]
    }

    private func string(_ id: String, _ field: String) -> String? {
        guard case .string(let value)? = value(field, for: id) else { return nil }
        return value
    }

    private func int(_ id: String, _ field: String) -> Int? {
        guard case .int(let value)? = value(field, for: id) else { return nil }
        return value
    }

    private func strings(_ id: String, _ field: String) -> [String]? {
        guard case .stringArray(let value)? = value(field, for: id) else { return nil }
        return value
    }

    private func controlVersion(_ id: String) -> Int? {
        int(id, "control").flatMap { $0 >= 1 ? $0 : nil }
    }

    private func date(_ id: String, _ field: String) -> Date? {
        int(id, field).map { Date(timeIntervalSince1970: Double($0) / 1_000) }
    }

    private mutating func set(_ name: String, _ value: ConfigValue) -> Bool {
        guard entries[name] != value || tombstones.contains(name) else { return false }
        entries[name] = value
        tombstones.remove(name)
        return true
    }

    private mutating func clear(_ name: String) -> Bool {
        let hadEntry = entries.removeValue(forKey: name) != nil
        let inserted = tombstones.insert(name).inserted
        return hadEntry || inserted
    }

    /// Whether a value has the type its field needs. Unknown fields accept any ConfigValue so a newer client does
    /// not lose them. The retired v2→v3 readiness fields remain known until every cached row has aged out.
    public static func fits(field: String, _ value: ConfigValue) -> Bool {
        switch (field, value) {
        case ("name", .string), ("kind", .string), ("seen", .int), ("pending", .stringArray),
             ("format", .int), ("facade", .stringArray), ("delivers", .stringArray),
             ("play", .string), ("played", .int): return true
        case ("control", .int(let version)) where version >= 1: return true
        case (let field, .int) where field.hasPrefix("waiting:"): return true
        case (let field, .string) where field.hasPrefix("connectedAt:") || field.hasPrefix("handoff:"): return true
        case ("name", _), ("kind", _), ("seen", _), ("pending", _), ("format", _),
             ("facade", _), ("delivers", _), ("play", _), ("control", _), ("played", _): return false
        case (let field, _) where field.hasPrefix("waiting:") || field.hasPrefix("connectedAt:")
            || field.hasPrefix("handoff:"): return false
        default: return true
        }
    }

    private static func name(_ id: String, _ field: String) -> String { "\(id).\(field)" }

    /// Older Web/TV clients used a shorter alphanumeric installation id. It is safe to retain those ids for the
    /// display directory and removal tombstones, while `playTarget(for:)` continues to require a modern 16-hex
    /// stamp before it will expose or use a playback capability.
    private static func isDirectoryDeviceID(_ value: String) -> Bool {
        guard (1...128).contains(value.utf8.count) else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
        }
    }

    /// `<d>.<field>`, split at the first dot; nil when either component is empty.
    public static func split(_ name: String) -> (id: String, field: String)? {
        guard let dot = name.firstIndex(of: "."), dot != name.startIndex,
              name.index(after: dot) != name.endIndex else { return nil }
        return (String(name[..<dot]), String(name[name.index(after: dot)...]))
    }
}
