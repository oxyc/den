import DenKit
import Foundation

/// Durable authenticated access to a household library: a complete pairing handover, a recovery-code key, or a
/// successor key rotated on this device. Persisting one encoded value makes adoption atomic across termination.
public struct HouseholdSession: Equatable, Sendable, Codable {
    public struct PairingOrigin: Equatable, Sendable {
        public let host: String
        public let hostDeviceID: String?
        public let linkKey: Data
    }

    public enum Origin: Equatable, Sendable {
        case paired(PairingOrigin)
        /// A recovery code opens the encrypted household library directly. It does not manufacture a TV link;
        /// playback targets continue to come from the authenticated `set:devices` directory.
        case recovered
        /// This device adopted a successor household key after a completed library-key rotation. Old TV-link
        /// provenance is deliberately discarded because it was authenticated by the retired household key.
        case rotatedOnDevice
    }

    public let origin: Origin
    public let libraryKey: Data

    public var pairedHost: String? {
        guard case .paired(let pairing) = origin else { return nil }
        return pairing.host
    }

    public var hostDeviceID: String? {
        guard case .paired(let pairing) = origin else { return nil }
        return pairing.hostDeviceID
    }

    public var inboxCredential: String? {
        guard case .paired(let pairing) = origin else { return nil }
        return Pairing.linkCredential(pairing.linkKey)
    }

    public init?(host: String, hostDeviceID: String?, linkKey: Data, libraryKey: Data) {
        let host = Pairing.cleanLabel(host)
        guard !host.isEmpty, hostDeviceID.map(Pairing.isStampDeviceID) ?? true,
              linkKey.count == 32, libraryKey.count == 32 else { return nil }
        origin = .paired(PairingOrigin(host: host, hostDeviceID: hostDeviceID, linkKey: linkKey))
        self.libraryKey = libraryKey
    }

    public init?(recoveredLibraryKey libraryKey: Data) {
        guard libraryKey.count == 32 else { return nil }
        origin = .recovered
        self.libraryKey = libraryKey
    }

    public init?(rotatedLibraryKey libraryKey: Data) {
        guard libraryKey.count == 32 else { return nil }
        origin = .rotatedOnDevice
        self.libraryKey = libraryKey
    }

    public init?(handover: Pairing.Handover) {
        self.init(host: handover.host, hostDeviceID: handover.hostDeviceId,
                  linkKey: handover.linkKey, libraryKey: handover.libraryKey)
    }

    private enum CodingKeys: String, CodingKey { case version, origin, host, hostDeviceID, linkKey, libraryKey }
    private enum EncodedOrigin: String, Codable { case paired, recovered, rotatedOnDevice }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .version)
        let libraryKey = try values.decode(Data.self, forKey: .libraryKey)
        let session: HouseholdSession?
        switch version {
        case 1:
            session = HouseholdSession(
                host: try values.decode(String.self, forKey: .host),
                hostDeviceID: try values.decodeIfPresent(String.self, forKey: .hostDeviceID),
                linkKey: try values.decode(Data.self, forKey: .linkKey), libraryKey: libraryKey
            )
        case 2, 3:
            let encodedOrigin = try values.decode(EncodedOrigin.self, forKey: .origin)
            guard version == 3 || encodedOrigin != .rotatedOnDevice else {
                throw DecodingError.dataCorruptedError(
                    forKey: .origin, in: values, debugDescription: "rotated access requires household session v3"
                )
            }
            switch encodedOrigin {
            case .paired:
                session = HouseholdSession(
                    host: try values.decode(String.self, forKey: .host),
                    hostDeviceID: try values.decodeIfPresent(String.self, forKey: .hostDeviceID),
                    linkKey: try values.decode(Data.self, forKey: .linkKey), libraryKey: libraryKey
                )
            case .recovered:
                guard !values.contains(.host), !values.contains(.hostDeviceID), !values.contains(.linkKey) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .origin, in: values, debugDescription: "recovered access cannot contain pairing keys"
                    )
                }
                session = HouseholdSession(recoveredLibraryKey: libraryKey)
            case .rotatedOnDevice:
                guard !values.contains(.host), !values.contains(.hostDeviceID), !values.contains(.linkKey) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .origin, in: values, debugDescription: "rotated access cannot contain pairing keys"
                    )
                }
                session = HouseholdSession(rotatedLibraryKey: libraryKey)
            }
        default:
            session = nil
        }
        guard let session else {
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: values, debugDescription: "invalid household session"
            )
        }
        self = session
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(3, forKey: .version)
        try values.encode(libraryKey, forKey: .libraryKey)
        switch origin {
        case .paired(let pairing):
            try values.encode(EncodedOrigin.paired, forKey: .origin)
            try values.encode(pairing.host, forKey: .host)
            try values.encodeIfPresent(pairing.hostDeviceID, forKey: .hostDeviceID)
            try values.encode(pairing.linkKey, forKey: .linkKey)
        case .recovered:
            try values.encode(EncodedOrigin.recovered, forKey: .origin)
        case .rotatedOnDevice:
            try values.encode(EncodedOrigin.rotatedOnDevice, forKey: .origin)
        }
    }
}

