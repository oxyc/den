import CryptoKit
import Foundation

/// Journal-less Owner-PIN recovery of a stuck compound reset (den-spec profiles-v1 §9.1). The caller has a fresh
/// Owner PIN bound to the recovery attempt; this takes the household lock over and finishes whatever the answer
/// says: abort before the successor commit, rollback of a committed reset without proof, or retirement with proof.
extension ProfileKeyResetBackend {
    enum RecoveryResult: Equatable, Sendable {
        /// A proofless takeover of a `committed` reset: the takeover itself rolled it back.
        case rolledBack
        /// The reset had not committed; the recovery released the lock set.
        case aborted
        /// With proof of the successor key the recovery retired every member and the old household.
        case retired(successorLibraryID: String)
    }

    enum RecoveryError: Error, Equatable, Sendable {
        /// den-edge refused the takeover (`409 migration_in_progress`): the reset is past the retirement door, or
        /// is not one this device may take. Only a device that holds the successor key can finish it.
        case anotherDeviceMustFinish
        case invalidAnswer
    }

    func recover(householdKey: Data, attempt: String, successorKey: Data?) async throws -> RecoveryResult {
        guard ProfilesRuntime.validAttempt(attempt) else { throw RecoveryError.invalidAnswer }
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        let library = ProfileResetLockClient.Library(keys: keys, wire: 5)
        let source: ProfilesRuntime.Source
        do {
            source = try await authenticatedSource(library).source
        } catch let failure as Executor.PermanentFailure where failure.reason == "410:library_moved" {
            return try await settledAfterRetirement(library, attempt: attempt, successorKey: successorKey)
        }
        if let successorKey {
            // A proof is only accepted once the successor exists (phase committed or later). Before that it is
            // refused, and the takeover is repeated without it: phase `open` needs no proof.
            let token = LibraryWire.Keys(libraryKey: SymmetricKey(data: successorKey)).token
            do {
                return try await takeOver(library, attempt: attempt, source: source, token: token,
                                          householdKey: householdKey)
            } catch RecoveryError.anotherDeviceMustFinish {}
        }
        return try await takeOver(library, attempt: attempt, source: source, token: nil, householdKey: householdKey)
    }

    /// The household is retired (`410 library_moved` on the source or the takeover): a retired library answers
    /// lookups from its marker. A recovery attempt that finished it reads `completed`/`retired`, which settles the
    /// repeat when the successor key proves which library it retired into; anything else (the original acquirer, a
    /// stranger) leaves the reset to the device that holds the successor.
    private func settledAfterRetirement(_ library: ProfileResetLockClient.Library, attempt: String,
                                        successorKey: Data?) async throws -> RecoveryResult {
        if let found = try await refusedAsPermanent({ try await locks.lookup(library, attempt: attempt) }),
           found.state == "completed", found.outcome == "retired", let successorKey {
            let successor = LibraryWire.Keys(libraryKey: SymmetricKey(data: successorKey))
            return .retired(successorLibraryID: successor.id)
        }
        throw RecoveryError.anotherDeviceMustFinish
    }

    private func takeOver(_ library: ProfileResetLockClient.Library, attempt: String,
                          source: ProfilesRuntime.Source, token: String?,
                          householdKey: Data) async throws -> RecoveryResult {
        let answer: ProfileResetLockClient.Answer
        do {
            answer = try await takeOverRequest(library, attempt: attempt, source: source, token: token)
        } catch ProfilesRuntime.ClientError.refused(let status, _) where status == 410 {
            return try await settledAfterRetirement(library, attempt: attempt, successorKey: nil)
        }
        if answer.state == "completed" {
            guard answer.attempt == attempt, answer.outcome == "aborted" else { throw RecoveryError.invalidAnswer }
            return .rolledBack
        }
        guard answer.state == "open", answer.attempt == attempt, answer.purpose == "key-reset-recovery",
              answer.library == library.keys.id, let recovers = answer.recovers else {
            throw RecoveryError.invalidAnswer
        }
        switch recovers.phase {
        case "open":
            let aborted = try await locks.abort(library, attempt: attempt)
            guard aborted.state == "completed", aborted.outcome == "aborted" else { throw RecoveryError.invalidAnswer }
            return .aborted
        case "committed", "retiring":
            // Only an accepted proof reaches here: den-edge rolls a proofless committed reset back inside the
            // takeover and refuses a proofless retiring one.
            guard token != nil else { throw RecoveryError.invalidAnswer }
            try await finishRetirement(library, attempt: attempt, recovers: recovers, householdKey: householdKey)
            return .retired(successorLibraryID: recovers.successor)
        default:
            throw RecoveryError.invalidAnswer
        }
    }

    /// The takeover is repeated verbatim after a lost response: den-edge answers the same recovery attempt's repeat
    /// from its stored answer before any decision.
    private func takeOverRequest(_ library: ProfileResetLockClient.Library, attempt: String,
                                 source: ProfilesRuntime.Source, token: String?) async throws
        -> ProfileResetLockClient.Answer {
        var lastTransport: (any Error)?
        for _ in 0..<3 {
            do {
                return try await locks.recover(library, attempt: attempt, expectedSource: source,
                                               successorToken: token)
            } catch ProfilesRuntime.ClientError.refused(let status, let code)
                where status == 409 && code == "migration_in_progress" {
                throw RecoveryError.anotherDeviceMustFinish
            } catch let error as ProfilesRuntime.ClientError {
                guard case .unreachable = error else { throw error }
                lastTransport = error
            }
        }
        throw lastTransport ?? RecoveryError.invalidAnswer
    }

    /// Members first, each with the successor the lock declared (never chosen here), then the old household. The
    /// member keys come from the old directory, which stays readable under the lock.
    private func finishRetirement(_ library: ProfileResetLockClient.Library, attempt: String,
                                  recovers: ProfileResetLockClient.Recovers, householdKey: Data) async throws {
        let snapshot = try await read(library)
        guard !snapshot.missing else { throw RecoveryError.invalidAnswer }
        let profilesKey = LibraryWire.hex(LibraryWire.rowMac("profiles", keys: library.keys))
        guard let row = snapshot.entries.filter({ $0.k == profilesKey }).max(by: { $0.seq < $1.seq }),
              case .profileDirectory(let directory) = LibraryWire.openEntry(k: row.k, v: row.v, keys: library.keys)
        else { throw RecoveryError.invalidAnswer }
        let keysByLibrary = Dictionary(
            directory.liveEntries.map { entry in
                (LibraryWire.Keys(libraryKey: SymmetricKey(data: entry.library.key)).id, entry.library.key)
            }, uniquingKeysWith: { first, _ in first })
        for member in recovers.members.sorted(by: { $0.libraryId < $1.libraryId }) {
            guard let key = keysByLibrary[member.libraryId] else { throw RecoveryError.invalidAnswer }
            try await retire(.init(keys: LibraryWire.Keys(libraryKey: SymmetricKey(data: key)), wire: 4),
                             attempt: attempt, successor: member.successor, household: householdKey)
        }
        try await retire(library, attempt: attempt, successor: recovers.successor, household: householdKey)
    }
}
