import Foundation
import Observation

/// Profile-scoped `UserDefaults` persistence for `addon-state-v1` (mirrors `FollowDefaults`).
///
/// Valid remote JSON strings are stored and echoed back verbatim so `LibraryLog.applySettings`
/// never mistakes formatting/key-order differences from Den Web for a local overwrite.
public enum AddonContentStateDefaults {
    public static let storageKey = "den.addonState.v1"

    public static func load(from defaults: UserDefaults) -> AddonContentState {
        let values = rawEntries(from: defaults).mapValues { ConfigValue.string($0) as ConfigValue? }
        return AddonContentState.decode(from: values)
    }

    public static func save(_ state: AddonContentState, to defaults: UserDefaults) {
        var raw: [String: String] = [:]
        for (key, value) in state.settingsEntries() {
            if case .string(let text)? = value { raw[key] = text }
        }
        defaults.set(raw, forKey: storageKey)
    }

    public static func updateEntry(key: String, value: ConfigValue?, in defaults: UserDefaults) {
        var raw = rawEntries(from: defaults)
        if case .string(let text)? = value, isValidEntry(key: key, text: text) {
            raw[key] = text
        } else {
            raw.removeValue(forKey: key)
        }
        defaults.set(raw, forKey: storageKey)
    }

    public static func settings(_ defaults: UserDefaults) -> [String: [String: ConfigValue?]] {
        let entries = rawEntries(from: defaults).compactMapValues { text -> ConfigValue? in
            ConfigValue.string(text)
        }
        let validated = entries.filter { key, value in
            guard case .string(let text) = value else { return false }
            return isValidEntry(key: key, text: text)
        }
        return [AddonContentState.rowName: validated.mapValues { Optional($0) }]
    }

    public static func apply(_ changes: [String: [String: ConfigValue?]], to defaults: UserDefaults) {
        guard let row = changes[AddonContentState.rowName], !row.isEmpty else { return }
        var raw = rawEntries(from: defaults)
        for (key, value) in row {
            if case .string(let text)? = value {
                if isValidEntry(key: key, text: text) { raw[key] = text }
            } else {
                raw.removeValue(forKey: key)
            }
        }
        defaults.set(raw, forKey: storageKey)
    }

    private static func rawEntries(from defaults: UserDefaults) -> [String: String] {
        (defaults.dictionary(forKey: storageKey) as? [String: String]) ?? [:]
    }

    private static func isValidEntry(key: String, text: String) -> Bool {
        let decoded = AddonContentState.decode(from: [key: .string(text)])
        return decoded.saved[key] != nil || decoded.progress[key] != nil || decoded.receipts[key] != nil
    }
}

/// Observable per-profile store for namespaced addon saved items, progress, and playback receipts.
///
/// Visitor sessions pass `defaults: nil` and stay strictly in memory (never written or synced).
@MainActor
@Observable
public final class AddonContentStateStore {
    public private(set) var state: AddonContentState
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let onMutate: (@MainActor (String, ConfigValue?) -> Void)?
    /// Fired ONLY for locally originated save/remove actions (never synced `merge`/`adopt`/`reload`).
    @ObservationIgnored public var onLocalSavedChange: (@MainActor (AddonContentIdentity, Bool) -> Void)?

    public init(
        defaults: UserDefaults? = nil,
        initial: AddonContentState? = nil,
        onMutate: (@MainActor (String, ConfigValue?) -> Void)? = nil
    ) {
        self.defaults = defaults
        self.onMutate = onMutate
        if let initial {
            self.state = initial
        } else if let defaults {
            self.state = AddonContentStateDefaults.load(from: defaults)
        } else {
            self.state = AddonContentState()
        }
    }

    public func reload() {
        guard let defaults else { return }
        state = AddonContentStateDefaults.load(from: defaults)
    }

    public func adopt(_ synced: AddonContentState) {
        state = synced
        if let defaults { AddonContentStateDefaults.save(synced, to: defaults) }
    }

    /// Merges remote synced state with local state by newer `updatedAt` (and unions receipts) so
    /// offline or in-flight local changes are never overwritten. Returns locally newer entries to re-stage.
    @discardableResult
    public func merge(_ synced: AddonContentState) -> [(String, ConfigValue)] {
        if defaults != nil { reload() }
        var merged = state
        var pending: [(String, ConfigValue)] = []
        mergeSaved(synced.saved, into: &merged, pending: &pending)
        mergeProgress(synced.progress, into: &merged, pending: &pending)
        mergeReceipts(synced.receipts, into: &merged, pending: &pending)
        state = merged
        return pending
    }