public enum HouseholdSessionLoad: Equatable, Sendable {
    case missing
    case session(HouseholdSession)
    case unavailable
    case corrupt
}

/// Device-only Keychain persistence for paired, recovered, or rotated household access. No secret reaches defaults.
public struct HouseholdSessionStore: Sendable {
    public enum Insert: Equatable, Sendable { case inserted, present, unavailable }
    public enum Replacement: Equatable, Sendable {
        /// The write was read back as the complete requested session.
        case replaced(HouseholdSession)
        /// The expected session is stale. The current session is returned so the caller can reconcile safely.
        case stale(HouseholdSession)
        case missing
        case unavailable
        case corrupt
        /// The secure-store write failed. Its immediate readback is included because the prior session may still be
        /// authoritative, or an implementation may have committed despite reporting failure.
        case writeFailed(readback: HouseholdSessionLoad)
    }

    private let secure: any SecureStore

    public init(secure: any SecureStore) { self.secure = secure }

    public func load() -> HouseholdSessionLoad {
        householdSessionStoreLock.withLock { loadUnlocked() }
    }

    private func loadUnlocked() -> HouseholdSessionLoad {
        switch secure.read(.mobileHouseholdSession) {
        case .missing: .missing
        case .failed: .unavailable
        case .value(let value):
            if let data = value.data(using: .utf8),
               let session = try? JSONDecoder().decode(HouseholdSession.self, from: data) {
                .session(session)
            } else {
                .corrupt
            }
        }
    }

    /// One Keychain update is the commit point. A failed update leaves the prior item as the authoritative session.
    @discardableResult
    public func save(_ session: HouseholdSession) -> Bool {
        householdSessionStoreLock.withLock {
            guard let value = encoded(session) else { return false }
            return secure.set(value, for: .mobileHouseholdSession)
        }
    }

    /// The single-writer commit used by pairing and recovery. A competing successful adoption is preserved.
    public func insertIfMissing(_ session: HouseholdSession) -> Insert {
        householdSessionStoreLock.withLock {
            guard let value = encoded(session) else { return .unavailable }
            return switch secure.insertIfMissing(value, for: .mobileHouseholdSession) {
            case .inserted: .inserted
            case .present: .present
            case .failed: .unavailable
            }
        }
    }

    /// Replaces exactly the session on which a key rotation was authorized. All mobile household-session operations
    /// share one process-wide critical section, so two in-process rotations cannot pass the expected-current check.
    /// The complete successor is then read back before success is reported. A caller must treat every other outcome
    /// as non-success and reconcile from the included/current secure state.
    public func replace(expected: HouseholdSession, with replacement: HouseholdSession) -> Replacement {
        householdSessionStoreLock.withLock {
            switch loadUnlocked() {
            case .session(let current) where current == expected: break
            case .session(let current): return .stale(current)
            case .missing: return .missing
            case .unavailable: return .unavailable
            case .corrupt: return .corrupt
            }
            guard let value = encoded(replacement), secure.set(value, for: .mobileHouseholdSession) else {
                return .writeFailed(readback: loadUnlocked())
            }
            let readback = loadUnlocked()
            guard case .session(let current) = readback, current == replacement else {
                return .writeFailed(readback: readback)
            }
            return .replaced(current)
        }
    }

    @discardableResult
    public func remove() -> Bool {
        householdSessionStoreLock.withLock { secure.set(nil, for: .mobileHouseholdSession) }
    }

