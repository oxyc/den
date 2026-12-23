import CryptoKit
import Foundation

/// Executes den-core's persistent-Kid lifecycle against one already split household. Construction and `status()`
/// are read-only. A new journal is created only by `create`, which the app exposes behind a fresh Owner PIN; an
/// existing journal may then resume without another prompt because it is the durable authority for that exact id/key.
public actor KidProfileCreationEngine {
    public enum Phase: String, Sendable, Equatable {
        case preparing
        case reconciling
    }

    public struct Status: Sendable, Equatable {
        public let phase: Phase
        public let profileID: String
        public let name: String
        public let maximumAge: Int

        public init(phase: Phase, profileID: String, name: String = "", maximumAge: Int = 0) {
            self.phase = phase
            self.profileID = profileID
            self.name = name
            self.maximumAge = maximumAge
        }
    }

    public enum CreationError: Error, Equatable, Sendable {
        case noHousehold
        case invalidInput
        case splitNotActive
        case corruptJournal
        case differentHousehold
        case secureStorageFailed
        case invalidDirectory
        case profileLibraryConflict
        case operationBusy
        case superseded
        case stalled
    }

    private struct DirectoryRead: Sendable {
        let directory: JSONValue
        let base: Int
        let generation: String
    }

    private struct LibraryRead: Sendable {
        let entries: [LibraryLogClient.Entry]
        let generation: String
        let missing: Bool
    }

    private let http: any HTTPClient
    private let edgeURL: URL
    private let household: LibraryWire.Keys
    private let householdID: String
    private let flightScope: String
    private let gateScope: String
    private let journalStore: KidProfileCreationJournalStore
    private let now: @Sendable () -> Date

    public init(http: any HTTPClient, edgeURL: URL, householdKey: Data,
                secureStore: any SecureStore, now: @escaping @Sendable () -> Date = Date.init) throws {
        guard householdKey.count == 32 else { throw CreationError.noHousehold }
        self.http = http
        self.edgeURL = edgeURL
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        household = keys
        householdID = keys.id
        flightScope = "\(keys.id)|\(secureStore.coordinationNamespace)"
        gateScope = secureStore.coordinationNamespace
        journalStore = KidProfileCreationJournalStore(secure: secureStore, householdID: keys.id)
        self.now = now
    }

    /// Inspect durable local work without touching den-edge. Inspection may atomically restore/upgrade the local
    /// recovery checkpoint, but merely launching a profile-aware build cannot create a profile or write a household.
    public func status() throws -> Status? {
        guard let stored = try journalStore.load() else { return nil }
        let journal = stored.journal
        return Status(phase: Self.phase(journal.state), profileID: journal.profileID,
                      name: journal.name, maximumAge: journal.maximumAge)
    }

    /// Start one Owner-authorized attempt. Identity, key, policy and stamps are persisted before network I/O.
    @discardableResult
    public func create(name: String, avatar: String? = nil, maximumAge: Int,
                       expectedHouseholdGeneration: String? = nil) async throws
        -> ProfileDirectory.Entry {
        let request = KidProfileCreationOperationCoordinator.Request(
            name: name.precomposedStringWithCanonicalMapping, avatar: avatar, maximumAge: maximumAge,
            generation: expectedHouseholdGeneration
        )
        return try await KidProfileCreationOperationCoordinator.shared.create(
            flightScope: flightScope, gateScope: gateScope, request: request
        ) { [self] in
            try await createUncoordinated(name: name, avatar: avatar, maximumAge: maximumAge,
                                          expectedHouseholdGeneration: expectedHouseholdGeneration)
        }
    }

    private func createUncoordinated(name: String, avatar: String?, maximumAge: Int,
                                     expectedHouseholdGeneration: String?) async throws
        -> ProfileDirectory.Entry {
        guard try journalStore.load() == nil else { throw CreationError.operationBusy }
        guard (0...18).contains(maximumAge) else { throw CreationError.invalidInput }
        let normalized = name.precomposedStringWithCanonicalMapping
        guard !normalized.isEmpty, normalized.unicodeScalars.count <= 64,
              avatar.map(Self.validAvatar) ?? true else { throw CreationError.invalidInput }
        let profile = Self.randomBytes(count: 16).map { String(format: "%02x", $0) }.joined()
        let key = Self.randomBytes(count: 32).base64EncodedString()
        let time = Int64((now().timeIntervalSince1970 * 1_000).rounded(.down))
        let device = String(household.id.prefix(16))
        func stamp(_ counter: Int) throws -> JSONValue {
            try SyncCore.value(WireStamp(t: time, c: counter, d: device))
        }
        var display: [String: JSONValue] = ["name": .string(normalized)]
        if let avatar { display["avatar"] = .string(avatar) }
        let authority: JSONValue = .object([
            "version": .number(1), "profile": .string(profile), "key": .string(key),
            "display": .object(["value": .object(display), "at": try stamp(0)]),
            "libraryAt": try stamp(1), "maximumAge": .number(Double(maximumAge)),
            "policyAt": try stamp(2), "deletedAt": try stamp(3),
        ])
        let first = try SyncCore.profilesCreateNext(.object([
            "state": .string("idle"), "explicitIntent": .bool(true), "journal": authority,
        ]))
        guard first.object?["effect"]?.string == "persist-journal" else {
            throw CreationError.invalidInput
        }
        let journal = KidProfileCreationJournal(
            householdID: household.id, state: "journaled", authority: authority, candidate: nil, current: nil,
            directoryBase: nil, directoryGeneration: nil, candidateRetired: false
        )
        return try await drive(try journalStore.start(journal),
                               fresh: false, expectedGeneration: expectedHouseholdGeneration)
    }

    /// Resume only the exact journal previously authorized by `create`.
    @discardableResult
    public func resume(expectedHouseholdGeneration: String? = nil) async throws -> ProfileDirectory.Entry? {
        try await KidProfileCreationOperationCoordinator.shared.resume(
            flightScope: flightScope, gateScope: gateScope
        ) { [self] in
            try await resumeUncoordinated(expectedHouseholdGeneration: expectedHouseholdGeneration)
        }
    }

    private func resumeUncoordinated(expectedHouseholdGeneration: String?) async throws
        -> ProfileDirectory.Entry? {
        guard let journal = try journalStore.load() else { return nil }
        return try await drive(journal, fresh: false, expectedGeneration: expectedHouseholdGeneration)
    }

    // One switch mirrors den-core's finite effect vocabulary. Splitting those cases among independent dispatchers
    // would obscure that unknown effects fail closed and make it easier to forget a persistence transition.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func drive(_ initial: StoredKidProfileCreationJournal, fresh initialFresh: Bool,
                       expectedGeneration: String?) async throws -> ProfileDirectory.Entry {
        var stored = initial
        var fresh = initialFresh
        for _ in 0..<64 {
            try Task.checkCancellation()
            var journal = stored.journal
            let effect = try SyncCore.profilesCreateNext(input(journal, fresh: fresh))
            guard let body = effect.object, let name = body["effect"]?.string else {
                throw CreationError.corruptJournal
            }
            switch name {
            case "create-profile-library":
                // Do not allocate even a provisional child library until an authenticated wire-5 household
                // proves that the Owner split committed. The journal remains resumable if that split is pending.
                _ = try await readDirectory(expectedGeneration: expectedGeneration)
                try await ensureProfileLibrary(journal)
                journal.state = "library-created"
                clearObservation(&journal)
                try journalStore.persist(journal, in: &stored)
                fresh = false
            case "apply-create":
                guard let profile = body["profile"]?.string, profile == journal.profileID,
                      let entry = body["entry"] else { throw CreationError.corruptJournal }
                let observed = try await readDirectory(expectedGeneration: expectedGeneration)
                journal.candidate = try SyncCore.profilesCreate(observed.directory, profile: profile, entry: entry)
                journal.state = "ready"
                journal.directoryBase = observed.base
                journal.directoryGeneration = observed.generation
                journal.current = nil
                try journalStore.persist(journal, in: &stored)
                fresh = false
            case "cas-directory":
                guard let directory = body["directory"], let base = body["base"]?.integer,
                      let generation = body["generation"]?.string else { throw CreationError.corruptJournal }
                let outcome = try await casDirectory(directory, base: base, generation: generation)
                journal.state = outcome
                clearObservation(&journal)
                try journalStore.persist(journal, in: &stored)
                fresh = false
            case "read-directory":
                let observed = try await readDirectory(expectedGeneration: expectedGeneration)
                journal.current = observed.directory
                journal.directoryBase = observed.base
                journal.directoryGeneration = observed.generation
                try journalStore.persist(journal, in: &stored)
                fresh = true
            case "retire-profile-library":
                guard body["profile"]?.string == journal.profileID, body["key"]?.string == journal.key,
                      fresh else { throw CreationError.corruptJournal }
                try await retireProfileLibrary(journal)
                journal.candidateRetired = true
                try journalStore.persist(journal, in: &stored)
            case "adopt":
                guard let directory = body["directory"] else { throw CreationError.corruptJournal }
                journal.current = directory
                journal.state = "active"
                try journalStore.persist(journal, in: &stored)
                fresh = false // A restart or final discard always authenticates the directory again.
            case "discard-journal":
                guard fresh, let current = journal.current else { throw CreationError.corruptJournal }
                let directory = try ProfileDirectory.read(current)
                let entry = directory.liveEntry(id: .init(rawValue: journal.profileID))
                try journalStore.finish(stored)
                guard let entry else { throw CreationError.superseded }
                return entry
            case "no-op":
                throw CreationError.corruptJournal
            default:
                throw CreationError.corruptJournal
            }
        }
        throw CreationError.stalled
    }

    private func input(_ journal: KidProfileCreationJournal, fresh: Bool) -> JSONValue {
        var value: [String: JSONValue] = [
            "state": .string(journal.state), "journal": journal.authority,
            "candidateRetired": .bool(journal.candidateRetired),
        ]
        if let candidate = journal.candidate { value["candidate"] = candidate }
        if let current = journal.current { value["current"] = current }
        if let base = journal.directoryBase, let generation = journal.directoryGeneration {
            value["authority"] = .object(["base": .number(Double(base)), "generation": .string(generation)])
        }
        if fresh { value["householdFresh"] = .bool(true) }
        return .object(value)
    }

    /// `committed`, `conflict` and `cas-unknown` all require a fresh authenticated read before another write.
    private func casDirectory(_ directory: JSONValue, base: Int, generation: String) async throws -> String {
        let materialized = try SyncCore.profilesMaterialize(directory)
        guard materialized.directory == directory,
              let plaintext = LibraryWire.fromBase64url(materialized.plaintext) else {
            throw CreationError.invalidDirectory
        }
        let sealed = try LibraryWire.seal(plaintext, name: "profiles", keys: household)
        let client = householdClient()
        do {
            let answer = try await client.batch([.init(k: sealed.k, base: base, v: sealed.v)],
                                                generation: generation)
            if answer.conflicts.isEmpty, answer.applied.count == 1 { return "committed" }
            return "conflict"
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as LibraryLogClient.LogError {
            if case .upgradeRequired = error { throw error }
            return "cas-unknown"
        } catch {
            return "cas-unknown"
        }
    }

    private func readDirectory(expectedGeneration: String? = nil) async throws -> DirectoryRead {
        let client = householdClient()
        var entries: [LibraryLogClient.Entry] = []
        var since = 0
        var generation = "0"
        var observedGeneration: String?
        var wireMinimum: Int?
        while true {
            let page = try await client.changes(since: since, generation: generation)
            guard !page.missing else { throw CreationError.splitNotActive }
            if let received = page.generation {
                guard observedGeneration == nil || observedGeneration == received else {
                    throw CreationError.invalidDirectory
                }
                observedGeneration = received
                generation = received
            }
            wireMinimum = page.wireMinimum ?? wireMinimum
            entries.append(contentsOf: page.entries)
            if !page.more { break }
            guard let last = page.entries.last else { throw CreationError.invalidDirectory }
            since = last.seq
        }
        guard wireMinimum == 5 else { throw CreationError.splitNotActive }
        if let expectedGeneration, observedGeneration != expectedGeneration { throw CreationError.superseded }
        let profileKey = LibraryWire.hex(LibraryWire.rowMac("profiles", keys: household))
        guard let row = entries.filter({ $0.k == profileKey }).max(by: { $0.seq < $1.seq }) else {
            throw CreationError.splitNotActive
        }
        guard case .profileDirectory(let directory) = LibraryWire.openEntry(k: row.k, v: row.v, keys: household),
              let observedGeneration else { throw CreationError.invalidDirectory }
        return DirectoryRead(directory: directory.canonicalDocument, base: row.seq,
                             generation: observedGeneration)
    }

    private func ensureProfileLibrary(_ journal: KidProfileCreationJournal) async throws {
        let keys = try profileKeys(journal)
        let expected = WireRow.settings(SettingsRow(schema: 2, name: "prefs", values: [:]))
        let sealed = try LibraryWire.seal(expected, keys: keys)
        let client = LibraryLogClient(http: http, baseURL: edgeURL, keys: keys, member: household,
                                      wireVersion: LibraryLogClient.wireVersion)
        var snapshot = try await readLibrary(client)
        if snapshot.missing || snapshot.entries.isEmpty {
            do {
                _ = try await client.batch([.init(k: sealed.k, base: 0, v: sealed.v)],
                                           generation: snapshot.generation, wireMinimum: 4)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as LibraryLogClient.LogError {
                if case .upgradeRequired = error { throw error }
                // A missing response is not failure evidence. Exact readback below decides whether creation landed.
            } catch {
                // A missing response is not failure evidence. Exact readback below decides whether creation landed.
            }
            snapshot = try await readLibrary(client)
        }
        guard !snapshot.missing, snapshot.entries.count == 1, let entry = snapshot.entries.first,
              entry.k == sealed.k,
              case .row(let opened) = LibraryWire.openEntry(k: entry.k, v: entry.v, keys: keys),
              opened == expected else { throw CreationError.profileLibraryConflict }
    }

    private func retireProfileLibrary(_ journal: KidProfileCreationJournal) async throws {
        let keys = try profileKeys(journal)
        let client = LibraryLogClient(http: http, baseURL: edgeURL, keys: keys,
                                      wireVersion: LibraryLogClient.wireVersion)
        let snapshot = try await readLibrary(client)
        try await client.delete(generation: snapshot.generation)
    }

    private func readLibrary(_ client: LibraryLogClient) async throws -> LibraryRead {
        var entries: [LibraryLogClient.Entry] = []
        var since = 0
        var generation = "0"
        var missing = false
        while true {
            let page = try await client.changes(since: since, generation: generation)
            generation = page.generation ?? generation
            missing = page.missing
            entries.append(contentsOf: page.entries)
            if !page.more { break }
            guard let last = page.entries.last else { throw CreationError.profileLibraryConflict }
            since = last.seq
        }
        return LibraryRead(entries: entries, generation: generation, missing: missing)
    }

    private func householdClient() -> LibraryLogClient {
        LibraryLogClient(http: http, baseURL: edgeURL, keys: household, wireVersion: 5)
    }

    private func profileKeys(_ journal: KidProfileCreationJournal) throws -> LibraryWire.Keys {
        guard let data = Data(base64Encoded: journal.key), data.count == 32 else {
            throw CreationError.corruptJournal
        }
        return LibraryWire.Keys(libraryKey: SymmetricKey(data: data))
    }

    private func clearObservation(_ journal: inout KidProfileCreationJournal) {
        journal.current = nil
        journal.directoryBase = nil
        journal.directoryGeneration = nil
    }

    private static func phase(_ state: String) -> Phase {
        matchesPreparation(state) ? .preparing : .reconciling
    }

    private static func matchesPreparation(_ state: String) -> Bool {
        state == "journaled" || state == "library-created" || state == "ready"
    }

    private static func randomBytes(count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    private static func validAvatar(_ avatar: String) -> Bool {
        (1...64).contains(avatar.utf8.count) && avatar.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122)
                || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "-")
        }
    }
}

extension KidProfileCreationEngine {
    public func discardSavedAttempt() async throws {
        guard let claim = await HouseholdProfileOperationGate.claim(scope: gateScope) else {
            throw CreationError.operationBusy
        }
        do {
            try journalStore.discardSavedAttempt()
            await HouseholdProfileOperationGate.release(claim)
        } catch {
            await HouseholdProfileOperationGate.release(claim)
            throw error
        }
    }
}

private extension JSONValue {
    var integer: Int? {
        guard let number, number.rounded(.towardZero) == number,
              number >= 0, number <= 9_007_199_254_740_991 else { return nil }
        return Int(exactly: number)
    }
}
