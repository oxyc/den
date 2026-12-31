import DenKit
import DenLibraryClient
import Foundation

// Hands the record log this TV's settings (den-spec wire/library-v2.md §3 settings rows): the synced preferences
// in `UserDefaults` as `prefs`, the user's own API keys in the Keychain as `keys`, the addon list as `plugins`, and
// the media servers as `servers` (their tokens in `keys`). A change another device made is written back the way a
// `/sync` restore writes — whitelisted and type-checked — then republished.
// The bridge keeps the whitelist and its security-sensitive apply rules together.
struct SettingsLogBridge: SettingsSyncing {
    enum Scope: Sendable { case legacy, automaticHousehold, profile }

    /// `SettingsLogBridge` is copied into the log, so the one-way topology observation lives in shared locked
    /// storage. Once an authenticated directory is seen, an invalid later replacement must not revive legacy
    /// personal writers in the household library.
    private final class Topology: @unchecked Sendable {
        private let lock = NSLock()
        private var profileAware = false

        func observe(_ state: ProfileDirectoryState) {
            guard state != .absent else { return }
            lock.withLock { profileAware = true }
        }

        var isProfileAware: Bool { lock.withLock { profileAware } }
    }

    nonisolated(unsafe) let defaults: UserDefaults   // UserDefaults is thread-safe
    let secure: any SecureStore
    var scope: Scope = .legacy
    private let topology = Topology()
    /// The addon list, for `plugins`; nil leaves the group unmanaged.
    var addons: AddonStore?
    /// The media servers, for `servers` and the `jellyfin`/`plex` tokens; nil leaves them unmanaged.
    var servers: ServerStore?
    /// Proves a server from the log works before it replaces this TV's; throws when it doesn't. With none, no
    /// server from the log is adopted.
    var checkServer: (@Sendable (ConnectedServer) async throws -> Void)?
    /// The pinned dataset signing keys, for `trust`; nil leaves the group unmanaged.
    var trust: TrustedKeyStore?
    /// The devices that hold the library, for `devices`; nil leaves the group unmanaged.
    var devices: LibraryDevices?
    /// The time, for the wait between checks of a server held from another device.
    var clock: @Sendable () -> Date = { Date() }
    /// Republishes what changed; gets the names of the API keys that were set or cleared.
    let onApplied: @MainActor @Sendable (_ changedKeys: Set<String>) -> Void

    /// The user's keys the log carries (den-spec library-v2 §3): the metadata services', the SIMKL token and the
    /// parental PIN.
    static let apiKeys: [String: SecretKey] = [
        "tmdb": .tmdbAPIKey, "omdb": .omdbAPIKey, "doesthedogdie": .doesTheDogDieKey, "simkl": .simklAccessToken,
        "cfAccessId": .cfAccessClientID, "cfAccessSecret": .cfAccessClientSecret, "parentalPIN": .parentalPIN,
    ]

    /// Preferences whose string must be one of these; any other value is dropped both ways. The ceiling from the
    /// log goes through `applyCeiling`.
    static let allowedStrings: [String: Set<String>] = [ParentalControls.ceilingKey: ParentalControls.storedCeilings]

    /// profiles-v1 §6: every preference is profile-owned, so a profile-aware household carries none. The
    /// pre-service-id array and the maturity ceiling are migration input, not active writers after the split.
    static let householdPreferences: Set<String> = []
    static let profilePreferences = ProfilePreferenceSchema.keySet

    /// The UserDefaults keys `settings()` reads, in any scope: a write to one of them may change what it returns, a
    /// write to any other cannot. Not the ones `settings()` writes itself (the trust and device caches), which would
    /// only ask it again.
    @MainActor static let observedDefaultsKeys: Set<String> = Set(UserPreferences.syncedDefaultsTypes.keys)
        .union([ParentalControls.heldCeilingKey, legacyReportedKey, ServerStore.metaKey, TrustedKeyStore.pinsKey,
                LibraryDevices.nameKey, LibraryDevices.removedKey])
        .union(FollowDefaults.keys)
        .union([AddonContentStateDefaults.storageKey])