    private func encoded(_ session: HouseholdSession) -> String? {
        guard let data = try? JSONEncoder().encode(session) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Keychain does not expose compare-and-swap updates. Serializing every mobile session operation supplies the needed
/// expected-current boundary inside this process; the post-write readback also refuses to claim an unobserved commit.
private let householdSessionStoreLock = NSLock()

/// Commits recovery-code access without inventing a pairing or exposing the recovered library key to UI code.
/// The secure item is atomically inserted at the commit point, so a pairing that completed while recovery was
/// deriving is not replaced even if another caller bypasses the application coordinator.
public struct HouseholdRecoveryAdopter: Sendable {
    public enum Outcome: Equatable, Sendable {
        case adopted(HouseholdSession)
        case sessionAlreadyPresent
        case sessionUnavailable
        case sessionCorrupt
        case differentHousehold
        case storageUnavailable
    }

    private let store: HouseholdSessionStore

    public init(store: HouseholdSessionStore) { self.store = store }

    public func adopt(_ redemption: RecoveryCodeService.Redemption) async -> Outcome {
        guard !Task.isCancelled else { return .storageUnavailable }
        if let blocked = blockedOutcome(store.load()) { return blocked }
        return await redemption.adopt { key in
            guard !Task.isCancelled else { return .storageUnavailable }
            if let blocked = blockedOutcome(store.load()) { return blocked }
            guard let session = HouseholdSession(recoveredLibraryKey: key) else { return .storageUnavailable }
            switch store.insertIfMissing(session) {
            case .inserted: return .adopted(session)
            case .present: return blockedOutcome(store.load()) ?? .sessionAlreadyPresent
            case .unavailable: return .storageUnavailable
            }
        }
    }

    private func blockedOutcome(_ load: HouseholdSessionLoad) -> Outcome? {
        switch load {
        case .missing: nil
        case .session: .sessionAlreadyPresent
        case .unavailable: .sessionUnavailable
        case .corrupt: .sessionCorrupt
        }
    }
}

public struct HouseholdJoiner: Sendable {
    public enum Outcome: Equatable, Sendable {
        case joined(HouseholdSession)
        case mistyped, expired, claimed, throttled, refused, storageUnavailable
        case sessionAlreadyPresent, sessionUnavailable, sessionCorrupt
    }

    private let join: @Sendable (String, String) async throws -> PairingClient.JoinOutcome
    private let store: HouseholdSessionStore

    public init(client: PairingClient, store: HouseholdSessionStore) {
        self.init(store: store) { code, label in try await client.join(code: code, label: label) }
    }

    /// Injection point for deterministic cross-client and persistence tests.
    public init(store: HouseholdSessionStore,
                join: @escaping @Sendable (String, String) async throws -> PairingClient.JoinOutcome) {
        self.store = store
        self.join = join
    }

    public func join(code: String, label: String) async throws -> Outcome {
        let initial = store.load()
        guard case .missing = initial else { return existingSessionOutcome(initial) }
        switch try await join(code, label) {
        case .joined(let handover):
            guard let session = HouseholdSession(handover: handover) else { return .storageUnavailable }
            // Pairing can wait for approval for minutes. Re-check at the commit point so a session that appeared,
            // became unreadable, or became unavailable while waiting is never replaced.
            let beforeCommit = store.load()
            guard case .missing = beforeCommit else { return existingSessionOutcome(beforeCommit) }
            return commit(session)
        case .mistyped: return .mistyped
        case .expired: return .expired
        case .claimed: return .claimed
        case .throttled: return .throttled
        case .failed: return .refused
        }
    }

    private func commit(_ session: HouseholdSession) -> Outcome {
        switch store.insertIfMissing(session) {
        case .inserted: .joined(session)
        case .present: existingSessionOutcome(store.load())
        case .unavailable: .storageUnavailable
        }
    }

    private func existingSessionOutcome(_ load: HouseholdSessionLoad) -> Outcome {
        switch load {
        case .missing: .storageUnavailable // The state changed between two reads; fail closed.
        case .session: .sessionAlreadyPresent
        case .unavailable: .sessionUnavailable
        case .corrupt: .sessionCorrupt
        }
    }
}
