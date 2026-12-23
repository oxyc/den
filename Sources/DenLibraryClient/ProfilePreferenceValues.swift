import DenKit
import Foundation

/// The profile preference members both Apple clients read and write.
enum PairedPreferenceKey {
    static let interfaceLanguage = InterfaceLanguageContract.key
    static let autoSkip = "den.autoSkipSegments"
    static let autoplayTrailers = "den.autoplayTrailers"
    static let audioLanguage = "den.preferredAudioLanguage"
    static let shownSubtitleLanguages = "den.shownSubtitleLanguages"
    static let maxSubtitlesPerLanguage = "den.maxSubtitlesPerLanguage"
    static let excludedGenres = "den.excludedGenreIDs"
    static let excludedLanguages = "den.excludedLanguages"
    static let hideAnime = "den.hideAnime"
    static let hideWatched = "den.hideWatched"
    static let minimumYear = "den.minReleaseYear"
    static let ratingSources = "den.enabledRatingSources"
    static let warnings = "den.shownWarningCategories"
    static let watchRegion = "den.watchRegion"
    static let servicePicks = "den.myServicePicks"
    static let maturityCeiling = "den.maturityCeiling"
    static let profile = ProfilePreferenceSchema.keys
    static let legacy = profile + [maturityCeiling]
}

/// One settings group's members read by type; a member of another type, absent or cleared reads as nil.
private struct StoredMembers {
    let values: [String: ConfigValue?]

    init(_ values: [String: ConfigValue?]) { self.values = values }

    private func value(_ key: String) -> ConfigValue? {
        guard case .some(let value) = values[key] else { return nil }
        return value
    }

    func bool(_ key: String) -> Bool? {
        guard case .bool(let value)? = value(key) else { return nil }
        return value
    }

    func int(_ key: String) -> Int? {
        guard case .int(let value)? = value(key) else { return nil }
        return value
    }

    func string(_ key: String) -> String? {
        guard case .string(let value)? = value(key) else { return nil }
        return value
    }

    func strings(_ key: String) -> [String]? {
        guard case .stringArray(let value)? = value(key) else { return nil }
        return value
    }

    func ints(_ key: String) -> [Int]? {
        guard case .intArray(let value)? = value(key) else { return nil }
        return value
    }

    /// The `updates` group as marks: each member a read or dismissed event id.
    var marks: [String: UpdateMark] {
        var marks: [String: UpdateMark] = [:]
        for key in values.keys { if let mark = string(key).flatMap(UpdateMark.init(rawValue:)) { marks[key] = mark } }
        return marks
    }
}

extension PairedPlaybackPreferences {
    /// The one reading of a profile's stored members, with each member's default when it is absent or cleared.
    /// `values` holds only the members the store has (a cleared one as nil): the subtitle choice and the interface
    /// language read presence. `groups` are the profile's `follows` and `updates` settings groups (follows-v1 §1).
    /// Throws when the subtitle pair is not one den-core reads.
    public init(values: [String: ConfigValue?], groups: [String: [String: ConfigValue?]] = [:],
                includingMaturityCeiling: Bool = false) throws {
        typealias Key = PairedPreferenceKey
        let stored = StoredMembers(values)
        let subtitle = try SubtitlePreferenceContract.read(
            values.filter { SubtitlePreferenceContract.keys.contains($0.key) }
        )
        self.init(
            interfaceLanguage: (try? InterfaceLanguageContract.read(
                values.filter { $0.key == Key.interfaceLanguage }
            ).language) ?? .english,
            autoSkipSegments: stored.bool(Key.autoSkip) ?? false,
            autoplayTrailers: stored.bool(Key.autoplayTrailers) ?? true,
            preferredAudioLanguage: stored.string(Key.audioLanguage),
            subtitlePreference: subtitle,
            shownSubtitleLanguages: stored.strings(Key.shownSubtitleLanguages) ?? [],
            maxSubtitlesPerLanguage: stored.int(Key.maxSubtitlesPerLanguage) ?? 3,
            excludedGenreIDs: stored.ints(Key.excludedGenres) ?? [],
            excludedLanguages: stored.strings(Key.excludedLanguages) ?? [],
            hideAnime: stored.bool(Key.hideAnime) ?? false,
            hideWatched: stored.bool(Key.hideWatched) ?? false,
            minimumReleaseYear: stored.int(Key.minimumYear),
            enabledRatingSources: stored.strings(Key.ratingSources).map {
                $0.compactMap(RatingSource.init(rawValue:))
            } ?? RatingSource.byPriority,
            shownWarningCategories: stored.strings(Key.warnings) ?? [],
            watchRegion: stored.string(Key.watchRegion),
            servicePicks: ServicePick.parse(stored.strings(Key.servicePicks) ?? []),
            maturityCeiling: includingMaturityCeiling ? stored.string(Key.maturityCeiling) : nil,
            follows: Follows.active(groups[Follows.followsRow] ?? [:]),
            updateMarks: StoredMembers(groups[Follows.updatesRow] ?? [:]).marks
        )
    }

