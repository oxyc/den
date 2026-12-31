import Foundation

// MARK: - Settings rows: another device's changes, and settings a newer build starts managing

extension LibraryLog {
    /// Take a setting another device changed, unless this device changed it too since the last sync — then its
    /// own value goes out on the next push, stamped later.
    func applySettings(_ rows: [SettingsRow]) async throws -> Bool {
        guard let settings, !rows.isEmpty else { return false }
        let local = await settings.settings()
        var changes: [String: [String: ConfigValue?]] = [:]
        var stamps: [String: [String: WireStamp]] = [:]
        for row in rows {
            guard let managed = local[row.name] else { continue }
            let before = known[rowKey("set:\(row.name)")]?.row.settings
            for (key, remote) in row.values {
                // v3 intentionally clears set:keys.simkl. The credential remains local and is represented by
                // set:trackers, so applying that tombstone would disable the elected delivery device.
                if wireMinimum >= 3, row.name == "keys", key == "simkl" { continue }
                let current: ConfigValue?
                if let managedValue = managed[key] {
                    current = managedValue
                } else if Self.openGroups.contains(row.name) {
                    current = nil   // an entry this device has never had
                } else {
                    continue   // not a setting this device manages
                }
                let previous = before?.values[key]
                guard remote.at > (previous?.at ?? .zero), remote.value != current else { continue }
                guard current == previous.flatMap(\.value) else { continue }   // changed here since the last sync
                changes[row.name, default: [:]][key] = remote.value
                stamps[row.name, default: [:]][key] = remote.at
            }
            Self.completeSubtitleChoice(from: row, managed: managed, changes: &changes, stamps: &stamps)
        }
        guard !changes.isEmpty else { return false }
        logKeyChanges(changes["keys"], in: rows)
        try SettingsApplyError.require(await settings.applyDurably(changes, stamps: stamps))
        return true
    }

    /// The subtitle choice is two members that only mean something together (preferences-v1). Off and Automatic differ
    /// in the marker alone, so when only the marker changed, the language both sides already agree on goes with it.
    private static func completeSubtitleChoice(from row: SettingsRow, managed: [String: ConfigValue?],
                                               changes: inout [String: [String: ConfigValue?]],
                                               stamps: inout [String: [String: WireStamp]]) {
        let language = SubtitlePreferenceContract.preferredLanguageKey
        guard row.name == "prefs", let changed = changes[row.name]?.keys,
              changed.contains(SubtitlePreferenceContract.explicitPreferenceKey), !changed.contains(language),
              let remote = row.values[language], case .some(let current) = managed[language],
              remote.value == current else { return }
        changes[row.name]?.updateValue(remote.value, forKey: language)
        stamps[row.name]?[language] = remote.at
    }

    private enum SettingsApplyError: Error {
        case refused
        static func require(_ accepted: Bool) throws { if !accepted { throw Self.refused } }
    }

    /// A setting a newer build starts managing already has a value in the log, read before it was managed and so
    /// never applied; the first push would stamp this device's empty value over it. Once per change in what's
    /// managed, and before that push: each newly managed setting the log holds a value for and this device doesn't
    /// is applied through `settings.apply`, as another device's change would be.
    func adoptNewlyManagedSettings() async {
        guard let settings else { return }
        let local = await settings.settings()
        let managed = Self.managedNames(local)
        let before = managedSettings ?? settings.legacyManagedSettings
        let changes = logValues(for: managed.subtracting(before), missingFrom: local, logFirst: settings.logFirstSettings)
        if !changes.isEmpty {
            DenLog.shared.notice(.library, "library log: taking what the log holds for newly managed settings: "
                                 + changes.map { "\($0.key) (\($0.value.count))" }.sorted().joined(separator: ", "))
            await settings.apply(changes)
        }
        let record = before.union(managed)
        guard record != managedSettings else { return }
        do {
            try table.apply(put: [(key: Self.managedSettingsKey, value: try JSONEncoder().encode(record.sorted()))])
            managedSettings = record
        } catch {
            DenLog.shared.error(.library, "library log: the managed-settings record couldn't be saved: \(DenLog.errorClass(error))")
        }
    }

    /// The settings a device manages, as "group/key", or "group/*" for an open group.
    static func managedNames(_ local: [String: [String: ConfigValue?]]) -> Set<String> {
        var managed = Set<String>()
        for (name, values) in local {
            if openGroups.contains(name) {
                managed.insert("\(name)/*")
            } else {
                managed.formUnion(values.keys.map { "\(name)/\($0)" })
            }
        }
        return managed
    }

    /// What the log holds for the `added` settings where this device holds nothing — or, for a `logFirst` setting,
    /// holds something else. A value this device holds for any other setting is its own, and goes out on the push.
    private func logValues(for added: Set<String>, missingFrom local: [String: [String: ConfigValue?]],
                           logFirst: Set<String>) -> [String: [String: ConfigValue?]] {
        guard !added.isEmpty else { return [:] }
        var changes: [String: [String: ConfigValue?]] = [:]
        for seen in known.values {
            guard let row = seen.row.settings, let localGroup = local[row.name] else { continue }
            let open = Self.openGroups.contains(row.name)
            for (key, stamped) in row.values {
                let name = open ? "\(row.name)/*" : "\(row.name)/\(key)"
                guard let value = stamped.value, added.contains(name) else { continue }
                let held = localGroup[key].flatMap { $0 }
                guard held == nil || (logFirst.contains(name) && held != value) else { continue }
                changes[row.name, default: [:]][key] = value
            }
        }
        return changes
    }

    /// The managed-settings record in the state table; nil when there is none, or it doesn't decode (logged).
    static func managedSettings(in stored: [String: Data]) -> Set<String>? {
        guard let data = stored[managedSettingsKey] else { return nil }
        do {
            return Set(try JSONDecoder().decode([String].self, from: data))
        } catch {
            DenLog.shared.error(.library, "library log: the managed-settings record doesn't decode (\(DenLog.errorClass(error))) — using the build's baseline")
            return nil
        }
    }

    /// Any holder of the library key can change the user's keys; name the device that did, so a swapped token can be
    /// traced.
    private func logKeyChanges(_ changed: [String: ConfigValue?]?, in rows: [SettingsRow]) {
        guard let changed else { return }
        let writers = Set(rows.filter { $0.name == "keys" }.flatMap { row in changed.keys.compactMap { row.values[$0]?.at.d } })
        DenLog.shared.notice(.library, "library log: \(changed.keys.sorted().joined(separator: ", ")) changed by device "
                             + writers.sorted().joined(separator: ", "))
    }
}
