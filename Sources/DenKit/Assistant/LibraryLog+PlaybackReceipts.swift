import Foundation

extension LibraryLog: PlaybackReceiptRows {
    static let playbackReceiptAppliedRow = "playback-receipts-applied"
    static let playbackReceiptAppliedPrefix = "playback-receipt-applied:"

    static func playbackReceiptRecords(in stored: [String: Data]) -> [String: LocalApplied] {
        var applied: [String: LocalApplied] = [:]
        for (key, value) in stored where key.hasPrefix(playbackReceiptAppliedPrefix) {
            guard let record = try? JSONDecoder().decode(LocalApplied.self, from: value) else { continue }
            applied[String(key.dropFirst(playbackReceiptAppliedPrefix.count))] = record
        }
        return applied
    }

    public func playbackReceiptRows() async -> PlaybackReceiptRowSet {
        func row(_ name: String) -> SettingsRow? { known[rowKey("set:\(name)")]?.row.settings }
        let applied = row(Self.playbackReceiptAppliedRow)
        if let applied {
            var kept: [(key: String, value: Data)] = []
            for (id, stamped) in applied.values where playbackReceiptsApplied[id] == nil {
                guard let value = stamped.value,
                      let data = try? JSONEncoder().encode(LocalApplied(value: value)) else { continue }
                playbackReceiptsApplied[id] = LocalApplied(value: value)
                kept.append((key: Self.playbackReceiptAppliedPrefix + id, value: data))
            }
            if !kept.isEmpty { try? table.apply(put: kept) }
        }
        return PlaybackReceiptRowSet(assistant: row("assistant"), applied: applied,
                                     localApplied: playbackReceiptsApplied.mapValues(\.value))
    }

    public func recordPlaybackReceipt(setting: String, value: ConfigValue, now: Date) async -> Bool {
        let key = rowKey("set:\(Self.playbackReceiptAppliedRow)")
        var clock = HybridClock(device: device)
        clock.see(known[key]?.row.settings?.newestStamp ?? .zero)
        for record in playbackReceiptsApplied.values { if let at = record.at { clock.see(at) } }
        do {
            let record = LocalApplied(value: value, at: try clock.issue(now: now))
            try table.apply(put: [(key: Self.playbackReceiptAppliedPrefix + setting,
                                   value: try JSONEncoder().encode(record))])
            return true
        } catch {
            DenLog.shared.error(.library, "playback receipt: the replay record couldn't be kept: \(DenLog.errorClass(error))")
            return false
        }
    }

    public func containsPlaybackReceipt(setting: String, value: ConfigValue) async throws -> Bool {
        guard let data = try table.read(Self.playbackReceiptAppliedPrefix + setting),
              let record = try? JSONDecoder().decode(LocalApplied.self, from: data),
              record.value == value else { return false }
        // Replay classification is safe only after this exact value has come back from SQLite. In particular, a
        // failed first read leaves no optimistic marker that could let a retry ACK without reading again.
        playbackReceiptsApplied[setting] = record
        return true
    }

    func unsentPlaybackReceiptsApplied() -> SettingsRow? {
        let held = known[rowKey("set:\(Self.playbackReceiptAppliedRow)")]?.row.settings?.values ?? [:]
        var values: [String: WireStamped<ConfigValue?>] = [:]
        for (id, record) in playbackReceiptsApplied {
            guard let at = record.at, (held[id]?.at ?? .zero) < at else { continue }
            values[id] = WireStamped(record.value, at: at)
        }
        return values.isEmpty ? nil : SettingsRow(schema: 2, name: Self.playbackReceiptAppliedRow, values: values)
    }

    /// Construct the consumer without exposing the household key outside DenKit.
    public func playbackReceiptDrainer(http: any HTTPClient, baseURL: URL,
                                       rows: any PlaybackReceiptRows,
                                       effects: any PlaybackReceiptEffects,
                                       isCurrent: @escaping @MainActor () -> Bool = { true }) async
        -> PlaybackReceiptDrainer {
        let client = AssistantClient(http: http, baseURL: baseURL, keys: keys)
        let libraryID = keys.id
        let device = device
        return await MainActor.run {
            PlaybackReceiptDrainer(client: client, rows: rows, effects: effects,
                                   libraryID: libraryID, device: device, isCurrent: isCurrent)
        }
    }

    public func ensurePlaybackReceiptDropbox(http: any HTTPClient, baseURL: URL) async -> Bool {
        guard await pullToHead() else { return false }
        let key = rowKey("set:assistant")
        guard let dropbox = try? SyncCore.assistantDropbox(known[key]?.row.settings) else { return false }
        return await AssistantClient(http: http, baseURL: baseURL, keys: keys)
            .publishDropbox(publicKey: dropbox.publicKey)
    }
}