    /// The Keychain items `settings()` reads. A write to one through the app's secret store may change what it returns.
    static let observedSecrets: Set<SecretKey> = Set(apiKeys.values)
        .union([.jellyfinToken, .plexToken, .heldServers, .pendingParentalPIN, .profilesPINDeliveryPending])

    /// What the build before the parental limit, servers, signing keys and devices synced managed — the synced
    /// preferences, the metadata and tracker keys, and the plugins. A fixed record of that build, not derived from
    /// today's lists: everything managed now and not in here takes the value the log already holds on first sync.
    static let legacyManaged: Set<String> = Set(
        ["den.excludedGenreIDs", "den.excludedLanguages", "den.preferredSubtitleLanguage", "den.shownSubtitleLanguages",
         "den.maxSubtitlesPerLanguage", "den.preferredAudioLanguage", "den.autoSkipSegments", "den.autoplayTrailers",
         "den.hideAnime", "den.hideWatched", "den.minReleaseYear", "den.enabledRatingSources",
         "den.shownWarningCategories", "den.watchRegion", "den.myServiceIDs", "den.myServicePicks"].map { "prefs/\($0)" }
        + ["tmdb", "omdb", "doesthedogdie", "simkl", "cfAccessId", "cfAccessSecret"].map { "keys/\($0)" }
        + ["plugins/*"])

    var legacyManagedSettings: Set<String> {
        switch effectiveScope {
        case .legacy: Self.legacyManaged
        case .automaticHousehold:
            Set(Self.householdPreferences.map { "prefs/\($0)" })
                .union(["keys/*", "plugins/*", "servers/*", "trust/*", "devices/*"])
        case .profile: Set(Self.profilePreferences.map { "prefs/\($0)" })
        }
    }

    /// The limit and the PIN meet another device's value through `applyCeiling` and `applyPIN` — a stricter limit
    /// applies, a looser one or a PIN change waits for the PIN — even where this TV has its own. Left to the push,
    /// the TV's value would win on its newer stamp: a TV at R would loosen the web's PG-13.
    var logFirstSettings: Set<String> {
        switch effectiveScope {
        case .legacy: ["prefs/\(ParentalControls.ceilingKey)", "keys/parentalPIN"]
        case .automaticHousehold: ["keys/parentalPIN"]
        case .profile: []
        }
    }

    /// What a profile's library has been pulled to its head, it seeds its own undecided settings from.
    var seed: (@Sendable (_ held: Set<String>) async -> Void)?

    func pulled(reachedHead: Bool, held: [String: Set<String>]) async {
        guard reachedHead else { return }
        if scope == .profile, let seed { await seed(held["prefs"] ?? []) }
    }

    func observeProfileDirectory(_ state: ProfileDirectoryState) async {
        guard scope == .automaticHousehold else { return }
        topology.observe(state)
    }

    /// Where the addons this TV has reported (`SecretKey.reportedAddonURLs`) were kept before the Keychain; moved on
    /// first use.
    static let legacyReportedKey = "den.plugins.reported"
    /// A pull that removes more addons than this at once is refused: that's a bug or a bad write, not a person. This
    /// TV's list then goes out again on the next push.
    static let removalCap = 5

