import Foundation

extension LibraryLog {
    static let compactedPrefix = "compacted:"

    /// Once the log is read to its head, remove rows that fail authentication when den-core's guard permits it.
    public func compactUnreadable(now: Date = Date()) async -> Bool {
        let compacted = compactedKeys
        let unreadable = unreadableKeys
        guard !updateRequestBlocked, wireMinimum >= LibraryDocument.format, switchFailure == nil,
              !unreadable.isEmpty, readToHead,
              compactedAt.map({ now.timeIntervalSince($0) >= 3600 }) ?? true else { return false }
        compactedAt = now
        let candidates = unreadable.subtracting(compacted)
        guard !candidates.isEmpty else {
            compactionRefused = "compacted_before"
            DenLog.shared.error(.library, "library v4: \(unreadable.count) rows can't be read, and this TV removed "
                + "them once already — not again; delivery stays paused")
            return false
        }
        var rewrite: LibraryLogClient.Rewrite?
        do {
            let opened = try await client.beginRewrite(generation: generation ?? "0")
            rewrite = opened
            let entries = try await readThrough(opened.base)
            let removing = removable(entries, among: candidates)
            guard !removing.isEmpty else {
                compactionRefused = "rows_open"
                await abortRewrite(rewrite)
                return false
            }
            let verdict = try SyncCore.compactionGuard(unreadable: removing.count, rows: entries.count)
            guard verdict.compact else {
                compactionRefused = verdict.reason ?? "refused"
                DenLog.shared.error(.library, "library v4: \(removing.count) of \(entries.count) rows can't be read — "
                    + "not removing them (\(compactionRefused ?? "")); delivery stays paused")
                await abortRewrite(rewrite)
                return false
            }
            compactionRefused = nil
            let writes = entries.filter { !removing.contains($0.k) }
                .map { LibraryLogClient.Write(k: $0.k, base: 0, v: $0.v) }
            for chunk in try LibraryLogClient.rewriteBatches(writes) {
                try await client.stageRewrite(opened.rewrite, writes: chunk, generation: generation ?? "0")
            }
            let committed = try await client.commitRewrite(opened.rewrite, base: opened.base,
                                                           wireMinimum: wireMinimum, generation: generation ?? "0")
            rewrite = nil
            DenLog.shared.notice(.library, "library v4: removed \(removing.count) unreadable rows")
            _ = try adopt(committed.generation, compacted: removing)
            _ = await pull()
            return true
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await rememberUpdateRequired(minimum)
            DenLog.shared.error(.library, "library log requires a newer wire; compaction stopped")
            return false
        } catch {
            await abortRewrite(rewrite)
            if !(error is CancellationError) { DenLog.shared.error(.library, "library v4 compaction failed: \(DenLog.errorClass(error))") }
            return false
        }
    }

    private var compactedKeys: Set<String> {
        Set(table.all().keys.filter { $0.hasPrefix(Self.compactedPrefix) }
            .map { String($0.dropFirst(Self.compactedPrefix.count)) })
    }

    private func removable(_ entries: [LibraryLogClient.Entry], among candidates: Set<String>) -> Set<String> {
        var removing: Set<String> = []
        for entry in entries where candidates.contains(entry.k) {
            do {
                _ = try LibraryWire.open(k: entry.k, v: entry.v, keys: keys)
                DenLog.shared.error(.library, "library v4: row \(entry.seq) \(entry.k) opens but this build can't "
                    + "read it — kept; delivery stays paused")
            } catch {
                DenLog.shared.notice(.library, "library v4: row \(entry.seq) \(entry.k) fails to open (\(DenLog.errorClass(error)))")
                removing.insert(entry.k)
            }
        }
        return removing
    }

    private func abortRewrite(_ rewrite: LibraryLogClient.Rewrite?) async {
        if let rewrite, !updateRequestBlocked {
            do {
                try await client.abortRewrite(rewrite.rewrite, generation: generation ?? "0")
            } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
                await rememberUpdateRequired(minimum)
            } catch {
                // Abort is best-effort cleanup. The original compaction outcome remains authoritative for every
                // unrelated transport/server failure; only terminal compatibility changes the owning runtime.
            }
        }
    }

    private func readThrough(_ base: Int) async throws -> [LibraryLogClient.Entry] {
        var entries: [LibraryLogClient.Entry] = []
        var since = 0
        while true {
            let page = try await client.changes(since: since, generation: generation ?? "0")
            if let answered = page.generation, answered != generation {
                throw LibraryLogClient.LogError.generationChanged(answered)
            }
            entries += page.entries.filter { $0.seq <= base }
            guard page.more, let last = page.entries.last, last.seq < base else { return entries }
            since = last.seq
        }
    }
}