    private func mergeSaved(
        _ remote: [String: AddonSavedEntry], into merged: inout AddonContentState,
        pending: inout [(String, ConfigValue)]
    ) {
        for (key, entry) in remote where (merged.saved[key]?.updatedAt ?? Int64.min) <= entry.updatedAt {
            merged.saved[key] = entry
            if let defaults, let encoded = AddonContentState.encodeSaved(entry) {
                AddonContentStateDefaults.updateEntry(key: key, value: encoded, in: defaults)
            }
        }
        for (key, entry) in merged.saved where remote[key].map({ entry.updatedAt > $0.updatedAt }) ?? true {
            if let encoded = AddonContentState.encodeSaved(entry) { pending.append((key, encoded)) }
        }
    }

    private func mergeProgress(
        _ remote: [String: AddonProgressEntry], into merged: inout AddonContentState,
        pending: inout [(String, ConfigValue)]
    ) {
        for (key, entry) in remote where (merged.progress[key]?.updatedAt ?? Int64.min) <= entry.updatedAt {
            merged.progress[key] = entry
            if let defaults, let encoded = AddonContentState.encodeProgress(entry) {
                AddonContentStateDefaults.updateEntry(key: key, value: encoded, in: defaults)
            }
        }
        for (key, entry) in merged.progress where remote[key].map({ entry.updatedAt > $0.updatedAt }) ?? true {
            if let encoded = AddonContentState.encodeProgress(entry) { pending.append((key, encoded)) }
        }
    }

    private func mergeReceipts(
        _ remote: [String: AddonPlaybackReceipt], into merged: inout AddonContentState,
        pending: inout [(String, ConfigValue)]
    ) {
        for (key, entry) in remote where merged.receipts[key] == nil {
            merged.receipts[key] = entry
            if let defaults, let encoded = AddonContentState.encodeReceipt(entry) {
                AddonContentStateDefaults.updateEntry(key: key, value: encoded, in: defaults)
            }
        }
        for (key, entry) in merged.receipts where remote[key] == nil {
            if let encoded = AddonContentState.encodeReceipt(entry) { pending.append((key, encoded)) }
        }
    }

    public func isSaved(_ content: AddonContentIdentity) -> Bool {
        state.isSaved(content)
    }

    public func setSaved(_ content: AddonContentIdentity, saved: Bool, now: Date = Date()) {
        guard content.isAddonOwned else { return }
        if defaults != nil { reload() }
        let wasSaved = state.isSaved(content)
        state.setSaved(content, saved: saved, now: now)
        if let entry = state.saved[content.storageKey],
           let encoded = AddonContentState.encodeSaved(entry) {
            if let defaults {
                AddonContentStateDefaults.updateEntry(key: content.storageKey, value: encoded, in: defaults)
            }
            onMutate?(content.storageKey, encoded)
        }
        if wasSaved != saved {
            onLocalSavedChange?(content, saved)
        }
    }

    public func progress(for video: AddonVideoIdentity) -> AddonProgressEntry? {
        state.progress(for: video)
    }

    @discardableResult
    public func setProgress(
        _ video: AddonVideoIdentity, fraction: Double, seconds: Double,
        now: Date = Date(), notify: Bool = true
    ) -> (String, ConfigValue)? {
        guard video.isValid, video.content.isAddonOwned else { return nil }
        if defaults != nil { reload() }
        state.setProgress(video, fraction: fraction, seconds: seconds, now: now)
        guard let entry = state.progress[video.storageKey],
              let encoded = AddonContentState.encodeProgress(entry) else { return nil }
        if let defaults {
            AddonContentStateDefaults.updateEntry(key: video.storageKey, value: encoded, in: defaults)
        }
        if notify { onMutate?(video.storageKey, encoded) }
        return (video.storageKey, encoded)
    }

    @discardableResult
    public func recordReceipt(_ receipt: AddonPlaybackReceipt, notify: Bool = true) -> [(String, ConfigValue)] {
        guard receipt.video.isValid, receipt.video.content.isAddonOwned, !receipt.id.isEmpty else { return [] }
        if defaults != nil { reload() }
        state.recordReceipt(receipt)
        var written: [(String, ConfigValue)] = []
        if let encodedReceipt = AddonContentState.encodeReceipt(receipt) {
            if let defaults {
                AddonContentStateDefaults.updateEntry(key: receipt.storageKey, value: encodedReceipt, in: defaults)
            }
            if notify { onMutate?(receipt.storageKey, encodedReceipt) }
            written.append((receipt.storageKey, encodedReceipt))
        }
        if let entry = state.progress[receipt.video.storageKey],
           let encodedProgress = AddonContentState.encodeProgress(entry) {
            if let defaults {
                AddonContentStateDefaults.updateEntry(
                    key: receipt.video.storageKey, value: encodedProgress, in: defaults
                )
            }
            if notify { onMutate?(receipt.video.storageKey, encodedProgress) }
            written.append((receipt.video.storageKey, encodedProgress))
        }
        return written
    }

    public func receipts(for video: AddonVideoIdentity) -> [AddonPlaybackReceipt] {
        state.receipts.values
            .filter { $0.video == video }
            .sorted { $0.endedAt < $1.endedAt }
    }
}