    /// The members one preference edit writes, in the canonical form every client stores: sets sorted and
    /// de-duplicated (so the synced value is order-stable), the region upper-cased. Validation is the store's.
    public enum Change {
        typealias Key = PairedPreferenceKey

        public static func interfaceLanguage(_ value: InterfaceLanguage) throws -> [String: ConfigValue?] {
            try InterfaceLanguageContract.changes(for: value)
        }

        public static func subtitlePreference(_ value: SubtitlePreferenceChoice) throws -> [String: ConfigValue?] {
            try SubtitlePreferenceContract.changes(for: value)
        }

        public static func autoSkipSegments(_ value: Bool) -> [String: ConfigValue?] { [Key.autoSkip: .bool(value)] }
        public static func autoplayTrailers(_ value: Bool) -> [String: ConfigValue?] {
            [Key.autoplayTrailers: .bool(value)]
        }
        public static func hideAnime(_ value: Bool) -> [String: ConfigValue?] { [Key.hideAnime: .bool(value)] }
        public static func hideWatched(_ value: Bool) -> [String: ConfigValue?] { [Key.hideWatched: .bool(value)] }

        public static func preferredAudioLanguage(_ value: String?) -> [String: ConfigValue?] {
            [Key.audioLanguage: value.map(ConfigValue.string)]
        }

        public static func shownSubtitleLanguages(_ values: some Sequence<String>) -> [String: ConfigValue?] {
            [Key.shownSubtitleLanguages: .stringArray(Array(Set(values)).sorted())]
        }

        public static func maxSubtitlesPerLanguage(_ value: Int) -> [String: ConfigValue?] {
            [Key.maxSubtitlesPerLanguage: .int(value)]
        }

        public static func excludedGenreIDs(_ values: some Sequence<Int>) -> [String: ConfigValue?] {
            [Key.excludedGenres: .intArray(Array(Set(values)).sorted())]
        }

        public static func excludedLanguages(_ values: some Sequence<String>) -> [String: ConfigValue?] {
            [Key.excludedLanguages: .stringArray(Array(Set(values)).sorted())]
        }

        public static func minimumReleaseYear(_ value: Int?) -> [String: ConfigValue?] {
            [Key.minimumYear: value.map(ConfigValue.int)]
        }

        public static func enabledRatingSources(_ values: some Sequence<RatingSource>) -> [String: ConfigValue?] {
            [Key.ratingSources: .stringArray(Array(Set(values.map(\.rawValue))).sorted())]
        }

        public static func shownWarningCategories(_ values: some Sequence<String>) -> [String: ConfigValue?] {
            [Key.warnings: .stringArray(Array(Set(values)).sorted())]
        }

        public static func watchRegion(_ value: String?) -> [String: ConfigValue?] {
            [Key.watchRegion: value.map { .string($0.uppercased()) }]
        }

        public static func servicePicks(_ values: some Collection<ServicePick>) -> [String: ConfigValue?] {
            [Key.servicePicks: .stringArray(ServicePick.encode(values))]
        }

        /// The `follows` group members a follow or unfollow writes, given the group now (`Follows.followEdit`).
        public static func follow(_ key: String, _ follow: Bool, in current: [String: ConfigValue?],
                                  now: Date) -> [String: ConfigValue?] {
            Follows.followEdit(key, follow, in: current, now: now)
        }

        /// The `updates` group members marking `ids` writes, given the group now (`Follows.markEdit`).
        public static func marks(_ ids: [String], _ mark: UpdateMark,
                                 in current: [String: ConfigValue?]) -> [String: ConfigValue?] {
            Follows.markEdit(ids, mark, in: current)
        }
    }
}

