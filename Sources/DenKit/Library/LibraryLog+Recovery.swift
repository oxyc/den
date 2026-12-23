import Foundation

// MARK: - The library's `set:recovery` row (den-spec wire/recovery-code.md §7)

extension LibraryLog: RecoveryRows {
    /// The row as last read, and the seq a compare-and-set write of it is based on.
    public func recoveryRow() -> (row: SettingsRow?, seq: Int) {
        let seen = known[rowKey("set:recovery")]
        return (seen?.row.settings, seen?.seq ?? 0)
    }

    /// One compare-and-set write. A conflict reads the log, so the caller decides again on the row another device
    /// wrote. The row is outside the settings bridge: no device applies it to its preferences or pushes it with them,
    /// so it never moves with the library to a new key (§9).
    public func writeRecovery(_ row: SettingsRow, basedOn seq: Int) async -> Bool {
        do {
            if try await writeV3Exact(.settings(row), basedOn: seq) { return true }
        } catch {
            if !(error is CancellationError) { DenLog.shared.error(.library, "recovery: the row wasn't written: \(DenLog.errorClass(error))") }
            return false
        }
        _ = await pull()
        return false
    }

    /// A pull that answers whether it read the log to its head in one generation (§7 step 1): a failed read, a
    /// missing library, a refusal or a generation change met in it all answer false. Its own pass's answer, not the
    /// `readToHead` flag another pull may set meanwhile.
    public func pullToHead() async -> Bool {
        await pullPass().reachedHead
    }

    /// A library not yet on v4, or one a failed switch left read-only (§10): making a code waits for it.
    public func recoveryReadOnly() -> Bool {
        switchFailure != nil || wireMinimum != LibraryDocument.format
    }

    public func deviceNames() -> [String: String] {
        var names: [String: String] = [:]
        for (key, stamped) in known[rowKey("set:devices")]?.row.settings?.values ?? [:] {
            guard key.hasSuffix(".name"), case .string(let name)? = stamped.value else { continue }
            names[String(key.dropLast(".name".count))] = name
        }
        return names
    }
}
