import Foundation

// MARK: - The assistant's settings rows (den-spec wire/assistant-v1.md §5) and this device's records of them (§6)

/// An applied request this device has recorded or read. `at` is the stamp it was recorded under, kept until the
/// row holds it: an entry read from the row has none.
struct LocalApplied: Codable, Equatable {
    var value: ConfigValue
    var at: WireStamp?
}

extension LibraryLog: AssistantRows, AssistantProjectionSource {
    static let assistantAppliedRow = "assistant-applied"
    static let assistantGrantsRow = "assistant-grants"
    static let assistantReadRow = "assistant-read"
    static let assistantPlayRow = "assistant-play"
    static let assistantRevokedPrefix = "assistant-revoked:"
    static let assistantAppliedPrefix = "assistant-applied:"

    /// The records the state table holds.
    static func assistantRecords(in stored: [String: Data]) -> (Set<String>, [String: LocalApplied]) {
        var revoked = Set<String>()
        var applied: [String: LocalApplied] = [:]
        for (key, value) in stored {
            if key.hasPrefix(assistantRevokedPrefix) {
                revoked.insert(String(key.dropFirst(assistantRevokedPrefix.count)))
            } else if key.hasPrefix(assistantAppliedPrefix) {
                if let record = try? JSONDecoder().decode(LocalApplied.self, from: value) {
                    applied[String(key.dropFirst(assistantAppliedPrefix.count))] = record
                } else {
                    DenLog.shared.error(.library, "assistant: an applied record doesn't decode — dropped")
                }
            }
        }
        return (revoked, applied)
    }

    /// The three rows as last read, with the device's records. Reading them adds to the records everything the rows
    /// show: a grant revoked, a request applied (§6). They are outside the settings bridge: no device applies them
    /// to its preferences or pushes them with them.
    public func assistantRows(now: Date) async -> AssistantRowSet {
        func row(_ name: String) -> SettingsRow? { known[rowKey("set:\(name)")]?.row.settings }
        let grants = row(Self.assistantGrantsRow)
        let applied = row(Self.assistantAppliedRow)
        await remember(revokedIn: grants, now: now)
        remember(appliedIn: applied)
        return AssistantRowSet(assistant: row("assistant"), grants: grants, applied: applied,
                               read: row(Self.assistantReadRow), play: row(Self.assistantPlayRow),
                               localRevoked: assistantRevoked, localApplied: assistantApplied.mapValues(\.value))
    }

    private func remember(revokedIn grants: SettingsRow?, now: Date) async {
        guard grants != nil else { return }
        do {
            let seen = try SyncCore.assistantGrants(grants, localRevoked: [], now: now).grants
                .filter { $0.state == .revoked }.map(\.grant)
            try keepRevoked(Set(seen).subtracting(assistantRevoked))
        } catch {
            DenLog.shared.error(.library, "assistant: the grants row couldn't be read for revocations: \(DenLog.errorClass(error))")
        }
    }

    private func keepRevoked(_ grants: Set<String>) throws {
        guard !grants.isEmpty else { return }
        try table.apply(put: grants.map { (key: Self.assistantRevokedPrefix + $0, value: Data("1".utf8)) })
        assistantRevoked.formUnion(grants)
        projectionRowsRevision += 1
    }

    private func remember(appliedIn row: SettingsRow?) {
        guard let row else { return }
        var added: [(key: String, value: Data)] = []
        for (id, stamped) in row.values where assistantApplied[id] == nil {
            guard let value = stamped.value, let data = try? JSONEncoder().encode(LocalApplied(value: value)) else { continue }
            assistantApplied[id] = LocalApplied(value: value)
            added.append((key: Self.assistantAppliedPrefix + id, value: data))
        }
        guard !added.isEmpty else { return }
        do { try table.apply(put: added) } catch {
            DenLog.shared.error(.library, "assistant: the applied records couldn't be kept: \(DenLog.errorClass(error))")
        }
    }

