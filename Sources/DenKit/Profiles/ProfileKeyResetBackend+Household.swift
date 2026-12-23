import CryptoKit
import Foundation

/// The successor household of a compound reset: observed, published, verified and committed (profiles-v1 §9.1
/// *Successor commit*).
extension ProfileKeyResetBackend {
    /// A fresh authenticated snapshot of the household: its canonical directory and the source observation the
    /// household lock is acquired at (the planner's fence).
    func observeHousehold(key: Data) async throws -> (directory: JSONValue, fence: Executor.Fence) {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: key))
        // Registering moves the source, so it comes first: the fence returned is the one the lock is acquired at.
        try await registerMember(.init(keys: keys, wire: 5))
        let (source, snapshot) = try await authenticatedSource(.init(keys: keys, wire: 5))
        guard snapshot.wireMinimum == 5 else { throw Executor.PermanentFailure("household_not_profile_aware") }
        let directory = try Self.directory(in: snapshot, keys: keys)
        return (directory.canonicalDocument, .init(generation: source.generation, head: source.head))
    }

    func publishSuccessorHousehold(_ request: Executor.HouseholdPublishRequest) async throws {
        let old = LibraryWire.Keys(libraryKey: SymmetricKey(data: request.oldKey))
        let new = LibraryWire.Keys(libraryKey: SymmetricKey(data: request.newKey))
        let move = try await householdMove(oldKey: old, directory: request.directory)
        let destination = try makeLog(new, wire: 5, member: old)
        guard await destination.readyToReceive() else {
            try await requireCompatible(destination)
            throw BackendError.unavailable
        }
        guard await destination.takeMoved(move, format: 5) else {
            try await requireCompatible(destination)
            throw BackendError.unavailable
        }
    }

    func observeSuccessorHousehold(_ request: Executor.HouseholdObservationRequest) async throws
        -> Executor.HouseholdObservation {
        let old = LibraryWire.Keys(libraryKey: SymmetricKey(data: request.oldKey))
        let new = LibraryWire.Keys(libraryKey: SymmetricKey(data: request.successorKey))
        let found = try await refusedAsPermanent { try await locks.lookup(.init(keys: old, wire: 5),
                                                                          attempt: request.attempt) }
        guard let found else { throw Executor.PermanentFailure("lock_unknown") }
        switch found.state {
        case "committed":
            return try await committed(request, new: new, old: old)
        case "retired":
            return try await committed(request, new: new, old: nil)
        case "recovered":
            guard found.outcome == "retired" else {
                if found.outcome == "aborted" { throw Executor.PermanentFailure("recovered_aborted") }
                throw Executor.ResetError.recoveryInProgress
            }
            return try await committed(request, new: new, old: nil)
        case "open":
            return try await commitOpen(request, old: old, new: new)
        default:
            throw Executor.PermanentFailure("lock_\(found.state)")
        }
    }

    /// The household lock is `open`: a successor that exists and reads back as the intended household is committed
    /// (`POST …/successor`); one that is absent or still being copied is published again.
    private func commitOpen(_ request: Executor.HouseholdObservationRequest, old: LibraryWire.Keys,
                            new: LibraryWire.Keys) async throws -> Executor.HouseholdObservation {
        let snapshot = try await read(.init(keys: new, wire: 5))
        guard !snapshot.missing, !snapshot.entries.isEmpty else { return .absent }
        let move = try await householdMove(oldKey: old, directory: request.directory)
        switch Self.readback(snapshot, of: move, keys: new) {
        case .incomplete: return .absent
        case .conflicting: throw Executor.PermanentFailure("successor_conflict")
        case .complete: break
        }
        guard snapshot.wireMinimum == 5 else { return .unknown }
        let answer: ProfileResetLockClient.Answer
        do {
            answer = try await locks.commitSuccessor(.init(keys: old, wire: 5), attempt: request.attempt,
                                                     successor: new.id)
        } catch ClientError.refused(let status, let code) where status == 409 && code == "migration_in_progress" {
            throw Executor.ResetError.recoveryInProgress
        } catch ClientError.refused(let status, let code) where status == 409 && code == "successor_not_ready" {
            return .unknown
        } catch {
            guard case ClientError.unreachable = error else { throw Self.permanentIfRefused(error) }
            // The response may have been lost: the lookup, not the error, says whether the commit landed.
            return try await resolveCommit(request, old: old, new: new)
        }
        guard answer.state == "committed" else { return .unknown }
        return try await committed(request, new: new, old: old)
    }

    private func resolveCommit(_ request: Executor.HouseholdObservationRequest, old: LibraryWire.Keys,
                               new: LibraryWire.Keys) async throws -> Executor.HouseholdObservation {
        let found: ProfileResetLockClient.Answer?
        do {
            found = try await locks.lookup(.init(keys: old, wire: 5), attempt: request.attempt)
        } catch let error as LibraryLogClient.LogError {
            throw error
        } catch {
            return .unknown
        }
        guard found?.state == "committed" else { return .unknown }
        return try await committed(request, new: new, old: old)
    }

    /// The commit is recorded: the successor household is read back and, while the old household is still readable,
    /// compared with the household it was meant to be.
    private func committed(_ request: Executor.HouseholdObservationRequest, new: LibraryWire.Keys,
                           old: LibraryWire.Keys?) async throws -> Executor.HouseholdObservation {
        let snapshot = try await read(.init(keys: new, wire: 5))
        guard !snapshot.missing, snapshot.wireMinimum == 5 else {
            throw Executor.PermanentFailure("successor_missing")
        }
        if let old {
            let move = try await householdMove(oldKey: old, directory: request.directory)
            guard Self.readback(snapshot, of: move, keys: new) == .complete else {
                throw Executor.PermanentFailure("readback_mismatch")
            }
        }
        let directory = try Self.directory(in: snapshot, keys: new)
        return .committed(libraryID: new.id, head: try Self.digest(snapshot, library: new.id, wire: 5),
                          directory: directory.canonicalDocument)
    }

    /// The household as the successor must hold it: every carried row of the old household, with the profiles
    /// document replaced by the successor directory.
    private func householdMove(oldKey old: LibraryWire.Keys, directory: JSONValue) async throws -> LibraryMove {
        let source = try makeLog(old, wire: 5)
        _ = await source.pull()
        var move = try await moved(from: source, format: 5)
        guard let materialized = try? SyncCore.profilesMaterialize(directory), materialized.directory == directory,
              let plaintext = LibraryWire.fromBase64url(materialized.plaintext) else {
            throw Executor.PermanentFailure("bad_successor_directory")
        }
        move.kept["profiles"] = plaintext
        return move
    }
}