    func settings() async -> [String: [String: ConfigValue?]] {
        let types = await preferenceTypes()
        var prefs: [String: ConfigValue?] = [:]
        for (key, type) in types { prefs.updateValue(read(key, type), forKey: key) }
        // While another device's looser ceiling waits for the PIN, the TV publishes that one, not its own: its own
        // would undo the change everywhere, and leaving the key out would stop later changes reaching this TV.
        if effectiveScope == .legacy,
           let held = defaults.string(forKey: ParentalControls.heldCeilingKey),
           ParentalControls.isHeldCeiling(held) {
            prefs.updateValue(held == "none" ? nil : .string(held), forKey: ParentalControls.ceilingKey)
        }
        var groups = ["prefs": prefs]
        // follows-v1 and addon-state-v1: a profile's own rows, never a profile-aware household's.
        if effectiveScope != .automaticHousehold {
            groups.merge(FollowDefaults.settings(defaults, now: clock())) { $1 }
            groups.merge(AddonContentStateDefaults.settings(defaults)) { $1 }
        }
        guard effectiveScope != .profile else { return groups }
        groups["keys"] = keySettings()
        if let addons, let plugins = await plugins(addons) { groups["plugins"] = plugins }
        if let servers {
            let (group, tokens) = await serverSettings(servers)
            groups["servers"] = group
            groups["keys"]?.merge(tokens) { _, token in token }
        }
        if let trust { groups["trust"] = trustSettings(trust) }
        if let devices { groups["devices"] = await MainActor.run { devices.settings() } }
        return groups
    }

    /// The user's keys as the Keychain holds them, a cleared one as nil; one that couldn't be read is left out, since
    /// it would look cleared and clear it on every device.
    private func keySettings() -> [String: ConfigValue?] {
        var keys: [String: ConfigValue?] = [:]
        for (name, secret) in Self.apiKeys {
            if effectiveScope == .automaticHousehold, name == "simkl" { continue }
            if secret == .parentalPIN {
                if let pin = pinSetting() { keys.updateValue(pin, forKey: name) }
                continue
            }
            switch secure.read(secret) {
            case .value(let key): keys.updateValue(key.isEmpty ? nil : .string(key), forKey: name)
            case .missing: keys.updateValue(nil, forKey: name)
            case .failed: continue
            }
        }
        return keys
    }

    /// Each pinned key as base64; each URL reported before (`TrustedKeyStore.reported`, beside the pins) and no longer
    /// pinned as nil, so an unpin reaches the other devices.
    private func trustSettings(_ trust: TrustedKeyStore) -> [String: ConfigValue?] {
        let pins = trust.pins
        let before = trust.reported
        let reported = before.union(pins.keys)
        if reported != before { trust.reported = reported }
        var values: [String: ConfigValue?] = [:]
        for url in reported { values.updateValue(pins[url].map(ConfigValue.string), forKey: url) }
        return values
    }

    /// Pin or unpin as another device did. A key is pinned only through `TrustedKeyStore.pin`, so one that isn't a
    /// usable Ed25519 public key is ignored, as is a value of another type. Unpins are counted per write (their
    /// stamp): one write that unpins more than `removalCap` providers is refused, since quietly dropping every
    /// verification at once is what a bad write looks like, while separate cleanups made over time all apply.
    private func applyTrust(_ changes: [String: ConfigValue?], stamps: [String: WireStamp], to trust: TrustedKeyStore) {
        var unpinned: [String: [URL]] = [:]
        for (name, value) in changes {
            guard let url = URL(string: name) else {
                DenLog.shared.error(.library, "library log: a trust entry isn't a URL — ignored")
                continue
            }
            switch value {
            case .string(let key)?:
                if !trust.pin(key, for: url) {
                    DenLog.shared.error(.library, "library log: the signing key pinned for \(url.host ?? "a plugin") "
                                        + "isn't a usable Ed25519 public key — ignored")
                }
            case nil:
                let write = stamps[name].map { "\($0.t):\($0.d)" } ?? ""
                unpinned[write, default: []].append(url)
            default:
                DenLog.shared.error(.library, "library log: the trust entry for \(url.host ?? "a plugin") isn't a string — ignored")
            }
        }
        for urls in unpinned.values {
            guard urls.count <= Self.removalCap else {
                DenLog.shared.error(.library, "the library log unpinned \(urls.count) signing keys in one write — not following it")
                continue
            }
            urls.forEach(trust.unpin)
        }
    }
}

extension SettingsLogBridge {
    func apply(_ changes: [String: [String: ConfigValue?]]) async {
        await apply(changes, stamps: [:])
    }

    /// `stamps` is the write each change came in, by group and setting; a change without one counts as one write.
    func apply(_ changes: [String: [String: ConfigValue?]], stamps: [String: [String: WireStamp]]) async {
        _ = await applyChanges(changes, stamps: stamps)
    }