/// A profile's preferences kept in `UserDefaults`, one member per key, the way the Apple TV keeps each profile's.
/// A cleared member is an absent key. The Apple TV reads them through `preferences(in:)`, the same decoding the iPhone
/// applies to the synced row, and the settings log reads and writes them through `read`/`write`.
public enum ProfilePreferenceStorage {
    /// The property-list type of a stored member, so a synced value is never guessed from an `NSNumber`.
    public enum ValueType: Sendable { case bool, int, string, intArray, stringArray }

    /// Every profile preference (`ProfilePreferenceSchema.keys`) and how it is stored.
    public static let types: [String: ValueType] = [
        InterfaceLanguageContract.key: .string,
        "den.autoSkipSegments": .bool, "den.autoplayTrailers": .bool, "den.preferredAudioLanguage": .string,
        SubtitlePreferenceContract.preferredLanguageKey: .string,
        SubtitlePreferenceContract.explicitPreferenceKey: .bool,
        "den.shownSubtitleLanguages": .stringArray, "den.maxSubtitlesPerLanguage": .int,
        "den.excludedGenreIDs": .intArray, "den.excludedLanguages": .stringArray,
        "den.hideAnime": .bool, "den.hideWatched": .bool, "den.minReleaseYear": .int,
        "den.enabledRatingSources": .stringArray, "den.shownWarningCategories": .stringArray,
        "den.watchRegion": .string, "den.myServicePicks": .stringArray,
    ]

    /// The stored member, nil when the key is absent.
    public static func read(_ key: String, as type: ValueType, in defaults: UserDefaults) -> ConfigValue? {
        guard defaults.object(forKey: key) != nil else { return nil }
        switch type {
        case .bool: return .bool(defaults.bool(forKey: key))
        case .int: return .int(defaults.integer(forKey: key))
        case .string: return defaults.string(forKey: key).map(ConfigValue.string)
        case .intArray: return .intArray(defaults.array(forKey: key) as? [Int] ?? [])
        case .stringArray: return .stringArray(defaults.stringArray(forKey: key) ?? [])
        }
    }

    /// A cleared member removes the key; a value of the wrong type is dropped.
    public static func write(_ value: ConfigValue?, as type: ValueType, for key: String, in defaults: UserDefaults) {
        switch (type, value) {
        case (_, nil): defaults.removeObject(forKey: key)
        case (.bool, .bool(let value)?): defaults.set(value, forKey: key)
        case (.int, .int(let value)?): defaults.set(value, forKey: key)
        case (.string, .string(let value)?): defaults.set(value, forKey: key)
        case (.intArray, .intArray(let value)?): defaults.set(value, forKey: key)
        case (.stringArray, .stringArray(let value)?): defaults.set(value, forKey: key)
        default: break
        }
    }

    /// The members `defaults` holds, absent keys left out.
    public static func values(in defaults: UserDefaults) -> [String: ConfigValue?] {
        var values: [String: ConfigValue?] = [:]
        for (key, type) in types {
            guard let value = read(key, as: type, in: defaults) else { continue }
            values.updateValue(value, forKey: key)
        }
        return values
    }

    /// Write one edit (`PairedPlaybackPreferences.Change`). Members outside the profile schema are ignored.
    public static func apply(_ changes: [String: ConfigValue?], to defaults: UserDefaults) {
        for (key, value) in changes {
            guard let type = types[key] else { continue }
            write(value, as: type, for: key, in: defaults)
        }
    }

    /// The profile's preferences. A subtitle pair den-core can't read is logged and read as Automatic, so one bad
    /// member never takes the profile's other preferences with it.
    /// Follows and marks are the profile's `follows`/`updates` groups as `FollowDefaults` keeps them.
    public static func preferences(in defaults: UserDefaults, now: Date = Date()) -> PairedPlaybackPreferences {
        let values = values(in: defaults)
        let groups = FollowDefaults.settings(defaults, now: now)
        do {
            return try PairedPlaybackPreferences(values: values, groups: groups)
        } catch {
            DenLog.shared.error(.library, "stored subtitle preference doesn't read: \(DenLog.errorClass(error)) — "
                                + "using Automatic")
            let rest = values.filter { !SubtitlePreferenceContract.keys.contains($0.key) }
            return (try? PairedPlaybackPreferences(values: rest, groups: groups)) ?? PairedPlaybackPreferences()
        }
    }
}