    public func recordApplied(setting: String, value: ConfigValue, now: Date) async -> Bool {
        let key = rowKey("set:\(Self.assistantAppliedRow)")
        var clock = HybridClock(device: device)
        clock.see(known[key]?.row.settings?.newestStamp ?? .zero)
        for record in assistantApplied.values { if let at = record.at { clock.see(at) } }
        do {
            let record = LocalApplied(value: value, at: try clock.issue(now: now))
            try table.apply(put: [(key: Self.assistantAppliedPrefix + setting, value: try JSONEncoder().encode(record))])
            assistantApplied[setting] = record
            return true
        } catch {
            DenLog.shared.error(.library, "assistant: the applied record couldn't be kept: \(DenLog.errorClass(error))")
            return false
        }
    }

    /// The applied entries this device recorded that the row does not hold yet, as a row to push.
    func unsentAssistantApplied() -> SettingsRow? {
        let held = known[rowKey("set:\(Self.assistantAppliedRow)")]?.row.settings?.values ?? [:]
        var values: [String: WireStamped<ConfigValue?>] = [:]
        for (id, record) in assistantApplied {
            guard let at = record.at, (held[id]?.at ?? .zero) < at else { continue }
            values[id] = WireStamped(record.value, at: at)
        }
        return values.isEmpty ? nil : SettingsRow(schema: 2, name: Self.assistantAppliedRow, values: values)
    }

    public func removeApplied(_ ids: [String], now: Date) async -> Bool {
        do {
            try table.apply(put: [], delete: ids.map { Self.assistantAppliedPrefix + $0 })
        } catch {
            DenLog.shared.error(.library, "assistant: the applied records couldn't be pruned: \(DenLog.errorClass(error))")
            return false
        }
        for id in ids { assistantApplied[id] = nil }
        let held = known[rowKey("set:\(Self.assistantAppliedRow)")]?.row.settings?.values ?? [:]
        guard ids.contains(where: { held[$0] != nil }) else { return true }
        return await writeRow(Self.assistantAppliedRow, now: now) { row, _ in
            for id in ids { row.values[id] = nil }
        }
    }

    public func flush() async {
        _ = await sync()
    }

    /// The library's documents as last read, decoded, with the rows a projection needs (§15). The log is read to its
    /// head first; nil when that read did not reach it, or the library is not on v4.
    public func projectionInput(now: Date) async -> AssistantProjectionInput? {
        guard await pullToHead(), wireMinimum >= LibraryDocument.format, switchFailure == nil else { return nil }
        let set = await assistantRows(now: now)
        let documents = known.values.compactMap { $0.row.document?.json }
        let prefs = known[rowKey("set:prefs")]?.row.settings
        return AssistantProjectionInput(documents: documents, head: head, read: set.read, grants: set.grants,
                                        prefs: prefs, localRevoked: set.localRevoked,
                                        revision: documentsRevision &+ projectionRowsRevision)
    }

    /// What the rows say about assistants, from this device's own copy: whether a connection that may change the library
    /// or one that may read it is live, whether the read row holds any record, and the revision of what a projection is
    /// built from. A library with no grants and no read records answers without a call into den-core.
    public func assistantActivity(now: Date) async -> AssistantActivity {
        func row(_ name: String) -> SettingsRow? { known[rowKey("set:\(name)")]?.row.settings }
        let (grants, read, play) = (row(Self.assistantGrantsRow), row(Self.assistantReadRow), row(Self.assistantPlayRow))
        func holds(_ row: SettingsRow?) -> Bool { row?.values.contains { $0.value.value != nil } == true }
        // Both only ever grow, so their sum moves whenever either does.
        var activity = AssistantActivity(revision: documentsRevision &+ projectionRowsRevision)
        activity.readRecords = holds(read)
        guard activity.readRecords || holds(grants) || holds(play) else { return activity }
        do {
            let listed: AssistantConnections
            let asked = ActivityListing.Asked(grants: grants, read: read, play: play, revoked: assistantRevoked)
            if let known = activityListing, known.asked == asked, known.holds(at: now) {
                listed = known.listed
            } else {
                listed = try SyncCore.assistantGrants(grants, read: read, play: play, localRevoked: assistantRevoked,
                                                      now: now)
                activityListing = ActivityListing(asked: asked, listed: listed)
            }
            activity.writes = listed.grants.contains { $0.state == .active }
            activity.reads = listed.reads.contains { $0.state == .active }
            activity.plays = listed.plays.contains { $0.state == .active }
        } catch {
            DenLog.shared.error(.library, "assistant: the rows couldn't be read for activity: \(DenLog.errorClass(error))")
        }
        return activity
    }