    func applyDurably(
        _ changes: [String: [String: ConfigValue?]], stamps: [String: [String: WireStamp]]
    ) async -> Bool {
        await applyChanges(changes, stamps: stamps)
    }

    // The entry and pre-Keychain cancellation fences deliberately bracket the awaited preference/addon/device work.
    // swiftlint:disable:next cyclomatic_complexity
    private func applyChanges(
        _ changes: [String: [String: ConfigValue?]], stamps: [String: [String: WireStamp]]
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        let types = await preferenceTypes()
        var changed = Set<String>()
        let preferenceChanges = normalizedPreferenceChanges(
            changes["prefs"] ?? [:], stamps: stamps["prefs"] ?? [:]
        )
        for (key, value) in preferenceChanges {
            if key == ParentalControls.ceilingKey {
                if let marker = applyCeiling(value) { changed.insert(marker) }
                continue
            }
            guard let type = types[key] else { continue }   // whitelist
            guard effectiveScope != .profile || ProfilePreferenceSchema.accepts(value, for: key) else {
                DenLog.shared.error(.library, "library log: \(key) has an invalid profile value — ignored")
                continue
            }
            write(value, as: type, for: key)
        }
        if effectiveScope != .automaticHousehold {
            FollowDefaults.apply(changes, to: defaults, now: clock())
            AddonContentStateDefaults.apply(changes, to: defaults)
        }
        guard effectiveScope != .profile else {
            await onApplied([])
            return true
        }
        if let addons, let plugins = changes["plugins"] { await applyPlugins(plugins, to: addons) }
        if let trust, let pins = changes["trust"] { applyTrust(pins, stamps: stamps["trust"] ?? [:], to: trust) }
        if let devices, let entries = changes["devices"] { await MainActor.run { devices.apply(entries) } }
        guard !Task.isCancelled else { return false }
        let keys = applyKeys(changes["keys"] ?? [:])
        changed.formUnion(keys.changed)
        var durable = keys.durable
        if let servers {
            let applied = await applyServers(
                changes["servers"] ?? [:], tokens: changes["keys"] ?? [:], to: servers
            )
            changed.formUnion(applied.changed)
            durable = durable && applied.durable
            if !applied.durable { changed.insert(Self.credentialPersistenceFailure) }
        }
        await onApplied(changed)
        return durable
    }

    private func normalizedPreferenceChanges(
        _ changes: [String: ConfigValue?], stamps: [String: WireStamp]
    ) -> [String: ConfigValue?] {
        var changes = changes
        let preferred = SubtitlePreferenceContract.preferredLanguageKey
        let explicit = SubtitlePreferenceContract.explicitPreferenceKey
        let touchesPreferred = changes.keys.contains(preferred)
        let touchesExplicit = changes.keys.contains(explicit)
        guard touchesPreferred || touchesExplicit else { return changes }

        let preferredStamp = stamps[preferred]
        let explicitStamp = stamps[explicit]
        let stampsAreAtomic = (preferredStamp == nil && explicitStamp == nil)
            || (preferredStamp != nil && preferredStamp == explicitStamp)
        let allowsLegacyWrite = touchesPreferred && !touchesExplicit
        let hasCompletePair = touchesPreferred && touchesExplicit && stampsAreAtomic
        // A TV with no choice of its own has nothing a split write could tear, and refusing one would send its
        // Automatic back over the choice on every device. It takes what the members read as.
        let hasNoChoice = SubtitlePreferenceContract.keys.allSatisfy { defaults.object(forKey: $0) == nil }
        let subtitleInput = changes.filter { SubtitlePreferenceContract.keys.contains($0.key) }
        guard allowsLegacyWrite || hasCompletePair || hasNoChoice,
              let choice = try? SubtitlePreferenceContract.read(subtitleInput),
              let normalized = try? SubtitlePreferenceContract.changes(for: choice) else {
            // Never let a marker-only, false-marker, malformed, or split-write delta partially change the
            // stored choice. Unrelated preferences in the same settings batch may still apply.
            changes.removeValue(forKey: preferred)
            changes.removeValue(forKey: explicit)
            DenLog.shared.error(.library, "library log: subtitle preference pair is invalid — ignored")
            return changes
        }
        // A stale client wrote only the old language member. Preserve its Language/Off intent by materializing the
        // marker. Current clients must stamp and apply the complete pair together.
        for key in SubtitlePreferenceContract.keys {
            guard case .some(let value) = normalized[key] else { continue }
            changes.updateValue(value, forKey: key)
        }
        return changes
    }

