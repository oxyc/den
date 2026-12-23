import DenKit
import Foundation
import Synchronization

// The closed preference schema, validation, rollback receipts, and authorization state intentionally stay together.
/// The display-safe profile preference projection exposed by paired Apple clients.
///
/// Absence means the active activity library has not completed a fresh authenticated read to its head. The
/// defaults here are presentation semantics only; they are never staged into `set:prefs` before authorization.
public struct PairedPlaybackPreferences: Sendable, Equatable {
    public let interfaceLanguage: InterfaceLanguage
    public let autoSkipSegments: Bool
    public let autoplayTrailers: Bool
    public let preferredAudioLanguage: String?
    public let subtitlePreference: SubtitlePreferenceChoice
    public let shownSubtitleLanguages: [String]
    public let maxSubtitlesPerLanguage: Int
    public let excludedGenreIDs: [Int]
    public let excludedLanguages: [String]
    public let hideAnime: Bool
    public let hideWatched: Bool
    public let minimumReleaseYear: Int?
    public let enabledRatingSources: [RatingSource]
    public let shownWarningCategories: [String]
    public let watchRegion: String?
    public let servicePicks: [ServicePick]
    /// The legacy household ceiling. Profile households enforce the directory policy exposed by
    /// `PairedProfileChoice.policy` instead and must not weaken it through this row.
    public let maturityCeiling: String?
    /// Stable, non-secret identity for discovery presentation caches. It is built once when the authenticated
    /// preference snapshot is published instead of sorting and joining the same arrays during every SwiftUI pass.
    public let discoveryPolicyFragment: String
    /// What the profile follows, key → since (den-spec follows-v1), and its read and dismissed updates.
    public let follows: [String: Int64]
    public let updateMarks: [String: UpdateMark]

    public init(interfaceLanguage: InterfaceLanguage = .english, autoSkipSegments: Bool = false,
                autoplayTrailers: Bool = true,
                preferredAudioLanguage: String? = nil,
                subtitlePreference: SubtitlePreferenceChoice = .automatic,
                shownSubtitleLanguages: [String] = [], maxSubtitlesPerLanguage: Int = 3,
                excludedGenreIDs: [Int] = [], excludedLanguages: [String] = [],
                hideAnime: Bool = false, hideWatched: Bool = false, minimumReleaseYear: Int? = nil,
                enabledRatingSources: [RatingSource] = RatingSource.byPriority,
                shownWarningCategories: [String] = [], watchRegion: String? = nil,
                servicePicks: [ServicePick] = [], maturityCeiling: String? = nil,
                follows: [String: Int64] = [:], updateMarks: [String: UpdateMark] = [:]) {
        self.follows = follows
        self.updateMarks = updateMarks
        self.interfaceLanguage = interfaceLanguage
        self.autoSkipSegments = autoSkipSegments
        self.autoplayTrailers = autoplayTrailers
        self.preferredAudioLanguage = preferredAudioLanguage
        self.subtitlePreference = subtitlePreference
        self.shownSubtitleLanguages = shownSubtitleLanguages
        self.maxSubtitlesPerLanguage = maxSubtitlesPerLanguage
        self.excludedGenreIDs = excludedGenreIDs
        self.excludedLanguages = excludedLanguages
        self.hideAnime = hideAnime
        self.hideWatched = hideWatched
        self.minimumReleaseYear = minimumReleaseYear
        self.enabledRatingSources = enabledRatingSources
        self.shownWarningCategories = shownWarningCategories
        self.watchRegion = watchRegion
        self.servicePicks = servicePicks
        self.maturityCeiling = maturityCeiling
        let services = servicePicks
            .map { "\($0.country.uppercased()):\($0.serviceID)" }.sorted().joined(separator: ",")
        discoveryPolicyFragment = [
            "region=\((watchRegion ?? Locale.current.region?.identifier ?? "US").uppercased())",
            "services=\(services)",
            "genres=\(excludedGenreIDs.sorted().map(String.init).joined(separator: ","))",
            "languages=\(excludedLanguages.sorted().joined(separator: ","))",
            "anime=\(hideAnime)", "watched=\(hideWatched)",
            "year=\(minimumReleaseYear.map(String.init) ?? "-")",
        ].joined(separator: "&")
    }
}

