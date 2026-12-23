import Foundation

public enum KidProfileCreationJournalProtection: Equatable, Sendable {
    case none
    case owned
    case foreign
    case unavailable

    /// Classifies only an active primary. A checkpoint without a primary is terminal cleanup residue and cannot
    /// authorize more remote work; `KidProfileCreationJournalStore.load` removes it opportunistically.
    public static func evaluate(in secure: any SecureStore, householdID: String?) -> Self {
        KidProfileCreationJournalStore.protection(in: secure, householdID: householdID)
    }
}

struct KidProfileCreationJournal: Codable, Equatable, Sendable {
    var householdID: String?
    var state: String
    let authority: JSONValue
    var candidate: JSONValue?
    var current: JSONValue?
    var directoryBase: Int?
    var directoryGeneration: String?
    var candidateRetired: Bool

    var profileID: String { authority.object?["profile"]?.string ?? "" }
    var key: String { authority.object?["key"]?.string ?? "" }
    var name: String {
        authority.object?["display"]?.object?["value"]?.object?["name"]?.string ?? ""
    }
    var maximumAge: Int { authority.object?["maximumAge"]?.exactInteger ?? -1 }
    var legacyHouseholdPrefix: String {
        authority.object?["display"]?.object?["at"]?.object?["d"]?.string ?? ""
    }
}

struct StoredKidProfileCreationJournal: Sendable {
    var journal: KidProfileCreationJournal
    var raw: String
    var recoveryRaw: String
}

/// Owns the mutable journal and an independent immutable checkpoint. One process-wide critical section covers every
/// two-item observation/mutation, so a reader cannot combine records from different transactions. Keychain commits
/// themselves remain exact-value conditional operations.
struct KidProfileCreationJournalStore: Sendable {
    private static let transactionLock = NSRecursiveLock()
    private let secure: any SecureStore
    private let householdID: String

    init(secure: any SecureStore, householdID: String) {
        self.secure = secure
        self.householdID = householdID
    }

    static func protection(in secure: any SecureStore, householdID: String?)
        -> KidProfileCreationJournalProtection {
        transactionLock.lock()
        defer { transactionLock.unlock() }
        switch secure.read(.kidProfileCreationJournal) {
        case .missing:
            return .none
        case .failed:
            return .unavailable
        case .value(let raw):
            guard let data = Data(base64Encoded: raw),
                  let journal = try? JSONDecoder().decode(KidProfileCreationJournal.self, from: data),
                  !journal.profileID.isEmpty, !journal.key.isEmpty else { return .unavailable }
            guard let householdID else { return .foreign }
            if let owner = journal.householdID { return owner == householdID ? .owned : .foreign }
            return journal.legacyHouseholdPrefix == String(householdID.prefix(16)) ? .owned : .foreign
        }
    }

    func start(_ journal: KidProfileCreationJournal) throws -> StoredKidProfileCreationJournal {
        try locked {
            let bound = bind(journal)
            let raw = try encode(bound)
            switch secure.insertIfMissing(raw, for: .kidProfileCreationJournal) {
            case .inserted: break
            case .present: throw KidProfileCreationEngine.CreationError.operationBusy
            case .failed: throw KidProfileCreationEngine.CreationError.secureStorageFailed
            }
            switch secure.insertIfMissing(raw, for: .kidProfileCreationRecovery) {
            case .inserted: return .init(journal: bound, raw: raw, recoveryRaw: raw)
            case .present:
                // `load` normally clears terminal residue. If a crash left it behind between that check and this
                // commit, replace only the exact residue now that this transaction owns the primary.
                guard case .value(let residue) = secure.read(.kidProfileCreationRecovery) else {
                    throw KidProfileCreationEngine.CreationError.operationBusy
                }
                guard secure.remove(replacing: residue, for: .kidProfileCreationRecovery) == .removed,
                      secure.insertIfMissing(raw, for: .kidProfileCreationRecovery) == .inserted else {
                    throw KidProfileCreationEngine.CreationError.operationBusy
                }
                return .init(journal: bound, raw: raw, recoveryRaw: raw)
            case .failed: throw KidProfileCreationEngine.CreationError.secureStorageFailed
            }
        }
    }