    /// Each wanted addon — installed, or waiting for approval — as `true`; one this TV reported before and no
    /// longer wants as cleared, so its removal reaches the other devices. Unmanaged while the addon list or the
    /// reported one couldn't be read: the stale copy in hand would clear every addon missing from it.
    private func plugins(_ addons: AddonStore) async -> [String: ConfigValue?]? {
        guard let wantedURLs = await MainActor.run(body: { addons.isReadable ? addons.wanted : nil }),
              let before = reported() else { return nil }
        let wanted = Set(wantedURLs.map(\.absoluteString))
        let reported = before.union(wanted)
        if reported != before || defaults.object(forKey: Self.legacyReportedKey) != nil { save(reported: reported) }
        var values: [String: ConfigValue?] = [:]
        for url in reported { values.updateValue(wanted.contains(url) ? .bool(true) : nil, forKey: url) }
        return values
    }

    /// The addons reported so far; nil when they can't be read.
    private func reported() -> Set<String>? {
        switch secure.read(.reportedAddonURLs) {
        case .value(let json):
            do {
                return Set(try JSONDecoder().decode([String].self, from: Data(json.utf8)))
            } catch {
                DenLog.shared.error(.addon, "the reported addon list doesn't decode: \(error)")
                return nil
            }
        case .missing: return Set(defaults.stringArray(forKey: Self.legacyReportedKey) ?? [])
        case .failed: return nil
        }
    }

    private func save(reported: Set<String>) {
        do {
            let json = String(decoding: try JSONEncoder().encode(reported.sorted()), as: UTF8.self)
            guard secure.set(json, for: .reportedAddonURLs) else {
                DenLog.shared.error(.addon, "the reported addon list couldn't be written to the Keychain")
                return
            }
            defaults.removeObject(forKey: Self.legacyReportedKey)
        } catch {
            DenLog.shared.error(.addon, "the reported addon list couldn't be encoded: \(error)")
        }
    }

    /// What each key is called in a notice.
    private static let keyLabels: [String: String] = [
        "tmdb": "TMDB key", "omdb": "OMDb key", "doesthedogdie": "DoesTheDogDie key", "simkl": "SIMKL sign-in",
        "cfAccessId": "away-from-home token", "cfAccessSecret": "away-from-home token", "parentalPIN": "parental PIN",
        "jellyfin": "Jellyfin server", "plex": "Plex server",
    ]

    /// What to tell the viewer when another device changed their keys. Any holder of the library key can, so a
    /// swapped token — SIMKL pointed at another account — shouldn't pass unseen. nil when none changed.
    static func changeNotice(_ changedKeys: Set<String>) -> String? {
        let names = Set(changedKeys.compactMap { keyLabels[$0] }).sorted()
        guard !names.isEmpty else { return nil }
        return "Another of your devices changed your \(ListFormatter.localizedString(byJoining: names))."
    }

    /// An addon another device added waits for approval here, even one declined before — a newer add is a new ask.
    /// One it removed goes, unless the pull removes more than `removalCap` at once.
    private func applyPlugins(_ changes: [String: ConfigValue?], to addons: AddonStore) async {
        let added = changes.compactMap { url, value in value == .bool(true) ? URL(string: url) : nil }
        let removed = changes.compactMap { url, value in value == nil ? URL(string: url) : nil }
        await MainActor.run {
            for url in added { addons.offerFromLog(url) }
            guard removed.count <= Self.removalCap else {
                DenLog.shared.error(.addon, "the library log removed \(removed.count) plugins at once — not following it")
                return
            }
            for url in removed { addons.withdraw(url) }
        }
    }