    /// `assistant_grants`' answer as `assistantActivity` last had it. Every drain and every publish pass asks for the
    /// activity — a few times a minute on a TV with an assistant connected — and the answer moves only when the rows
    /// or this device's revoked set change, or when a live record's `expiresAt` passes: den-core reads `now` for
    /// nothing else (`assistant.rs` `list`). Until one of those, the last answer is the answer.
    struct ActivityListing {
        struct Asked: Equatable {
            let grants: SettingsRow?
            let read: SettingsRow?
            let play: SettingsRow?
            let revoked: Set<String>
        }

        let asked: Asked
        let listed: AssistantConnections

        /// Whether no live record has reached its expiry by `now`. A live record without one is asked about each time.
        func holds(at now: Date) -> Bool {
            let live = listed.grants.filter { $0.state == .active }.map(\.expiresAt)
                + (listed.reads + listed.plays).filter { $0.state == .active }.map(\.expiresAt)
            let milliseconds = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
            return live.allSatisfy { expiry in expiry.map { milliseconds < $0 } ?? false }
        }
    }

    /// The connections for Settings — those that may change the library and those that may read it — each with its
    /// state.
    public func assistantConnections(now: Date) async -> AssistantConnections {
        let set = await assistantRows(now: now)
        do {
            return try SyncCore.assistantGrants(set.grants, read: set.read, play: set.play,
                                                localRevoked: set.localRevoked, now: now)
        } catch {
            DenLog.shared.error(.library, "assistant: the grants couldn't be listed: \(DenLog.errorClass(error))")
            return AssistantConnections()
        }
    }

    /// The grants for Settings, each with its state.
    public func assistantGrants(now: Date) async -> [AssistantGrant] {
        await assistantConnections(now: now).grants
    }

    /// Revoke a connection (§5, §15): in this device's record first, then in the grants row and the read row by
    /// compare-and-set, whichever hold it — a read-only connection has no grants row setting. False when a row could
    /// not be written; the device still refuses the connection.
    public func revokeAssistantGrant(_ grant: String, now: Date) async -> Bool {
        do {
            try keepRevoked([grant])
        } catch {
            DenLog.shared.error(.library, "assistant: the revocation couldn't be kept: \(DenLog.errorClass(error))")
            return false
        }
        var written = true
        for name in [Self.assistantGrantsRow, Self.assistantReadRow, Self.assistantPlayRow] {
            let landed = await writeRow(name, now: now) { row, stamp in
                guard let tagged = row.values[grant]?.value else { return }
                do {
                    row.values[grant] = WireStamped(try SyncCore.assistantRevoke(grant: grant, value: tagged, now: now),
                                                    at: stamp)
                } catch {
                    DenLog.shared.error(.library, "assistant: den-core wouldn't revoke the connection: \(DenLog.errorClass(error))")
                }
            }
            written = written && landed
        }
        return written
    }

    /// `change` applied to a row and written by compare-and-set on the seq it was read at. A conflict reads the log
    /// and tries again on the row another device wrote, a few rounds at most. A change that leaves the row as it was
    /// writes nothing.
    private func writeRow(_ name: String, now: Date, _ change: (inout SettingsRow, WireStamp) -> Void) async -> Bool {
        guard switchFailure == nil else { return false }
        let key = rowKey("set:\(name)")
        for _ in 0..<Self.rounds {
            guard let seen = known[key], var row = seen.row.settings else { return true }
            let before = row
            var clock = HybridClock(device: device)
            clock.see(row.newestStamp)
            do {
                change(&row, try clock.issue(now: now))
                if row == before { return true }
                if try await writeV3Exact(.settings(row), basedOn: seen.seq) { return true }
            } catch {
                if !(error is CancellationError) { DenLog.shared.error(.library, "assistant: \(name) wasn't written: \(DenLog.errorClass(error))") }
                return false
            }
            _ = await pull()
        }
        return false
    }
}