    func load() throws -> StoredKidProfileCreationJournal? {
        try locked {
            let primary = try read(.kidProfileCreationJournal)
            let recovery = try read(.kidProfileCreationRecovery)
            if primary == nil, let recovery {
                // `start` commits primary first. With the whole observation locked, recovery-only means completion
                // cleanup was interrupted; it cannot belong to a new transaction.
                switch secure.remove(replacing: recovery, for: .kidProfileCreationRecovery) {
                case .removed, .mismatch: return nil
                case .failed: throw KidProfileCreationEngine.CreationError.secureStorageFailed
                }
            }
            guard let primary else { return nil }
            let current = try decodeOwned(primary)
            if let current {
                return try repairRecovery(for: current, primaryRaw: primary, recoveryRaw: recovery)
            }
            guard let recovery, let checkpoint = try decodeOwned(recovery) else {
                throw KidProfileCreationEngine.CreationError.corruptJournal
            }
            let bound = bind(checkpoint)
            let repaired = try encode(bound)
            switch secure.replace(repaired, replacing: primary, for: .kidProfileCreationJournal) {
            case .replaced, .alreadyPresent:
                return .init(journal: bound, raw: repaired, recoveryRaw: recovery)
            case .mismatch: throw KidProfileCreationEngine.CreationError.operationBusy
            case .failed: throw KidProfileCreationEngine.CreationError.secureStorageFailed
            }
        }
    }

    func persist(_ journal: KidProfileCreationJournal,
                 in stored: inout StoredKidProfileCreationJournal) throws {
        try locked {
            let bound = bind(journal)
            let next = try encode(bound)
            switch secure.replace(next, replacing: stored.raw, for: .kidProfileCreationJournal) {
            case .replaced, .alreadyPresent:
                stored.journal = bound
                stored.raw = next
            case .mismatch: throw KidProfileCreationEngine.CreationError.operationBusy
            case .failed: throw KidProfileCreationEngine.CreationError.secureStorageFailed
            }
        }
    }

    func finish(_ stored: StoredKidProfileCreationJournal) throws {
        try locked {
            switch secure.remove(replacing: stored.raw, for: .kidProfileCreationJournal) {
            case .removed: break
            case .mismatch: throw KidProfileCreationEngine.CreationError.operationBusy
            case .failed: throw KidProfileCreationEngine.CreationError.secureStorageFailed
            }
            // Primary deletion is the terminal commit. A failed checkpoint cleanup leaves only inert residue, which
            // the next locked `load` removes; it must not turn an authenticated completed result into failure.
            _ = secure.remove(replacing: stored.recoveryRaw, for: .kidProfileCreationRecovery)
        }
    }

    /// Explicit recovery escape hatch. Callers must put this behind fresh Owner authorization and a destructive
    /// confirmation: the records may contain the only key for a remotely created candidate.
    func discardSavedAttempt() throws {
        try locked {
            let primary = try read(.kidProfileCreationJournal)
            let recovery = try read(.kidProfileCreationRecovery)
            if let recovery {
                switch secure.remove(replacing: recovery, for: .kidProfileCreationRecovery) {
                case .removed: break
                case .mismatch: throw KidProfileCreationEngine.CreationError.operationBusy
                case .failed: throw KidProfileCreationEngine.CreationError.secureStorageFailed
                }
            }
            if let primary {
                switch secure.remove(replacing: primary, for: .kidProfileCreationJournal) {
                case .removed: break
                case .mismatch: throw KidProfileCreationEngine.CreationError.operationBusy
                case .failed: throw KidProfileCreationEngine.CreationError.secureStorageFailed
                }
            }
        }
    }

