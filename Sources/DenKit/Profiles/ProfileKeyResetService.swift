import Foundation

/// The one entry point to a compound profile key reset (den-spec profiles-v1 §9, §9.1) for the app: start or resume
/// the journaled reset, abort it before the successor commit, or recover a reset whose journal this device lost.
///
/// Dormant: every method is an explicit Owner action. The caller owns the fresh Owner PIN check and the activation
/// gate (`Feature.profiles`); nothing here reads either, and nothing constructs this type at launch.
public actor ProfileKeyResetService {
    public enum Failure: Error, Equatable, Sendable {
        /// The reset was released before the successor commit and its journal discarded; try again for new keys.
        case aborted(String)
        /// Another device's recovery owns the reset's lock and has not finished.
        case recoveryInProgress
        /// Recovery was refused: the reset is past the point a device without the successor key can touch. Another
        /// device must finish it.
        case anotherDeviceMustFinish
        /// The reset did not finish in the allowed number of steps; the journal is intact and resumes.
        case stalled
    }

    /// What a recovery did.
    public enum Recovery: Equatable, Sendable {
        case rolledBack
        case aborted
        /// Retired with proof of the successor key; `adopted` says whether that key is now this device's library key.
        case retired(adopted: Bool)
    }

    private let backend: ProfileKeyResetBackend
    private let householdKey: Data
    private let randomAttempt: @Sendable () -> String

    /// Far above the steps a reset takes (about six per profile plus a dozen), so only a stuck backend reaches it.
    private static let maximumSteps = 400

    public init(http: any HTTPClient, edgeURL: URL, householdKey: Data, device: String,
                secure: any SecureStore) {
        self.init(backend: ProfileKeyResetBackend(http: http, edgeURL: edgeURL, device: device, secure: secure),
                  householdKey: householdKey)
    }

    /// Builds a reset whose device-only journal and installed household credential have independent storage
    /// lifecycles. Mobile uses this to replace its complete session atomically; Apple TV's compatibility initializer
    /// above continues to use the `.libraryKey` Keychain item.
    public init(http: any HTTPClient, edgeURL: URL, householdKey: Data, device: String,
                journalStore: any SecureStore, householdKeys: any ProfileKeyResetHouseholdKeyStore) {
        self.init(backend: ProfileKeyResetBackend(http: http, edgeURL: edgeURL, device: device,
                                                  journalStore: journalStore, householdKeys: householdKeys),
                  householdKey: householdKey)
    }

    init(backend: ProfileKeyResetBackend, householdKey: Data,
         randomAttempt: @escaping @Sendable () -> String = {
             UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
         }) {
        self.backend = backend
        self.householdKey = householdKey
        self.randomAttempt = randomAttempt
    }

    /// Whether a reset is in flight on this device (a journal exists).
    public func isPending() async throws -> Bool {
        try await backend.loadProfileResetJournal() != nil
    }

    /// Starts a reset from a fresh authenticated household snapshot, or resumes the journaled one, and drives it to
    /// the end: every old library retired, the successor adopted, the journal erased.
    public func reset() async throws {
        let executor = ProfileKeyResetExecutor(io: backend)
        if try await executor.status() == nil {
            let household = try await backend.observeHousehold(key: householdKey)
            _ = try await map { try await executor.start(directory: household.directory, householdKey: householdKey,
                                                         fence: household.fence) }
        }
        try await drive(executor)
    }

    /// Resumes a journaled reset after a launch or a failure. False when there is none.
    @discardableResult
    public func resume() async throws -> Bool {
        let executor = ProfileKeyResetExecutor(io: backend)
        guard try await executor.status() != nil else { return false }
        try await drive(executor)
        return true
    }

    /// Owner abort: releases every lock and discards the journal while the successor has not committed.
    public func abort() async throws {
        let executor = ProfileKeyResetExecutor(io: backend)
        do { try await executor.abort() } catch let error as ProfileKeyResetExecutor.ResetError {
            throw Self.failure(error) ?? error
        }
    }

    /// Journal-less recovery (profiles-v1 §9.1). `successorKey` is the successor household key when this device can
    /// prove it holds one; without it a committed reset is rolled back and a retiring one is refused with
    /// `anotherDeviceMustFinish`.
    public func recover(successorKey: Data? = nil) async throws -> Recovery {
        do {
            switch try await backend.recover(householdKey: householdKey, attempt: randomAttempt(),
                                             successorKey: successorKey) {
            case .rolledBack: return .rolledBack
            case .aborted: return .aborted
            case .retired:
                guard let successorKey else { return .retired(adopted: false) }
                try await backend.installHouseholdKey(successorKey, replacing: householdKey)
                return .retired(adopted: true)
            }
        } catch ProfileKeyResetBackend.RecoveryError.anotherDeviceMustFinish {
            throw Failure.anotherDeviceMustFinish
        }
    }

    private func drive(_ executor: ProfileKeyResetExecutor) async throws {
        for _ in 0..<Self.maximumSteps {
            guard let status = try await map({ try await executor.resume() }) else { return }
            if status.phase == .complete { return }
        }
        throw Failure.stalled
    }

    private func map<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch let error as ProfileKeyResetExecutor.ResetError {
            throw Self.failure(error) ?? error
        }
    }

    private static func failure(_ error: ProfileKeyResetExecutor.ResetError) -> Failure? {
        switch error {
        case .aborted(let reason): .aborted(reason)
        case .recoveryInProgress: .recoveryInProgress
        default: nil
        }
    }
}
