import CryptoKit
import Foundation

/// The concrete storage and network backend for `ProfileKeyResetExecutor` (den-spec profiles-v1 §9, §9.1). It holds
/// the journal in the device-only Keychain, takes the exclusive lock set, moves every library with the library-v4 §12
/// primitives, publishes and commits the successor household, retires old libraries under the lock, and adopts the
/// successor. Every ambiguous outcome is resolved by lookup, never by guessing.
///
/// The successor household is in `ProfileKeyResetBackend+Household.swift`, reads and the §12 primitives in
/// `ProfileKeyResetBackend+Reading.swift`, and the journal-less recovery in `ProfileKeyResetRecovery.swift`.
///
/// Dormant: nothing constructs it except `ProfileKeyResetService`, which the app reaches only behind the profiles
/// activation gate.
actor ProfileKeyResetBackend: ProfileKeyResetExecutorIO {
    typealias Executor = ProfileKeyResetExecutor
    typealias ClientError = ProfilesRuntime.ClientError

    enum BackendError: Error, Equatable, Sendable {
        /// A library could not be read or written for now; the journal stays and the step is repeated.
        case unavailable
        case secureStorageFailed
        case invalidAnswer
    }

    let http: any HTTPClient
    let edgeURL: URL
    let device: String
    let journalStore: any SecureStore
    let householdKeys: any ProfileKeyResetHouseholdKeyStore
    let locks: ProfileResetLockClient
    /// Bounded replays of a profile acquire whose source moved between observation and acquire (§9.1 *Acquire*).
    private static let sourceRaces = 3

    init(http: any HTTPClient, edgeURL: URL, device: String, secure: any SecureStore) {
        self.init(http: http, edgeURL: edgeURL, device: device, journalStore: secure,
                  householdKeys: SecureStoreProfileKeyResetHouseholdKeys(secure: secure))
    }

    init(http: any HTTPClient, edgeURL: URL, device: String, journalStore: any SecureStore,
         householdKeys: any ProfileKeyResetHouseholdKeyStore) {
        self.http = http
        self.edgeURL = edgeURL
        self.device = device
        self.journalStore = journalStore
        self.householdKeys = householdKeys
        locks = ProfileResetLockClient(http: http, baseURL: edgeURL)
    }

    // MARK: Journal

    func loadProfileResetJournal() throws -> Executor.Journal? {
        switch journalStore.read(.profileKeyResetJournal) {
        case .missing: return nil
        case .failed: throw BackendError.secureStorageFailed
        case .value(let value):
            guard let data = Data(base64Encoded: value),
                  let journal = try? JSONDecoder().decode(Executor.Journal.self, from: data) else {
                throw Executor.ResetError.corruptJournal
            }
            return journal
        }
    }

    func persistProfileResetJournal(_ journal: Executor.Journal) throws {
        let data = try JSONEncoder().encode(journal)
        guard journalStore.set(data.base64EncodedString(), for: .profileKeyResetJournal) else {
            throw BackendError.secureStorageFailed
        }
    }

    func clearProfileResetJournal(attempt: String) throws {
        if let journal = try loadProfileResetJournal(), journal.attempt != attempt { return }
        guard journalStore.set(nil, for: .profileKeyResetJournal) else { throw BackendError.secureStorageFailed }
    }

    // MARK: Locks

    func acquireProfileResetLocks(_ request: Executor.LockRequest) async throws -> Executor.LockSet {
        let householdKeys = LibraryWire.Keys(libraryKey: SymmetricKey(data: request.household.key))
        guard householdKeys.id == request.household.libraryID else { throw Executor.ResetError.invalidLocks }
        let household = ProfileResetLockClient.Library(keys: householdKeys, wire: 5)
        let members = request.profiles.values
            .map { ProfileResetLockClient.Member(libraryId: $0.libraryID, successor: $0.successorID) }
            .sorted { $0.libraryId < $1.libraryId }
        let source = ProfilesRuntime.Source(generation: request.fence.generation, head: request.fence.head)

        let opened = try await refusedAsPermanent {
            try await locks.acquireHousehold(household, attempt: request.attempt, expectedSource: source,
                                             successor: request.household.successorID, members: members)
        }
        guard Self.valid(opened, role: "household", library: householdKeys.id, fence: source),
              opened.successor == request.household.successorID, opened.members == members,
              let householdLock = opened.lock else {
            throw Executor.PermanentFailure("bad_household_lock")
        }

        var handles: [String: Executor.LockHandle] = [:]
        let byLibrary = Dictionary(uniqueKeysWithValues: request.profiles.map { ($0.value.libraryID, $0) })
        for member in members {
            guard let (profile, locked) = byLibrary[member.libraryId] else { throw Executor.ResetError.invalidLocks }
            handles[profile] = try await acquireProfile(locked, household: householdKeys.id,
                                                        attempt: request.attempt)
        }
        return .init(attempt: request.attempt, household: .init(libraryID: householdKeys.id, value: householdLock),
                     profiles: handles)
    }

    private func acquireProfile(_ locked: Executor.LockedLibrary, household: String,
                                attempt: String) async throws -> Executor.LockHandle {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: locked.key))
        guard keys.id == locked.libraryID else { throw Executor.ResetError.invalidLocks }
        let library = ProfileResetLockClient.Library(keys: keys, wire: 4)
        // A library cannot vouch for its successor unless it is a registered member, and registration is refused once
        // it is locked: so just before the lock, and before the source is observed because registering moves it. An
        // attempt den-edge already knows has locked it (a replay after a crash), so there is nothing to register.
        if try await refusedAsPermanent({ try await locks.lookup(library, attempt: attempt) }) == nil {
            try await registerMember(library)
        }
        for _ in 0..<Self.sourceRaces {
            let source: ProfilesRuntime.Source
            do {
                source = try await authenticatedSource(library).source
            } catch is StaleSource {
                continue
            }
            do {
                let opened = try await locks.acquireProfile(library, attempt: attempt, expectedSource: source,
                                                            successor: locked.successorID, household: household)
                guard Self.valid(opened, role: "profile", library: keys.id, fence: source),
                      opened.successor == locked.successorID, opened.household == household,
                      let lock = opened.lock else { throw Executor.PermanentFailure("bad_profile_lock") }
                return .init(libraryID: keys.id, value: lock)
            } catch ClientError.refused(let status, let code) where status == 409 && code == "migration_source_changed" {
                continue
            } catch {
                throw Self.permanentIfRefused(error)
            }
        }
        throw Executor.PermanentFailure("source_changed")
    }

    private static func valid(_ answer: ProfileResetLockClient.Answer, role: String, library: String,
                              fence: ProfilesRuntime.Source) -> Bool {
        answer.state == "open" && answer.purpose == "key-reset" && answer.role == role && answer.library == library
            && !(answer.lock ?? "").isEmpty && answer.fence?.generation == fence.generation
            && answer.fence?.head == fence.head
    }

    // MARK: Moving profiles

    func moveAndVerifyProfile(_ request: Executor.ProfileMoveRequest) async throws -> Executor.VerifiedProfile {
        let old = LibraryWire.Keys(libraryKey: SymmetricKey(data: request.oldKey))
        let new = LibraryWire.Keys(libraryKey: SymmetricKey(data: request.newKey))
        guard let handle = request.locks.profiles[request.profile], handle.libraryID == old.id else {
            throw Executor.ResetError.invalidLocks
        }
        // The lock must still be in force. Its frozen fence names the head the copy has to read.
        let held = try await refusedAsPermanent { try await locks.lookup(.init(keys: old, wire: 4),
                                                                         attempt: request.attempt) }
        guard let held, held.state == "open" || held.state == "committed", held.lock == handle.value,
              let fence = held.fence else { throw Executor.PermanentFailure("lock_lost") }

        let source = try makeLog(old, wire: 4)
        _ = await source.pull()
        let move = try await moved(from: source, format: 4)
        guard move.head == fence.base else { throw Executor.PermanentFailure("head_moved") }
        let destination = try makeLog(new, wire: 4, member: old)
        guard await destination.readyToReceive() else {
            try await requireCompatible(destination)
            throw BackendError.unavailable
        }
        guard await destination.takeMoved(move, format: 4) else {
            try await requireCompatible(destination)
            throw BackendError.unavailable
        }
        let snapshot = try await read(.init(keys: new, wire: 4))
        guard !snapshot.missing, Self.readback(snapshot, of: move, keys: new) == .complete else {
            throw Executor.PermanentFailure("readback_mismatch")
        }
        return .init(profile: request.profile, successorLibraryID: new.id,
                     copiedHead: try Self.digest(snapshot, library: new.id, wire: 4))
    }

    // MARK: Retirement

    func retireProfileLibrary(_ request: Executor.ProfileRetirementRequest) async throws {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: request.oldKey))
        guard request.locks.profiles[request.profile]?.libraryID == keys.id else {
            throw Executor.ResetError.invalidLocks
        }
        try await retire(.init(keys: keys, wire: 4), attempt: request.attempt,
                         successor: request.successorLibraryID, household: request.oldHouseholdKey)
    }

    func retireHouseholdLibrary(_ request: Executor.HouseholdRetirementRequest) async throws {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: request.oldKey))
        try await retire(.init(keys: keys, wire: 5), attempt: request.attempt,
                         successor: request.successorLibraryID, household: request.oldKey)
    }

    /// `DELETE /lib/{id}` under the lock. The store generation comes from a read of the library itself; a library
    /// that is already gone (lost response, or retired by a recovery that took the lock over) is confirmed by
    /// lookup, never assumed.
    func retire(_ library: ProfileResetLockClient.Library, attempt: String, successor: String,
                household: Data) async throws {
        let reader = LibraryLogClient(http: http, baseURL: edgeURL, keys: library.keys, wireVersion: library.wire)
        let generation: String
        do {
            let page = try await reader.changes(since: 0, limit: 1)
            guard !page.missing, let answered = page.generation else { throw BackendError.invalidAnswer }
            generation = answered
        } catch LibraryLogClient.LogError.libraryMoved {
            try await confirmRetired(library, attempt: attempt, successor: successor, household: household)
            return
        }
        do {
            try await locks.retire(library, attempt: attempt, successor: successor, generation: generation)
        } catch ClientError.refused(let status, _) where status == 410 {
            try await confirmRetired(library, attempt: attempt, successor: successor, household: household)
        }
    }

    private func confirmRetired(_ library: ProfileResetLockClient.Library, attempt: String, successor: String,
                                household: Data) async throws {
        if let found = try await compatibilityCheckedLookup(library, attempt: attempt) {
            if found.state == "retired", found.successor == successor { return }
            // A recovery that finished the household reads back as `completed`: den-edge's tombstone names the
            // attempt that owned the lock at retirement, and that is not the one that acquired it.
            if found.state == "completed", found.outcome == "retired" { return }
        }
        // Retired by a recovery attempt that took the household lock over and finished (§9.1).
        let oldHousehold = ProfileResetLockClient.Library(
            keys: LibraryWire.Keys(libraryKey: SymmetricKey(data: household)), wire: 5)
        if let found = try await compatibilityCheckedLookup(oldHousehold, attempt: attempt), found.state == "recovered",
           found.outcome == "retired" {
            return
        }
        throw Executor.PermanentFailure("retired_by_another_reset")
    }

    /// Retirement confirmation is intentionally tolerant of an unavailable lookup because the second authority can
    /// still prove the outcome. Compatibility is different: 426 is terminal and must reach the owning runtime.
    private func compatibilityCheckedLookup(_ library: ProfileResetLockClient.Library, attempt: String) async throws
        -> ProfileResetLockClient.Answer? {
        do {
            return try await locks.lookup(library, attempt: attempt)
        } catch let error as LibraryLogClient.LogError {
            throw error
        } catch {
            return nil
        }
    }

    // MARK: Abort and standing

    func abortProfileReset(_ request: Executor.AbortRequest) async throws -> Executor.AbortResult {
        let library = ProfileResetLockClient.Library(
            keys: LibraryWire.Keys(libraryKey: SymmetricKey(data: request.oldKey)), wire: 5)
        guard let found = try await locks.lookup(library, attempt: request.attempt) else { return .released }
        if found.state == "open" {
            do {
                let answer = try await locks.abort(library, attempt: request.attempt)
                guard answer.state == "aborted" else { throw BackendError.invalidAnswer }
                return .released
            } catch ClientError.refused(let status, let code)
                where (status == 409 && code == "migration_in_progress") || (status == 404 && code == "not_found") {
                // A commit or a takeover won the race for the household record (409), or no lock is held any more
                // (404 `not_found`): what the attempt now is decides.
                guard let settled = try await locks.lookup(library, attempt: request.attempt) else { return .released }
                return try Self.abortResult(settled)
            }
        }
        return try Self.abortResult(found)
    }

    private static func abortResult(_ found: ProfileResetLockClient.Answer) throws -> Executor.AbortResult {
        switch found.state {
        case "aborted": return .released
        case "completed" where found.outcome == "aborted": return .released
        case "recovered" where found.outcome == "aborted": return .released
        case "recovered" where found.outcome == nil: throw Executor.ResetError.recoveryInProgress
        case "open": throw Executor.ResetError.stalled
        default: return .committed
        }
    }

    func profileResetStanding(_ request: Executor.StandingRequest) async throws -> Executor.Standing {
        let library = ProfileResetLockClient.Library(
            keys: LibraryWire.Keys(libraryKey: SymmetricKey(data: request.oldKey)), wire: 5)
        guard let found = try await locks.lookup(library, attempt: request.attempt) else { return .active }
        switch found.state {
        case "aborted": return .aborted
        case "completed" where found.outcome == "aborted": return .aborted
        case "recovered": return .recovered(outcome: found.outcome.flatMap(Executor.RecoveryOutcome.init))
        default: return .active
        }
    }

    // MARK: Adoption

    /// The shell atomically replaces its expected old household credential with the successor. The directory the
    /// successor opens carries the profile keys, so profile keys are never copied into independent storage.
    func adoptSuccessor(_ request: Executor.AdoptionRequest) async throws {
        try await installHouseholdKey(request.householdKey, replacing: request.expectedOldHouseholdKey)
    }

    func installHouseholdKey(_ householdKey: Data, replacing expectedOld: Data) async throws {
        try await householdKeys.installHouseholdKey(householdKey, replacing: expectedOld)
    }

    func successorIsAdopted(_ request: Executor.AdoptionRequest) async throws -> Bool {
        guard try await householdKeys.householdKeyIsInstalled(request.householdKey) else { return false }
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: request.householdKey))
        let snapshot = try await read(.init(keys: keys, wire: 5))
        guard !snapshot.missing, snapshot.wireMinimum == 5,
              let directory = try? Self.directory(in: snapshot, keys: keys) else { return false }
        return directory.canonicalDocument == request.directory
    }
}