    // One reconciliation point owns the complete primary/checkpoint repair matrix.
    // swiftlint:disable:next cyclomatic_complexity
    private func repairRecovery(for current: KidProfileCreationJournal, primaryRaw: String,
                                recoveryRaw: String?) throws -> StoredKidProfileCreationJournal {
        let bound = bind(current)
        var nextPrimary = primaryRaw
        if bound != current {
            nextPrimary = try encode(bound)
            switch secure.replace(nextPrimary, replacing: primaryRaw, for: .kidProfileCreationJournal) {
            case .replaced, .alreadyPresent: break
            case .mismatch: throw KidProfileCreationEngine.CreationError.operationBusy
            case .failed: throw KidProfileCreationEngine.CreationError.secureStorageFailed
            }
        }
        let checkpoint: KidProfileCreationJournal?
        do {
            checkpoint = try recoveryRaw.flatMap(decodeOwned)
        } catch KidProfileCreationEngine.CreationError.differentHousehold {
            // A valid primary is the transaction authority. Foreign recovery can only be residue left before this
            // primary was inserted; replace it instead of stranding the new household's recoverable operation.
            checkpoint = nil
        }
        if let recoveryRaw, let checkpoint,
           checkpoint.profileID == bound.profileID, checkpoint.key == bound.key {
            let boundCheckpoint = bind(checkpoint)
            guard boundCheckpoint != checkpoint else {
                return .init(journal: bound, raw: nextPrimary, recoveryRaw: recoveryRaw)
            }
            let nextRecovery = try encode(boundCheckpoint)
            switch secure.replace(nextRecovery, replacing: recoveryRaw, for: .kidProfileCreationRecovery) {
            case .replaced, .alreadyPresent:
                return .init(journal: bound, raw: nextPrimary, recoveryRaw: nextRecovery)
            case .mismatch: throw KidProfileCreationEngine.CreationError.operationBusy
            case .failed: throw KidProfileCreationEngine.CreationError.secureStorageFailed
            }
        }
        if let recoveryRaw {
            switch secure.replace(nextPrimary, replacing: recoveryRaw, for: .kidProfileCreationRecovery) {
            case .replaced, .alreadyPresent:
                return .init(journal: bound, raw: nextPrimary, recoveryRaw: nextPrimary)
            case .mismatch: throw KidProfileCreationEngine.CreationError.operationBusy
            case .failed: throw KidProfileCreationEngine.CreationError.secureStorageFailed
            }
        }
        switch secure.insertIfMissing(nextPrimary, for: .kidProfileCreationRecovery) {
        case .inserted: return .init(journal: bound, raw: nextPrimary, recoveryRaw: nextPrimary)
        case .present: throw KidProfileCreationEngine.CreationError.operationBusy
        case .failed: throw KidProfileCreationEngine.CreationError.secureStorageFailed
        }
    }

    private func read(_ key: SecretKey) throws -> String? {
        switch secure.read(key) {
        case .value(let value): return value
        case .missing: return nil
        case .failed: throw KidProfileCreationEngine.CreationError.secureStorageFailed
        }
    }

    private func decodeOwned(_ raw: String) throws -> KidProfileCreationJournal? {
        guard let data = Data(base64Encoded: raw),
              let journal = try? JSONDecoder().decode(KidProfileCreationJournal.self, from: data),
              !journal.profileID.isEmpty, !journal.key.isEmpty, !journal.name.isEmpty,
              (0...18).contains(journal.maximumAge) else { return nil }
        if let owner = journal.householdID {
            guard owner == householdID else { throw KidProfileCreationEngine.CreationError.differentHousehold }
        } else {
            guard journal.legacyHouseholdPrefix == String(householdID.prefix(16)) else {
                throw KidProfileCreationEngine.CreationError.differentHousehold
            }
        }
        return journal
    }

    private func bind(_ journal: KidProfileCreationJournal) -> KidProfileCreationJournal {
        var result = journal
        result.householdID = householdID
        return result
    }

    private func encode(_ journal: KidProfileCreationJournal) throws -> String {
        try JSONEncoder().encode(journal).base64EncodedString()
    }

    private func locked<T>(_ operation: () throws -> T) rethrows -> T {
        Self.transactionLock.lock()
        defer { Self.transactionLock.unlock() }
        return try operation()
    }
}

private extension JSONValue {
    var exactInteger: Int? {
        guard let number, number.rounded(.towardZero) == number,
              number >= 0, number <= 9_007_199_254_740_991 else { return nil }
        return Int(exactly: number)
    }
}