/// Profile-library `set:prefs` bridge for mobile Settings.
///
/// The complete row remains in `LibraryLog`, which preserves unknown members and their stamps. This actor manages
/// only the fixed non-secret preference whitelist and returns no settings until the runtime freshly reads the encrypted
/// log to its head. Restoring a sealed local cursor is useful for the following reached-head pass, but is not itself
/// authorization and can never cause an offline first-sync push.
actor PairedPlaybackSettings: SettingsSyncing {
    enum Scope: Sendable { case legacy, profile }

    struct TrackerEditReceipt: Sendable {
        fileprivate let token: String?
        fileprivate let locallyEdited: Bool
        fileprivate let revision: UInt64
    }
    private struct TrackerState: Sendable {
        var active = true
        var authorized = false
        var token: String?
        var locallyEdited = false
        var revision: UInt64 = 0
    }

    private typealias Key = PairedPreferenceKey
    private typealias Change = PairedPlaybackPreferences.Change

    private struct State: Sendable {
        var active = true
        var authorized = false
        var malformed = false
        var values: [String: ConfigValue?] = [:]
        var present = Set<String>()
        var locallyEdited = Set<String>()
        var revisions: [String: UInt64] = [:]
        /// follows-v1's two open groups, `follows` and `updates`, as the log last had them plus this device's edits.
        var groups: [String: [String: ConfigValue?]] = [:]
        /// "group/key" edited here and not yet seen back in the log.
        var groupEdits = Set<String>()
    }

    private static let followGroups = [Follows.followsRow, Follows.updatesRow, AddonContentState.rowName]

    struct EditReceipt: Sendable {
        fileprivate let before: [String: ConfigValue?]
        fileprivate let wasPresent: Set<String>
        fileprivate let wasLocallyEdited: Set<String>
        fileprivate let revisions: [String: UInt64]
    }

    private nonisolated let state = Mutex(State())
    private nonisolated let trackerState = Mutex(TrackerState())
    private let scope: Scope

    init(scope: Scope = .legacy) {
        self.scope = scope
    }

    /// This profile's own watch region as last read or edited, nil until one is known. Readable from any task, so a
    /// profile's atlas requests name its region from the moment its runtime exists, never the previous profile's.
    nonisolated var watchRegion: String? {
        state.withLock { state in
            guard state.active, state.present.contains(Key.watchRegion),
                  case .string(let value)?? = state.values[Key.watchRegion] else { return nil }
            return value
        }
    }

    private var managedKeys: [String] { scope == .profile ? Key.profile : Key.legacy }

    func settings() async -> [String: [String: ConfigValue?]] {
        var result: [String: [String: ConfigValue?]] = state.withLock { state in
            guard state.active, state.authorized, !state.malformed, !Task.isCancelled else { return [:] }
            var groups = ["prefs": state.values]
            for group in Self.followGroups { groups[group] = state.groups[group] ?? [:] }
            return groups
        }
        guard !result.isEmpty else { return [:] }
        let tracker: ConfigValue?? = trackerState.withLock { tracker in
            guard tracker.active, tracker.authorized, !Task.isCancelled else { return nil }
            return .some(tracker.token.map(ConfigValue.string))
        }
        if let tracker { result["keys"] = ["simkl": tracker] }
        return result
    }

    func apply(_ changes: [String: [String: ConfigValue?]]) async {
        state.withLock { state in
            guard state.active, !Task.isCancelled else { return }
            for group in Self.followGroups {
                for (key, value) in changes[group] ?? [:] {
                    state.groups[group, default: [:]].updateValue(value, forKey: key)
                    state.groupEdits.remove("\(group)/\(key)")
                }
            }
        }
        if let preferences = changes["prefs"] {
            state.withLock { state in
                guard state.active, !Task.isCancelled else { return }
                for key in managedKeys where preferences.keys.contains(key) {
                    let value = Self.value(in: preferences, for: key)
                    guard Self.isValid(value, for: key) else {
                        state.malformed = true
                        state.authorized = false
                        continue
                    }
                    state.values.updateValue(value, forKey: key)
                    state.present.insert(key)
                    state.locallyEdited.remove(key)
                    state.revisions[key, default: 0] &+= 1
                }
            }
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    func hydrateSettings(_ snapshot: [String: [String: ConfigValue?]]) async {
        let preferences = snapshot["prefs"] ?? [:]
        state.withLock { state in
            guard state.active, !Task.isCancelled else { return }
            Self.hydrateFollowGroups(&state, from: snapshot)
            state.malformed = false
            for key in managedKeys {
                let value = Self.value(in: preferences, for: key)
                guard Self.isValid(value, for: key) else {
                    state.malformed = true
                    continue
                }
                if state.locallyEdited.contains(key) {
                    // A locally staged value remains authoritative until an explicit log snapshot contains the
                    // same value. That equality is the acknowledgment that the write reached the shared row;
                    // only then may a later pass adopt changes made by web or another TV/mobile client.
                    guard preferences.keys.contains(key), Self.value(in: state.values, for: key) == value else {
                        continue
                    }
                    state.locallyEdited.remove(key)
                }
                state.values.updateValue(value, forKey: key)
                if preferences.keys.contains(key) {
                    state.present.insert(key)
                } else {
                    state.present.remove(key)
                }
                state.revisions[key, default: 0] &+= 1
            }
            if state.malformed { state.authorized = false }
        }
        let keys = snapshot["keys"] ?? [:]
        trackerState.withLock { tracker in
            guard tracker.active, !Task.isCancelled else { return }
            let value: String?
            if case .string(let token)? = Self.value(in: keys, for: "simkl"), !token.isEmpty {
                value = token
            } else {
                value = nil
            }
            if tracker.locallyEdited {
                guard keys.keys.contains("simkl"), tracker.token == value else { return }
                tracker.locallyEdited = false
            }
            tracker.token = value
            tracker.revision &+= 1
        }
    }

    /// follows-v1's groups from the log. An edit made here stays until the log shows it back, as a locally staged
    /// preference does.
    private nonisolated static func hydrateFollowGroups(_ state: inout State,
                                                        from snapshot: [String: [String: ConfigValue?]]) {
        for group in followGroups {
            var next = snapshot[group] ?? [:]
            for (key, value) in state.groups[group] ?? [:] where state.groupEdits.contains("\(group)/\(key)") {
                if case .some(let logged) = next[key], logged == value {
                    state.groupEdits.remove("\(group)/\(key)")
                } else {
                    next.updateValue(value, forKey: key)
                }
            }
            state.groups[group] = next
        }
    }

    func pulled(reachedHead: Bool, held: [String: Set<String>]) async {
        state.withLock { state in
            guard state.active, reachedHead, !state.malformed, !Task.isCancelled else { return }
            // Hydration immediately precedes this callback in LibraryLog. Ensure absent members are represented as
            // tombstones so this closed group manages exactly the fixed whitelist after authorization.
            for key in managedKeys where !state.values.keys.contains(key) {
                state.values.updateValue(nil, forKey: key)
            }
            let subtitleValues = state.values.filter { state.present.contains($0.key) }
            if !state.present.contains(SubtitlePreferenceContract.explicitPreferenceKey),
               let choice = try? SubtitlePreferenceContract.read(subtitleValues), choice != .automatic,
               let normalized = try? SubtitlePreferenceContract.changes(for: choice),
               let marker = normalized[SubtitlePreferenceContract.explicitPreferenceKey] {
                state.values.updateValue(marker, forKey: SubtitlePreferenceContract.explicitPreferenceKey)
                state.present.insert(SubtitlePreferenceContract.explicitPreferenceKey)
                state.locallyEdited.insert(SubtitlePreferenceContract.explicitPreferenceKey)
                state.revisions[SubtitlePreferenceContract.explicitPreferenceKey, default: 0] &+= 1
            }
            state.authorized = true
        }
        trackerState.withLock { tracker in
            guard tracker.active else { return }
            tracker.authorized = reachedHead
        }
    }

    /// Prior mobile builds managed no preferences. Reporting these as legacy-managed would let semantic defaults
    /// win over an existing remote value during the first writable sync.
    nonisolated var legacyManagedSettings: Set<String> { [] }

    /// Every network pass must earn write authority again. Values and local edits remain staged in memory, but an
    /// offline/partial pass sees `settings() == [:]` and therefore cannot publish them.
    nonisolated func requireFreshAuthorization() {
        state.withLock { $0.authorized = false }
        trackerState.withLock { $0.authorized = false }
    }

    nonisolated func trackerSnapshot() -> [PairedTrackerConnection]? {
        trackerState.withLock { tracker in
            guard tracker.active, tracker.authorized, !Task.isCancelled else { return nil }
            return tracker.token == nil ? [] : [PairedTrackerConnection(provider: .simkl)]
        }
    }

    nonisolated func editSimklToken(_ token: String?) -> TrackerEditReceipt? {
        trackerState.withLock { tracker in
            guard tracker.active, tracker.authorized, !Task.isCancelled else { return nil }
            let normalized = token?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard normalized == nil || normalized?.isEmpty == false, tracker.token != normalized else { return nil }
            tracker.revision &+= 1
            let receipt = TrackerEditReceipt(
                token: tracker.token, locallyEdited: tracker.locallyEdited, revision: tracker.revision
            )
            tracker.token = normalized
            tracker.locallyEdited = true
            return receipt
        }
    }

    nonisolated func rollbackTracker(_ receipt: TrackerEditReceipt) {
        trackerState.withLock { tracker in
            guard tracker.active, tracker.revision == receipt.revision else { return }
            tracker.token = receipt.token
            tracker.locallyEdited = receipt.locallyEdited
            tracker.revision &+= 1
        }
    }

    func snapshot() -> PairedPlaybackPreferences? {
        state.withLock { state in
            guard state.active, state.authorized, !state.malformed, !Task.isCancelled else { return nil }
            return try? PairedPlaybackPreferences(
                values: state.values.filter { state.present.contains($0.key) },
                groups: state.groups,
                includingMaturityCeiling: scope == .legacy
            )
        }
    }

    /// Follow or unfollow (den-spec follows-v1 §1). Following what is already followed keeps its baseline.
    func editFollow(_ key: String, _ follow: Bool, now: Date = Date()) -> Bool {
        editGroup(Follows.followsRow) { Change.follow(key, follow, in: $0, now: now) }
    }

    /// Mark updates read or dismissed (follows-v1 §1).
    func editMarks(_ ids: [String], _ mark: UpdateMark) -> Bool {
        editGroup(Follows.updatesRow) { Change.marks(ids, mark, in: $0) }
    }

    func groupValues(_ group: String) -> [String: ConfigValue?] {
        state.withLock { $0.active && $0.authorized && !$0.malformed ? ($0.groups[group] ?? [:]) : [:] }
    }

    func editGroup(_ group: String,
                   _ changes: ([String: ConfigValue?]) -> [String: ConfigValue?]) -> Bool {
        state.withLock { state in
            guard state.active, state.authorized, !state.malformed, !Task.isCancelled else { return false }
            let edited = changes(state.groups[group] ?? [:])
            guard !edited.isEmpty else { return false }
            for (key, value) in edited {
                state.groups[group, default: [:]].updateValue(value, forKey: key)
                state.groupEdits.insert("\(group)/\(key)")
            }
            return true
        }
    }

    // Each edit is the shared encoding (`PairedPlaybackPreferences.Change`); `edit` validates it against the schema.
    func editAutoSkipSegments(_ value: Bool) -> EditReceipt? { edit(Change.autoSkipSegments(value)) }

    func editInterfaceLanguage(_ value: InterfaceLanguage) -> EditReceipt? {
        guard let changes = try? Change.interfaceLanguage(value) else { return nil }
        return edit(changes)
    }

    func editAutoplayTrailers(_ value: Bool) -> EditReceipt? { edit(Change.autoplayTrailers(value)) }

    func editPreferredAudioLanguage(_ value: String?) -> EditReceipt? { edit(Change.preferredAudioLanguage(value)) }

    func editSubtitlePreference(_ value: SubtitlePreferenceChoice) -> EditReceipt? {
        guard let changes = try? Change.subtitlePreference(value) else { return nil }
        return edit(changes)
    }

    func editShownSubtitleLanguages(_ values: [String]) -> EditReceipt? { edit(Change.shownSubtitleLanguages(values)) }

    func editMaxSubtitlesPerLanguage(_ value: Int) -> EditReceipt? { edit(Change.maxSubtitlesPerLanguage(value)) }

    func editExcludedGenreIDs(_ values: [Int]) -> EditReceipt? { edit(Change.excludedGenreIDs(values)) }

    func editExcludedLanguages(_ values: [String]) -> EditReceipt? { edit(Change.excludedLanguages(values)) }

    func editHideAnime(_ value: Bool) -> EditReceipt? { edit(Change.hideAnime(value)) }
    func editHideWatched(_ value: Bool) -> EditReceipt? { edit(Change.hideWatched(value)) }

    func editMinimumReleaseYear(_ value: Int?) -> EditReceipt? { edit(Change.minimumReleaseYear(value)) }

    func editEnabledRatingSources(_ values: [RatingSource]) -> EditReceipt? {
        edit(Change.enabledRatingSources(values))
    }

    func editShownWarningCategories(_ values: [String]) -> EditReceipt? {
        edit(Change.shownWarningCategories(values))
    }

    func editWatchRegion(_ value: String?) -> EditReceipt? { edit(Change.watchRegion(value)) }

    func editServicePicks(_ values: [ServicePick]) -> EditReceipt? { edit(Change.servicePicks(values)) }

    /// Roll back a session edit that lost its generation/profile fence after the actor hop. A later local or remote
    /// mutation advances `revision` and wins instead of being undone by a stale caller.
    func rollback(_ receipt: EditReceipt) {
        state.withLock { state in
            guard state.active, receipt.revisions.allSatisfy({ key, revision in
                state.revisions[key, default: 0] == revision
            }) else { return }
            for (key, before) in receipt.before {
                state.values.updateValue(before, forKey: key)
                if receipt.wasPresent.contains(key) {
                    state.present.insert(key)
                } else {
                    state.present.remove(key)
                }
                if receipt.wasLocallyEdited.contains(key) {
                    state.locallyEdited.insert(key)
                } else {
                    state.locallyEdited.remove(key)
                }
                state.revisions[key, default: 0] &+= 1
            }
        }
    }

    /// Synchronous invalidation is used by profile replacement and app deactivation. A cancelled LibraryLog task
    /// may still reach this actor afterward, but every callback observes the same closed fence.
    nonisolated func deactivate() {
        state.withLock {
            $0.active = false
            $0.authorized = false
            $0.values.removeAll(keepingCapacity: false)
            $0.present.removeAll(keepingCapacity: false)
            $0.locallyEdited.removeAll(keepingCapacity: false)
            $0.groups.removeAll(keepingCapacity: false)
            $0.groupEdits.removeAll(keepingCapacity: false)
        }
        trackerState.withLock {
            $0.active = false
            $0.authorized = false
            $0.token = nil
            $0.locallyEdited = false
        }
    }

    private func edit(_ changes: [String: ConfigValue?]) -> EditReceipt? {
        state.withLock { state in
            guard state.active, state.authorized, !state.malformed, !Task.isCancelled else { return nil }
            guard !changes.isEmpty,
                  changes.allSatisfy({ managedKeys.contains($0.key) && Self.isValid($0.value, for: $0.key) })
            else { return nil }
            let before = Dictionary(uniqueKeysWithValues: changes.keys.map {
                ($0, Self.value(in: state.values, for: $0))
            })
            let wasPresent = state.present.intersection(changes.keys)
            guard changes.contains(where: { Self.value(in: state.values, for: $0.key) != $0.value }) else {
                return nil
            }
            let wasLocallyEdited = state.locallyEdited.intersection(changes.keys)
            for (key, value) in changes {
                state.values.updateValue(value, forKey: key)
                state.present.insert(key)
                state.locallyEdited.insert(key)
                state.revisions[key, default: 0] &+= 1
            }
            return EditReceipt(
                before: before, wasPresent: wasPresent, wasLocallyEdited: wasLocallyEdited,
                revisions: Dictionary(uniqueKeysWithValues: changes.keys.map {
                    ($0, state.revisions[$0, default: 0])
                })
            )
        }
    }

    // The fixed key/type whitelist is intentionally exhaustive and fails closed for every unknown member.
    private nonisolated static func isValid(_ value: ConfigValue?, for key: String) -> Bool {
        if key == Key.maturityCeiling {
            value == nil || string(value).map { ["pg13", "r"].contains($0) } == true
        } else {
            ProfilePreferenceSchema.accepts(value, for: key)
        }
    }

    private nonisolated static func string(_ value: ConfigValue?) -> String? {
        guard case .string(let value)? = value else { return nil }
        return value
    }

    private nonisolated static func value(in values: [String: ConfigValue?], for key: String) -> ConfigValue? {
        guard case .some(let value) = values[key] else { return nil }
        return value
    }
}
