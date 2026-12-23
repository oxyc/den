import Foundation

/// The current stamp identity and every older identity written by this installation.
///
/// Writers always use `id`. Readers use `localIDs` to avoid mistaking a pre-migration local
/// stamp for a remote edit (and consequently replaying it to a watch tracker).
public struct LibraryDeviceIdentityResolution: Sendable, Equatable {
    public let id: String
    public let aliases: Set<String>

    public init(id: String, aliases: Set<String> = []) {
        self.id = id
        self.aliases = aliases.subtracting([id])
    }

    public var localIDs: Set<String> { aliases.union([id]) }
}

/// The installation-owned identity seam injected into every library writer.
public typealias LibraryDeviceIdentityProvider = @MainActor () -> LibraryDeviceIdentityResolution

/// Persists and migrates the stable stamp identity shared by every library writer in one app installation.
public enum LibraryDeviceIdentity {
    public static let defaultsKey = "den.deviceID"
    public static let aliasesKey = "den.deviceIDAliases"
    private static let resolutionLock = NSLock()

    /// The valid current identity already held by this defaults domain.
    public static func existing(in defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: defaultsKey).flatMap { Pairing.isStampDeviceID($0) ? $0 : nil }
    }

    /// Return the installation identity, creating a valid 16-character stamp id when needed.
    public static func resolve(in defaults: UserDefaults = .standard) -> String {
        resolution(in: defaults).id
    }

    /// Resolve the current identity and retain a malformed legacy value as a local alias.
    ///
    /// Released builds accepted any non-empty `den.deviceID`, and one episode path generated UUIDs.
    /// Replacing such a value without the alias makes its old rows look remote to `TrackerIntent`.
    public static func resolution(in defaults: UserDefaults = .standard) -> LibraryDeviceIdentityResolution {
        resolutionLock.lock()
        defer { resolutionLock.unlock() }
        var aliases = storedAliases(in: defaults)
        let held = defaults.string(forKey: defaultsKey)
        if let held, Pairing.isStampDeviceID(held) {
            return LibraryDeviceIdentityResolution(id: held, aliases: aliases)
        }
        if let held, isPlausibleLegacyID(held) { aliases.insert(held) }
        let id = randomID()
        defaults.set(id, forKey: defaultsKey)
        persist(aliases: aliases, in: defaults)
        return LibraryDeviceIdentityResolution(id: id, aliases: aliases)
    }

    /// Move a profile-scoped legacy identity into the installation's alias registry.
    ///
    /// Persistent profiles used to mint a UUID in their own defaults suite. Once registered, every
    /// component writes with the installation id while tracker freshness still recognises old stamps as local.
    @discardableResult
    public static func absorbLegacyIdentity(from legacyDefaults: UserDefaults,
                                            into installationDefaults: UserDefaults = .standard)
        -> LibraryDeviceIdentityResolution {
        resolutionLock.lock()
        defer { resolutionLock.unlock() }
        var aliases = storedAliases(in: installationDefaults)
        let current: String
        if let held = installationDefaults.string(forKey: defaultsKey), Pairing.isStampDeviceID(held) {
            current = held
        } else {
            if let held = installationDefaults.string(forKey: defaultsKey), isPlausibleLegacyID(held) {
                aliases.insert(held)
            }
            current = randomID()
            installationDefaults.set(current, forKey: defaultsKey)
        }
        if legacyDefaults !== installationDefaults,
           let legacy = legacyDefaults.string(forKey: defaultsKey),
           legacy != current, isPlausibleLegacyID(legacy) {
            aliases.insert(legacy)
            legacyDefaults.removeObject(forKey: defaultsKey)
        }
        persist(aliases: aliases, in: installationDefaults)
        return LibraryDeviceIdentityResolution(id: current, aliases: aliases)
    }

    private static func storedAliases(in defaults: UserDefaults) -> Set<String> {
        Set(defaults.stringArray(forKey: aliasesKey) ?? []).filter(isPlausibleLegacyID)
    }

    private static func persist(aliases: Set<String>, in defaults: UserDefaults) {
        let sorted = aliases.sorted()
        if sorted.isEmpty {
            defaults.removeObject(forKey: aliasesKey)
        } else {
            defaults.set(sorted, forKey: aliasesKey)
        }
    }

    /// Old writers accepted arbitrary non-empty ids. Bound the stored alias to the wire's own small-id scale.
    private static func isPlausibleLegacyID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && !value.contains(".")
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func randomID() -> String {
        (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
}