    /// A cleared preference is removed; a value of the wrong type is dropped (`ProfilePreferenceStorage`, the form
    /// `UserPreferences` reads).
    private func write(_ value: ConfigValue?, as type: UserPreferences.SyncedType, for key: String) {
        if case .string(let v)? = value, !(Self.allowedStrings[key].map({ $0.contains(v) }) ?? true) {
            DenLog.shared.error(.library, "library log: \(key) = \(v) isn't a value Den knows — ignored")
            return
        }
        ProfilePreferenceStorage.write(value, as: type, for: key, in: defaults)
    }

    /// A stricter ceiling from the log (or one on a TV with no PIN) applies at once. A looser one, or no limit, is
    /// held until the PIN is entered on this TV; a later value equal to this TV's ceiling drops it. Returns the
    /// name to report when a change is held.
    private func applyCeiling(_ value: ConfigValue?) -> String? {
        let new: String?
        switch value {
        case nil: new = nil
        case .string(let ceiling)? where ParentalControls.storedCeilings.contains(ceiling): new = ceiling
        default:
            DenLog.shared.error(.library, "library log: \(ParentalControls.ceilingKey) isn't a limit Den knows — ignored")
            return nil
        }
        let current = defaults.string(forKey: ParentalControls.ceilingKey)
            .flatMap { ParentalControls.storedCeilings.contains($0) ? $0 : nil }
        guard new != current else {
            defaults.removeObject(forKey: ParentalControls.heldCeilingKey)
            return nil
        }
        // A PIN that can't be read counts as set: holding a looser limit is the safe side.
        let pinSet: Bool
        switch secure.read(.parentalPIN) {
        case .missing, .value(""): pinSet = false
        case .value, .failed: pinSet = true
        }
        guard pinSet, ParentalControls.strictness(new) > ParentalControls.strictness(current) else {
            if let new { defaults.set(new, forKey: ParentalControls.ceilingKey) } else { defaults.removeObject(forKey: ParentalControls.ceilingKey) }
            defaults.removeObject(forKey: ParentalControls.heldCeilingKey)
            return nil
        }
        defaults.set(new ?? "none", forKey: ParentalControls.heldCeilingKey)
        DenLog.shared.notice(.library, "library log: another device loosened the parental limit — waiting for the PIN")
        return Self.pendingCeilingChange
    }

    /// Reported in `onApplied` when another device's PIN change waits for this TV's PIN.
    static let pendingPINChange = "parentalPIN.pending"
    static let pendingPINNotice = "Another of your devices changed your parental PIN. Enter the current PIN in "
        + "Settings › Parental controls to accept it."
    /// Reported in `onApplied` when another device's looser limit waits for the PIN.
    static let pendingCeilingChange = "maturityCeiling.pending"
    static let pendingCeilingNotice = "Another of your devices loosened the parental limit. Enter the PIN in "
        + "Settings › Parental controls to accept it."
    private func read(_ key: String, _ type: UserPreferences.SyncedType) -> ConfigValue? {
        let value = ProfilePreferenceStorage.read(key, as: type, in: defaults)
        if case .string(let v)? = value, !(Self.allowedStrings[key].map({ $0.contains(v) }) ?? true) { return nil }
        return value
    }

    var effectiveScope: Scope {
        scope == .automaticHousehold && !topology.isProfileAware ? .legacy : scope
    }

    private func preferenceTypes() async -> [String: UserPreferences.SyncedType] {
        let all = await MainActor.run { UserPreferences.syncedDefaultsTypes }
        let keys: Set<String>
        switch effectiveScope {
        case .legacy: return all
        case .automaticHousehold: keys = Self.householdPreferences
        case .profile: keys = Self.profilePreferences
        }
        return all.filter { keys.contains($0.key) }
    }
}
