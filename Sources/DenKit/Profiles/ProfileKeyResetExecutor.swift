import CryptoKit
import Foundation

// The journal types and the exhaustive effect switch intentionally stay beside the executor trust boundary.
// swiftlint:disable file_length type_body_length

/// The storage and network boundary for a profiles-v1 compound key reset. Implementations MUST keep `Journal` in
/// device-only secure storage: it contains the old and successor keys needed to resume after process death.
///
/// Every mutating operation receives the exact exclusive lock set acquired for the attempt. The backend is
/// responsible for rejecting an expired, mismatched or incomplete set before touching a library. Moving a profile
/// means the complete library-v4 §12 reseal and authenticated readback, including delivery documents.
protocol ProfileKeyResetExecutorIO: Sendable {
    func loadProfileResetJournal() async throws -> ProfileKeyResetExecutor.Journal?
    func persistProfileResetJournal(_ journal: ProfileKeyResetExecutor.Journal) async throws
    /// Erase the journal and any attempt-scoped old/candidate credential copies atomically and idempotently.
    func clearProfileResetJournal(attempt: String) async throws

    func acquireProfileResetLocks(_ request: ProfileKeyResetExecutor.LockRequest) async throws
        -> ProfileKeyResetExecutor.LockSet
    /// Idempotent for `(attempt, profile, newKey)`, including when the previous response was lost.
    func moveAndVerifyProfile(_ request: ProfileKeyResetExecutor.ProfileMoveRequest) async throws
        -> ProfileKeyResetExecutor.VerifiedProfile
    /// Idempotent for the attempt and exact successor key/directory.
    func publishSuccessorHousehold(_ request: ProfileKeyResetExecutor.HouseholdPublishRequest) async throws
    func observeSuccessorHousehold(_ request: ProfileKeyResetExecutor.HouseholdObservationRequest) async throws
        -> ProfileKeyResetExecutor.HouseholdObservation
    /// Retirement is idempotent: an already-retired old library is success only when it names this successor.
    func retireProfileLibrary(_ request: ProfileKeyResetExecutor.ProfileRetirementRequest) async throws
    /// Retirement is idempotent: an already-retired old household is success only when it names this successor.
    func retireHouseholdLibrary(_ request: ProfileKeyResetExecutor.HouseholdRetirementRequest) async throws
    /// Atomically replace the old household credential with the successor and activate its directory-backed
    /// topology. The old household credential must not remain installed. Profile keys stay owned by that directory;
    /// an implementation must not make independent secure-store copies of them.
    func adoptSuccessor(_ request: ProfileKeyResetExecutor.AdoptionRequest) async throws
    /// Authenticated local readback of the exact installed household credential and active successor topology.
    func successorIsAdopted(_ request: ProfileKeyResetExecutor.AdoptionRequest) async throws -> Bool
    /// Release the lock set before the successor commit (profiles-v1 §9.1 *Abort*). Lookup-first and idempotent: a
    /// reset that had in fact committed is reported as `.committed`, never aborted.
    func abortProfileReset(_ request: ProfileKeyResetExecutor.AbortRequest) async throws
        -> ProfileKeyResetExecutor.AbortResult
    /// Where the household lock stands for this journal's attempt. Asked once per process before a resume, so a
    /// recovery takeover by another device (§9.1 *Journal-less Owner-PIN recovery*) is noticed.
    func profileResetStanding(_ request: ProfileKeyResetExecutor.StandingRequest) async throws
        -> ProfileKeyResetExecutor.Standing
}

extension ProfileKeyResetExecutorIO {
    /// A backend with no lock service cannot abort; the executor then surfaces the original failure.
    func abortProfileReset(_ request: ProfileKeyResetExecutor.AbortRequest) async throws
        -> ProfileKeyResetExecutor.AbortResult {
        throw ProfileKeyResetExecutor.ResetError.stalled
    }

    func profileResetStanding(_ request: ProfileKeyResetExecutor.StandingRequest) async throws
        -> ProfileKeyResetExecutor.Standing {
        .active
    }
}

