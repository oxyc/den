import CryptoKit
import Foundation

/// Reads, authentication and the library-v4 §12 move primitives the reset backend builds on.
extension ProfileKeyResetBackend {
    /// One library move's readback against the rows it was meant to carry.
    enum Readback { case complete, incomplete, conflicting }

    struct Snapshot {
        let entries: [LibraryLogClient.Entry]
        let head: Int
        let generation: String
        let wireMinimum: Int?
        let missing: Bool
    }

    /// A write raced the observation: the head den-edge claims is not the digest of the rows it served.
    struct StaleSource: Error {}

    /// den-edge's source observation for `library`, authenticated as §8.1 does: the head it claims must be the
    /// digest of the rows it actually serves at that generation.
    func authenticatedSource(_ library: ProfileResetLockClient.Library) async throws
        -> (source: ProfilesRuntime.Source, snapshot: Snapshot) {
        let source = try await refusedAsPermanent { try await locks.source(library) }
        let snapshot = try await read(library)
        guard !snapshot.missing else { throw Executor.PermanentFailure("library_missing") }
        let digest = try ProfilesSnapshotDigests.source(
            libraryID: library.keys.id, generation: source.generation, base: snapshot.head,
            wireMin: snapshot.wireMinimum ?? library.wire,
            rows: snapshot.entries.map { .init(k: $0.k, seq: $0.seq, v: $0.v) }
        )
        guard digest == source.head else { throw StaleSource() }
        return (source, snapshot)
    }

    func read(_ library: ProfileResetLockClient.Library) async throws -> Snapshot {
        let client = LibraryLogClient(http: http, baseURL: edgeURL, keys: library.keys, wireVersion: library.wire)
        var entries: [LibraryLogClient.Entry] = []
        var since = 0
        var generation = "0"
        var wireMinimum: Int?
        while true {
            let page = try await client.changes(since: since, generation: generation)
            if page.missing {
                return Snapshot(entries: [], head: 0, generation: generation, wireMinimum: nil, missing: true)
            }
            if let answered = page.generation { generation = answered }
            wireMinimum = page.wireMinimum ?? wireMinimum
            entries.append(contentsOf: page.entries)
            guard page.more else {
                return Snapshot(entries: entries, head: page.head, generation: generation,
                                wireMinimum: wireMinimum, missing: false)
            }
            guard let last = page.entries.last, last.seq > since else { throw BackendError.invalidAnswer }
            since = last.seq
        }
    }

    // MARK: Member registration

    /// Registers `library` as a member of itself (`PUT /lib/{id}/member`, idempotent), so its member proof can vouch
    /// for the successor it starts. den-edge refuses it once the library is exclusively locked and it moves the
    /// library's source, so a caller registers just before the lock is acquired and before the source is observed.
    func registerMember(_ library: ProfileResetLockClient.Library) async throws {
        let client = LibraryLogClient(http: http, baseURL: edgeURL, keys: library.keys, wireVersion: library.wire)
        do {
            let page = try await client.changes(since: 0, limit: 1)
            guard !page.missing, let generation = page.generation else { throw BackendError.unavailable }
            guard try await client.registerMember(generation: generation) else { throw BackendError.unavailable }
        } catch LibraryLogClient.LogError.libraryMoved {
            throw Executor.PermanentFailure("410:library_moved")
        } catch LibraryLogClient.LogError.profileSetupInProgress {
            // Locked by a reset that is not ours: it cannot be registered, and the reset cannot vouch for a successor.
            throw Executor.PermanentFailure("409:migration_in_progress")
        }
    }

    // MARK: Library-v4 §12 primitives

    /// A log of the library `keys` open that touches none of this TV's stores and keeps its state in memory: what a
    /// move reads from and writes into.
    func makeLog(_ keys: LibraryWire.Keys, wire: Int, member: LibraryWire.Keys? = nil) throws -> LibraryLog {
        let client = LibraryLogClient(http: http, baseURL: edgeURL, keys: keys, member: member, wireVersion: wire)
        return try LibraryLog(store: InMemoryLibraryStore(), client: client, keys: keys, device: device,
                              statePath: ":memory:")
    }

    func moved(from log: LibraryLog, format: Int) async throws -> LibraryMove {
        switch await log.moving(device: device, format: format) {
        case .success(let move): return move
        case .failure(.updateRequired):
            if await log.updateRequired {
                throw LibraryLogClient.LogError.upgradeRequired(minimum: await log.updateRequiredMinimum)
            }
            throw Executor.PermanentFailure("update_required")
        case .failure(.unavailable): throw BackendError.unavailable
        }
    }

    func requireCompatible(_ log: LibraryLog) async throws {
        if await log.updateRequired {
            throw LibraryLogClient.LogError.upgradeRequired(minimum: await log.updateRequiredMinimum)
        }
    }

    /// Whether `snapshot` holds exactly the rows `move` carries (a successor may hold rows beyond them).
    static func readback(_ snapshot: Snapshot, of move: LibraryMove, keys: LibraryWire.Keys) -> Readback {
        var rows = Dictionary(move.rows.map { (LibraryWire.hex(LibraryWire.rowMac($0.name, keys: keys)), $0) },
                              uniquingKeysWith: { first, _ in first })
        var kept = Dictionary(move.kept.map { (LibraryWire.hex(LibraryWire.rowMac($0.key, keys: keys)), $0.value) },
                              uniquingKeysWith: { first, _ in first })
        for entry in snapshot.entries {
            if let expected = rows[entry.k] {
                guard case .row(let opened) = LibraryWire.openEntry(k: entry.k, v: entry.v, keys: keys),
                      opened == expected else { return .conflicting }
                rows[entry.k] = nil
            } else if let expected = kept[entry.k] {
                guard let opened = try? LibraryWire.open(k: entry.k, v: entry.v, keys: keys),
                      opened == expected else { return .conflicting }
                kept[entry.k] = nil
            }
        }
        return rows.isEmpty && kept.isEmpty ? .complete : .incomplete
    }

    static func directory(in snapshot: Snapshot, keys: LibraryWire.Keys) throws -> ProfileDirectory {
        let profilesKey = LibraryWire.hex(LibraryWire.rowMac("profiles", keys: keys))
        guard let row = snapshot.entries.filter({ $0.k == profilesKey }).max(by: { $0.seq < $1.seq }),
              case .profileDirectory(let directory) = LibraryWire.openEntry(k: row.k, v: row.v, keys: keys) else {
            throw Executor.PermanentFailure("no_profile_directory")
        }
        return directory
    }

    static func digest(_ snapshot: Snapshot, library: String, wire: Int) throws -> String {
        try ProfilesSnapshotDigests.owner(
            libraryID: library, base: snapshot.head, wireMin: snapshot.wireMinimum ?? wire,
            rows: snapshot.entries.map { .init(k: $0.k, seq: $0.seq, v: $0.v) }
        )
    }

    // MARK: Refusals

    /// A 4xx refusal is final (the request cannot become valid by repeating it); a transport failure or 5xx is not.
    static func permanentIfRefused(_ error: any Error) -> any Error {
        if case ClientError.refused(let status, let code) = error, (400..<500).contains(status),
           status != 408, status != 429 {
            return Executor.PermanentFailure("\(status):\(code ?? "refused")")
        }
        return error
    }

    func refusedAsPermanent<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch { throw Self.permanentIfRefused(error) }
    }
}