/// A dormant, UI-free executor for profiles-v1 §9. It never chooses lifecycle policy: every copy, publish,
/// retirement and completion step is requested by `profiles_reset_next`. The only extra sequencing is acquisition
/// and enforcement of one exclusive lock set before den-core is allowed to request effects.
actor ProfileKeyResetExecutor {
    static let journalSchema = 2

    enum ResetError: Error, Equatable, Sendable {
        case resetAlreadyPending
        case invalidAttempt
        case invalidHouseholdKey
        case invalidFence
        case invalidDirectory
        case randomKeyFailure
        case corruptJournal
        case invalidLocks
        case invalidProfileVerification
        case successorNotVerified
        case stalled
        /// The reset was released before the successor commit and its journal discarded; a retry mints new keys.
        case aborted(String)
        /// The successor commit already happened: an abort is refused, and the reset can only go forward.
        case alreadyCommitted
        /// Another device took the lock over (§9.1 recovery) and has not finished: nothing to do but wait.
        case recoveryInProgress
    }

    /// A refusal that no retry can change. Before the successor commit it releases the lock set (`abort`); a
    /// transport failure or an unknown outcome is any other error and leaves the journal to resume.
    struct PermanentFailure: Error, Equatable, Sendable {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    enum Phase: String, Codable, Equatable, Sendable {
        case prepared
        case locked
        case movingProfiles = "moving-profiles"
        case publishingHousehold = "publishing-household"
        case commitUnknown = "commit-unknown"
        case retiringOld = "retiring-old"
        case adopting
        case complete
    }

    enum PendingEffect: Codable, Equatable, Sendable {
        case moveProfile(String)
        case publishHousehold
        case verifyHousehold
        case retireProfile(String)
        case retireHousehold
        case adoptSuccessor
        case verifyAdoption
    }

    struct Fence: Codable, Equatable, Sendable {
        let generation: Int
        let head: String

        func validate() throws {
            guard (0...ProfilesRuntime.maximumSafeInteger).contains(generation),
                  ProfilesRuntime.validDigest(head) else { throw ResetError.invalidFence }
        }
    }

    struct ProfileEvidence: Codable, Equatable, Sendable {
        let profile: String
        let oldKey: Data
        let newKey: Data
        let oldVersion: Int
        let newVersion: Int
        var copiedHead: String?
        var verified: Bool
        var oldRetired: Bool

        var oldLibraryID: String { Self.libraryID(oldKey) }
        var newLibraryID: String { Self.libraryID(newKey) }

        private static func libraryID(_ key: Data) -> String {
            LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id
        }
    }

    struct LockHandle: Codable, Equatable, Sendable {
        let libraryID: String
        let value: String
    }

    struct LockSet: Codable, Equatable, Sendable {
        let attempt: String
        let household: LockHandle
        let profiles: [String: LockHandle]
    }

    struct Journal: Codable, Equatable, Sendable {
        let schema: Int
        let attempt: String
        let directory: JSONValue
        let fence: Fence
        let oldHouseholdKey: Data
        let newHouseholdKey: Data
        /// One stamp later than every stamped directory field observed at authorization time.
        let resetStamp: WireStamp
        var profiles: [ProfileEvidence]
        var locks: LockSet?
        var successorDirectory: JSONValue?
        var successorHouseholdHead: String?
        var householdCommitted: Bool
        var oldHouseholdRetired: Bool
        var phase: Phase
        var pending: PendingEffect?

        init(attempt: String, directory: JSONValue, fence: Fence, oldHouseholdKey: Data,
             newHouseholdKey: Data, resetStamp: WireStamp, profiles: [ProfileEvidence]) {
            schema = ProfileKeyResetExecutor.journalSchema
            self.attempt = attempt
            self.directory = directory
            self.fence = fence
            self.oldHouseholdKey = oldHouseholdKey
            self.newHouseholdKey = newHouseholdKey
            self.resetStamp = resetStamp
            self.profiles = profiles
            locks = nil
            successorDirectory = nil
            successorHouseholdHead = nil
            householdCommitted = false
            oldHouseholdRetired = false
            phase = .prepared
            pending = nil
        }
    }

    struct LockedLibrary: Codable, Equatable, Sendable {
        let libraryID: String
        let key: Data
        /// The id of the library this one moves to, declared in the household lock (§9.1 *Acquire*).
        let successorID: String
    }

    struct LockRequest: Codable, Equatable, Sendable {
        let attempt: String
        let fence: Fence
        let household: LockedLibrary
        let profiles: [String: LockedLibrary]
    }

    struct ProfileMoveRequest: Codable, Equatable, Sendable {
        let attempt: String
        let profile: String
        let oldKey: Data
        let newKey: Data
        let locks: LockSet
    }

    struct VerifiedProfile: Codable, Equatable, Sendable {
        let profile: String
        let successorLibraryID: String
        /// Authenticated digest of the complete successor library after readback.
        let copiedHead: String
    }

    struct HouseholdPublishRequest: Codable, Equatable, Sendable {
        let attempt: String
        let oldKey: Data
        let newKey: Data
        let fence: Fence
        let directory: JSONValue
        let locks: LockSet
    }

    struct HouseholdObservationRequest: Codable, Equatable, Sendable {
        let attempt: String
        let oldKey: Data
        let successorKey: Data
        /// The successor directory the committed household must hold, to verify a successor that exists without a
        /// recorded commit before it is committed.
        let directory: JSONValue
        let locks: LockSet
    }

    struct AbortRequest: Codable, Equatable, Sendable {
        let attempt: String
        let oldKey: Data
        let locks: LockSet?
    }

    enum AbortResult: Equatable, Sendable {
        /// The household lock is `aborted` (or never existed): every member lock is void.
        case released
        /// The successor commit had already landed; nothing was released.
        case committed
    }

    struct StandingRequest: Codable, Equatable, Sendable {
        let attempt: String
        let oldKey: Data
    }

    enum Standing: Equatable, Sendable {
        case active
        /// This attempt's own abort already landed (the journal survived a crash before its discard).
        case aborted
        /// A recovery attempt took the lock over. `outcome` is nil until it finishes.
        case recovered(outcome: RecoveryOutcome?)
    }

    enum RecoveryOutcome: String, Codable, Equatable, Sendable { case aborted, retired }

    enum HouseholdObservation: Codable, Equatable, Sendable {
        case absent
        case unknown
        case committed(libraryID: String, head: String, directory: JSONValue)
    }

    struct ProfileRetirementRequest: Codable, Equatable, Sendable {
        let attempt: String
        let profile: String
        let oldKey: Data
        let successorLibraryID: String
        /// The old household key: a retirement that finds the library already gone asks the household lock whether a
        /// recovery finished it.
        let oldHouseholdKey: Data
        let locks: LockSet
    }

    struct HouseholdRetirementRequest: Codable, Equatable, Sendable {
        let attempt: String
        let oldKey: Data
        let successorLibraryID: String
        let locks: LockSet
    }

    struct AdoptionRequest: Codable, Equatable, Sendable {
        let attempt: String
        let expectedOldHouseholdKey: Data
        let householdKey: Data
        let committedHead: String
        let directory: JSONValue
        let locks: LockSet
    }

    struct Status: Equatable, Sendable {
        let phase: Phase
        let verifiedProfiles: Int
        let profileCount: Int
    }

    private let io: any ProfileKeyResetExecutorIO
    private let randomKey: @Sendable () throws -> Data
    private let randomAttempt: @Sendable () -> String
    private let now: @Sendable () -> Date
    private var standingChecked = false

    init(io: any ProfileKeyResetExecutorIO,
         randomKey: @escaping @Sendable () throws -> Data = {
             SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
         },
         randomAttempt: @escaping @Sendable () -> String = {
             UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
         },
         now: @escaping @Sendable () -> Date = Date.init) {
        self.io = io
        self.randomKey = randomKey
        self.randomAttempt = randomAttempt
        self.now = now
    }

    func status() async throws -> Status? {
        guard let journal = try await io.loadProfileResetJournal() else { return nil }
        try validate(journal)
        return Self.status(journal)
    }

    /// Begins one reset from a freshly authenticated household snapshot. All successor credentials are generated and
    /// persisted before the first lock or network effect. A caller must place this behind fresh Owner-PIN authority.
    func start(directory document: JSONValue, householdKey: Data, fence: Fence) async throws -> Status {
        guard try await io.loadProfileResetJournal() == nil else { throw ResetError.resetAlreadyPending }
        guard householdKey.count == 32 else { throw ResetError.invalidHouseholdKey }
        try fence.validate()
        let directory: ProfileDirectory
        do { directory = try ProfileDirectory.read(document) } catch { throw ResetError.invalidDirectory }
        let attempt = randomAttempt()
        guard ProfilesRuntime.validAttempt(attempt) else { throw ResetError.invalidAttempt }
        let device = String(Self.libraryID(householdKey).prefix(16))
        var clock = HybridClock(device: device, last: try Self.latestStamp(directory.canonicalDocument))
        let resetStamp = try clock.issue(now: now())

        let allOldKeys = directory.liveEntries.map(\.library.key) + [householdKey]
        let oldKeys = Set(allOldKeys)
        guard oldKeys.count == allOldKeys.count else { throw ResetError.invalidDirectory }
        var used = oldKeys
        func freshKey() throws -> Data {
            for _ in 0..<32 {
                let candidate = try randomKey()
                guard candidate.count == 32 else { throw ResetError.randomKeyFailure }
                if used.insert(candidate).inserted { return candidate }
            }
            throw ResetError.randomKeyFailure
        }
        let newHouseholdKey = try freshKey()
        let profiles = try directory.liveEntries.map { entry in
            guard entry.library.keyVersion < Int(UInt32.max) else { throw ResetError.invalidDirectory }
            return ProfileEvidence(profile: entry.id.rawValue, oldKey: entry.library.key,
                                   newKey: try freshKey(), oldVersion: entry.library.keyVersion,
                                   newVersion: entry.library.keyVersion + 1, copiedHead: nil,
                                   verified: false, oldRetired: false)
        }
        var journal = Journal(attempt: attempt, directory: directory.canonicalDocument, fence: fence,
                              oldHouseholdKey: householdKey, newHouseholdKey: newHouseholdKey,
                              resetStamp: resetStamp, profiles: profiles)
        try validate(journal)
        try await io.persistProfileResetJournal(journal)
        return try await guardedDrive(&journal)
    }

    /// Resumes only the exact durable attempt. It never creates new credentials or substitutes current app state.
    func resume() async throws -> Status? {
        guard var journal = try await io.loadProfileResetJournal() else { return nil }
        try validate(journal)
        if !standingChecked { try await applyStanding(&journal) }
        return try await guardedDrive(&journal)
    }

    /// Owner abort: releases the lock set while the successor commit has not happened (§9.1 *Abort*) and discards
    /// the journal, whose keys are then worthless. A retry generates entirely new keys.
    func abort() async throws {
        guard let journal = try await io.loadProfileResetJournal() else { return }
        try validate(journal)
        guard !journal.householdCommitted else { throw ResetError.alreadyCommitted }
        try await release(journal)
    }

    /// A permanent refusal before the successor commit releases every lock; after it the reset only goes forward.
    private func guardedDrive(_ journal: inout Journal) async throws -> Status {
        do {
            return try await drive(&journal)
        } catch let failure as PermanentFailure {
            guard !journal.householdCommitted else { throw failure }
            try await release(journal)
            throw ResetError.aborted(failure.reason)
        }
    }

    /// Releases the lock set and discards the journal. Throws `alreadyCommitted` when the household lookup shows the
    /// successor commit landed: nothing is released, and the journal resumes through commit verification.
    private func release(_ journal: Journal) async throws {
        let result = try await io.abortProfileReset(.init(attempt: journal.attempt, oldKey: journal.oldHouseholdKey,
                                                          locks: journal.locks))
        switch result {
        case .released:
            try await io.clearProfileResetJournal(attempt: journal.attempt)
        case .committed:
            guard journal.successorDirectory != nil else { throw ResetError.corruptJournal }
            var journal = journal
            journal.pending = .verifyHousehold
            journal.phase = .commitUnknown
            try await io.persistProfileResetJournal(journal)
            throw ResetError.alreadyCommitted
        }
    }

    /// A recovery by another device (§9.1) outranks this journal: aborted means discard, retired means this journal
    /// still holds the successor keys and adopts through the ordinary verified path.
    private func applyStanding(_ journal: inout Journal) async throws {
        guard journal.locks != nil, journal.phase != .complete else { standingChecked = true; return }
        let standing = try await io.profileResetStanding(.init(attempt: journal.attempt,
                                                               oldKey: journal.oldHouseholdKey))
        switch standing {
        case .active:
            break
        case .aborted, .recovered(outcome: .aborted?):
            try await io.clearProfileResetJournal(attempt: journal.attempt)
            throw ResetError.aborted("recovered")
        case .recovered(outcome: .retired?):
            guard journal.successorDirectory != nil else { throw ResetError.corruptJournal }
            if !journal.householdCommitted {
                journal.pending = .verifyHousehold
                journal.phase = .commitUnknown
                try await io.persistProfileResetJournal(journal)
            }
        case .recovered(outcome: nil):
            throw ResetError.recoveryInProgress
        }
        standingChecked = true
    }

    // One effect per call keeps process-death boundaries explicit and makes every network operation replayable.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func drive(_ journal: inout Journal) async throws -> Status {
        if journal.phase == .complete { return Self.status(journal) }
        if journal.locks == nil {
            journal.phase = .prepared
            try await io.persistProfileResetJournal(journal)
            let locks = try await io.acquireProfileResetLocks(lockRequest(journal))
            try validate(locks, for: journal)
            journal.locks = locks
            journal.phase = .locked
            try await io.persistProfileResetJournal(journal)
            return Self.status(journal)
        }
        guard let locks = journal.locks else { throw ResetError.corruptJournal }

        if let pending = journal.pending {
            try await perform(pending, journal: &journal, locks: locks)
            return Self.status(journal)
        }

        let decision: SyncCore.ProfileResetDecision
        do { decision = try SyncCore.profilesResetNext(plannerInput(journal)) } catch {
            throw ResetError.corruptJournal
        }
        switch decision {
        case .moveLiveProfiles(let profiles):
            guard let profile = profiles.first,
                  journal.profiles.contains(where: { $0.profile == profile && !$0.verified }) else {
                throw ResetError.corruptJournal
            }
            journal.phase = .movingProfiles
            journal.pending = .moveProfile(profile)
        case .commitSuccessorHousehold:
            guard journal.profiles.allSatisfy(\.verified) else { throw ResetError.corruptJournal }
            if journal.successorDirectory == nil {
                journal.successorDirectory = try successorDirectory(journal)
            }
            journal.phase = .publishingHousehold
            journal.pending = .publishHousehold
        case .retireOldLibraries(let profiles, let household):
            guard journal.householdCommitted, journal.successorDirectory != nil else {
                throw ResetError.corruptJournal
            }
            journal.phase = .retiringOld
            if let profile = profiles.first {
                journal.pending = .retireProfile(profile)
            } else if household {
                journal.pending = .retireHousehold
            } else {
                throw ResetError.corruptJournal
            }
        case .complete:
            guard journal.householdCommitted, journal.oldHouseholdRetired,
                  journal.profiles.allSatisfy(\.oldRetired) else { throw ResetError.corruptJournal }
            journal.phase = .adopting
            journal.pending = .adoptSuccessor
        }
        try await io.persistProfileResetJournal(journal)
        return Self.status(journal)
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func perform(_ effect: PendingEffect, journal: inout Journal, locks: LockSet) async throws {
        switch effect {
        case .moveProfile(let id):
            guard let index = journal.profiles.firstIndex(where: { $0.profile == id && !$0.verified }) else {
                throw ResetError.corruptJournal
            }
            let evidence = journal.profiles[index]
            let verified = try await io.moveAndVerifyProfile(.init(
                attempt: journal.attempt, profile: id, oldKey: evidence.oldKey,
                newKey: evidence.newKey, locks: locks
            ))
            guard verified.profile == id, verified.successorLibraryID == evidence.newLibraryID,
                  ProfilesRuntime.validDigest(verified.copiedHead) else {
                throw ResetError.invalidProfileVerification
            }
            journal.profiles[index].copiedHead = verified.copiedHead
            journal.profiles[index].verified = true
            journal.pending = nil
            journal.phase = .locked
            try await io.persistProfileResetJournal(journal)
        case .publishHousehold:
            guard let directory = journal.successorDirectory else { throw ResetError.corruptJournal }
            // The durable verify marker is written before publication. A killed process therefore looks up the exact
            // successor rather than issuing a differently constructed commit.
            journal.pending = .verifyHousehold
            journal.phase = .commitUnknown
            try await io.persistProfileResetJournal(journal)
            try await io.publishSuccessorHousehold(.init(
                attempt: journal.attempt, oldKey: journal.oldHouseholdKey,
                newKey: journal.newHouseholdKey, fence: journal.fence,
                directory: directory, locks: locks
            ))
        case .verifyHousehold:
            guard let intended = journal.successorDirectory else { throw ResetError.corruptJournal }
            let observed = try await io.observeSuccessorHousehold(.init(
                attempt: journal.attempt, oldKey: journal.oldHouseholdKey, successorKey: journal.newHouseholdKey,
                directory: intended, locks: locks
            ))
            switch observed {
            case .absent:
                journal.pending = .publishHousehold
                journal.phase = .publishingHousehold
            case .unknown:
                journal.phase = .commitUnknown
            case .committed(let libraryID, let head, let directory):
                guard libraryID == Self.libraryID(journal.newHouseholdKey),
                      ProfilesRuntime.validDigest(head),
                      let expected = journal.successorDirectory,
                      (try? SyncCore.profilesValidate(directory)) == expected else {
                    throw ResetError.successorNotVerified
                }
                journal.successorHouseholdHead = head
                journal.householdCommitted = true
                journal.pending = nil
                journal.phase = .retiringOld
            }
            try await io.persistProfileResetJournal(journal)
        case .retireProfile(let id):
            guard journal.householdCommitted,
                  let index = journal.profiles.firstIndex(where: { $0.profile == id && !$0.oldRetired }) else {
                throw ResetError.corruptJournal
            }
            let evidence = journal.profiles[index]
            try await io.retireProfileLibrary(.init(
                attempt: journal.attempt, profile: id, oldKey: evidence.oldKey,
                successorLibraryID: evidence.newLibraryID, oldHouseholdKey: journal.oldHouseholdKey, locks: locks
            ))
            journal.profiles[index].oldRetired = true
            journal.pending = nil
            try await io.persistProfileResetJournal(journal)
        case .retireHousehold:
            guard journal.householdCommitted, !journal.oldHouseholdRetired else {
                throw ResetError.corruptJournal
            }
            try await io.retireHouseholdLibrary(.init(
                attempt: journal.attempt, oldKey: journal.oldHouseholdKey,
                successorLibraryID: Self.libraryID(journal.newHouseholdKey), locks: locks
            ))
            journal.oldHouseholdRetired = true
            journal.pending = nil
            try await io.persistProfileResetJournal(journal)
        case .adoptSuccessor:
            let request = try adoptionRequest(journal, locks: locks)
            // As with publication, persist lookup-first recovery before the possibly successful call.
            journal.pending = .verifyAdoption
            try await io.persistProfileResetJournal(journal)
            try await io.adoptSuccessor(request)
        case .verifyAdoption:
            let request = try adoptionRequest(journal, locks: locks)
            guard try await io.successorIsAdopted(request) else {
                journal.pending = .adoptSuccessor
                try await io.persistProfileResetJournal(journal)
                return
            }
            // The journal is the last remaining copy of old and provisional credentials. Clear it only after exact
            // adoption readback; a lost clear response is safe because the next load finds either this verify marker
            // or no journal at all.
            journal.phase = .complete
            journal.pending = nil
            try await io.clearProfileResetJournal(attempt: journal.attempt)
        }
    }

    private func adoptionRequest(_ journal: Journal, locks: LockSet) throws -> AdoptionRequest {
        guard let head = journal.successorHouseholdHead, let directory = journal.successorDirectory,
              journal.householdCommitted, journal.oldHouseholdRetired,
              journal.profiles.allSatisfy(\.oldRetired) else { throw ResetError.corruptJournal }
        return AdoptionRequest(attempt: journal.attempt, expectedOldHouseholdKey: journal.oldHouseholdKey,
                               householdKey: journal.newHouseholdKey,
                               committedHead: head, directory: directory, locks: locks)
    }

    private func plannerInput(_ journal: Journal) -> JSONValue {
        .object([
            "directory": journal.directory,
            "fence": .object([
                "generation": .number(Double(journal.fence.generation)),
                "head": .string(journal.fence.head),
            ]),
            "profiles": .array(journal.profiles.map { profile in
                .object([
                    "profile": .string(profile.profile),
                    "oldKey": .string(profile.oldKey.base64EncodedString()),
                    "newKey": .string(profile.newKey.base64EncodedString()),
                    "oldVersion": .number(Double(profile.oldVersion)),
                    "newVersion": .number(Double(profile.newVersion)),
                    "copiedHead": profile.copiedHead.map(JSONValue.string) ?? .null,
                    "verified": .bool(profile.verified),
                    "oldRetired": .bool(profile.oldRetired),
                ])
            }),
            "householdCommitted": .bool(journal.householdCommitted),
            "oldHouseholdRetired": .bool(journal.oldHouseholdRetired),
        ])
    }

    private func successorDirectory(_ journal: Journal) throws -> JSONValue {
        var candidate = journal.directory
        for evidence in journal.profiles {
            guard evidence.verified, evidence.copiedHead != nil else { throw ResetError.corruptJournal }
            do {
                candidate = try SyncCore.profilesRotateLibrary(
                    candidate, profile: evidence.profile, keyVersion: evidence.newVersion,
                    key: evidence.newKey.base64EncodedString(), at: journal.resetStamp
                )
            } catch { throw ResetError.invalidDirectory }
        }
        do {
            let canonical = try SyncCore.profilesValidate(candidate)
            let projection = try ProfileDirectory.read(canonical)
            guard projection.liveEntries.count == journal.profiles.count,
                  journal.profiles.allSatisfy({ evidence in
                      projection.liveEntry(id: .init(rawValue: evidence.profile))?.library
                          == .init(keyVersion: evidence.newVersion, key: evidence.newKey)
                  }) else { throw ResetError.invalidDirectory }
            return canonical
        } catch { throw ResetError.invalidDirectory }
    }

    private func lockRequest(_ journal: Journal) -> LockRequest {
        LockRequest(
            attempt: journal.attempt, fence: journal.fence,
            household: .init(libraryID: Self.libraryID(journal.oldHouseholdKey), key: journal.oldHouseholdKey,
                             successorID: Self.libraryID(journal.newHouseholdKey)),
            profiles: Dictionary(uniqueKeysWithValues: journal.profiles.map {
                ($0.profile, LockedLibrary(libraryID: $0.oldLibraryID, key: $0.oldKey,
                                           successorID: $0.newLibraryID))
            })
        )
    }

    private func validate(_ locks: LockSet, for journal: Journal) throws {
        let expected = lockRequest(journal)
        guard locks.attempt == journal.attempt,
              locks.household.libraryID == expected.household.libraryID,
              !locks.household.value.isEmpty,
              Set(locks.profiles.keys) == Set(expected.profiles.keys),
              Set(locks.profiles.values.map(\.value) + [locks.household.value]).count == locks.profiles.count + 1,
              locks.profiles.allSatisfy({ id, handle in
                  handle.libraryID == expected.profiles[id]?.libraryID && !handle.value.isEmpty
              }) else { throw ResetError.invalidLocks }
    }

    // This is one cross-field trust-boundary validation, so keeping its invariants together is intentional.
    // swiftlint:disable:next cyclomatic_complexity
    private func validate(_ journal: Journal) throws {
        guard journal.schema == Self.journalSchema,
              ProfilesRuntime.validAttempt(journal.attempt),
              journal.oldHouseholdKey.count == 32, journal.newHouseholdKey.count == 32,
              journal.oldHouseholdKey != journal.newHouseholdKey else { throw ResetError.corruptJournal }
        try journal.fence.validate()
        let directory: ProfileDirectory
        do { directory = try ProfileDirectory.read(journal.directory) } catch { throw ResetError.corruptJournal }
        let previousStamp: WireStamp
        do { previousStamp = try Self.latestStamp(journal.directory) } catch { throw ResetError.corruptJournal }
        guard journal.resetStamp > previousStamp,
              journal.resetStamp.d == String(Self.libraryID(journal.oldHouseholdKey).prefix(16)) else {
            throw ResetError.corruptJournal
        }
        let live = directory.liveEntries
        guard journal.profiles.map(\.profile) == journal.profiles.map(\.profile).sorted(),
              Set(journal.profiles.map(\.profile)).count == journal.profiles.count,
              Set(journal.profiles.map(\.profile)) == Set(live.map(\.id.rawValue)),
              journal.profiles.allSatisfy({ evidence in
                  guard let entry = directory.liveEntry(id: .init(rawValue: evidence.profile)) else { return false }
                  return evidence.oldKey.count == 32 && evidence.newKey.count == 32
                      && entry.library.key == evidence.oldKey
                      && entry.library.keyVersion == evidence.oldVersion
                      && evidence.newVersion == evidence.oldVersion + 1
                      && evidence.verified == (evidence.copiedHead != nil)
                      && (evidence.copiedHead.map(ProfilesRuntime.validDigest) ?? true)
              }) else { throw ResetError.corruptJournal }
        let allOldKeys = journal.profiles.map(\.oldKey) + [journal.oldHouseholdKey]
        let oldKeys = Set(allOldKeys)
        let newKeys = journal.profiles.map(\.newKey) + [journal.newHouseholdKey]
        guard oldKeys.count == allOldKeys.count,
              Set(newKeys).count == newKeys.count, oldKeys.isDisjoint(with: newKeys) else {
            throw ResetError.corruptJournal
        }
        guard !journal.oldHouseholdRetired || journal.householdCommitted,
              !journal.profiles.contains(where: { $0.oldRetired }) || journal.householdCommitted,
              !journal.householdCommitted || journal.profiles.allSatisfy(\.verified),
              journal.successorDirectory == nil || journal.profiles.allSatisfy(\.verified),
              !journal.householdCommitted || journal.successorDirectory != nil,
              (journal.successorHouseholdHead != nil) == journal.householdCommitted,
              journal.successorHouseholdHead.map(ProfilesRuntime.validDigest) ?? true else {
            throw ResetError.corruptJournal
        }
        if let locks = journal.locks { try validate(locks, for: journal) }
        if let successor = journal.successorDirectory {
            guard (try? successorDirectory(journal)) == successor else { throw ResetError.corruptJournal }
        }
        guard Self.validPhase(journal) else { throw ResetError.corruptJournal }
        do { _ = try SyncCore.profilesResetNext(plannerInput(journal)) } catch {
            throw ResetError.corruptJournal
        }
    }

    private static func validPhase(_ journal: Journal) -> Bool {
        switch (journal.phase, journal.pending) {
        case (.prepared, nil): journal.locks == nil
        case (.locked, nil): journal.locks != nil && !journal.householdCommitted
        case (.movingProfiles, .moveProfile?): journal.locks != nil && !journal.householdCommitted
        case (.publishingHousehold, .publishHousehold?): journal.successorDirectory != nil
        case (.commitUnknown, .verifyHousehold?): journal.successorDirectory != nil
        case (.retiringOld, nil), (.retiringOld, .retireProfile?), (.retiringOld, .retireHousehold?):
            journal.householdCommitted
        case (.adopting, .adoptSuccessor?), (.adopting, .verifyAdoption?):
            journal.householdCommitted && journal.oldHouseholdRetired
                && journal.profiles.allSatisfy(\.oldRetired)
        case (.complete, nil):
            journal.householdCommitted && journal.oldHouseholdRetired
                && journal.profiles.allSatisfy(\.oldRetired)
        default: false
        }
    }

    private static func status(_ journal: Journal) -> Status {
        Status(phase: journal.phase, verifiedProfiles: journal.profiles.filter(\.verified).count,
               profileCount: journal.profiles.count)
    }

    private static func libraryID(_ key: Data) -> String {
        LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id
    }

    private static func latestStamp(_ directory: JSONValue) throws -> WireStamp {
        guard let profiles = directory.object?["profiles"]?.object else { throw ResetError.invalidDirectory }
        var latest = WireStamp.zero
        for entry in profiles.values {
            guard let fields = entry.object else { throw ResetError.invalidDirectory }
            for name in ["display", "library", "policy", "deleted"] {
                guard let at = fields[name]?.object?["at"] else { throw ResetError.invalidDirectory }
                let stamp: WireStamp
                do { stamp = try JSONDecoder().decode(WireStamp.self, from: JSONEncoder().encode(at)) } catch {
                    throw ResetError.invalidDirectory
                }
                if stamp > latest { latest = stamp }
            }
        }
        return latest
    }
}
// swiftlint:enable file_length type_body_length
