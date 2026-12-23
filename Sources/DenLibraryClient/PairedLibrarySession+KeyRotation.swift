import CryptoKit
import DenKit
import Foundation
import Observation

extension PairedLibrarySession {
    /// Owner-only recovery capability. The underlying household key remains private to this session and the
    /// service returns only display-safe status, a one-time code ceremony, or an opaque redemption handle.
    public func recoveryCodes() -> RecoveryCodeService? {
        guard status == .ready, canManageDevices, !libraryKeyRotationInProgress else { return nil }
        return recoveryCodeService
    }

    /// Opaque, non-secret identity for the exact Owner authority backing recovery administration. Presentation uses
    /// it only to discard an unconfirmed ceremony as soon as a profile switch or session generation invalidates it.
    public var recoveryAuthorizationID: String? { currentAuthorityToken }

    /// A process-wide route probe can observe compatibility before this session exists. Accept it only for the exact
    /// household this runtime owns, then use the control log's durable latch and normal retirement observer.
    public func rememberUpdateRequired(_ minimum: Int?, for expectedLibraryID: String) async {
        guard active, namespaceID == expectedLibraryID else { return }
        await controlSync.rememberUpdateRequired(minimum)
    }

    func rememberUpdateRequired(
        _ minimum: Int?, for expectedLibraryID: String, rotationAuthority expectedAuthority: String
    ) async {
        guard active, namespaceID == expectedLibraryID,
              expectedAuthority == legacyRotationPromotionAuthority else { return }
        await controlSync.rememberUpdateRequired(minimum)
    }

    /// A scratch move log is authorized by the exact installed household and session generation that admitted it.
    /// The destination key is deliberately absent: it has not become this session's authority yet.
    var legacyRotationPromotionAuthority: String { "\(generation):\(namespaceID)" }

    // The topology/result switches are the auditable fail-closed state machines.
    // swiftlint:disable cyclomatic_complexity
    /// Starts a key rotation only from a fresh authenticated topology observation. A profile household additionally
    /// requires the active Owner entry and its freshly observed PIN; malformed or changing topology never falls back
    /// to the destructive legacy path.
    public func rotateHouseholdKey(ownerPIN: String? = nil) async -> LibraryKeyRotationResult {
        guard active, !libraryKeyRotationInProgress,
              status == .ready, canManageDevices else { return .unavailable }
        switch secureStore.read(.kidProfileCreationJournal) {
        case .value: return .kidCreationPending
        case .failed: return .unavailable
        case .missing: break
        }
        guard !libraryKeyRotationInProgress, !isSelectingProfile, !controlPassInProgress else { return .busy }
        refreshLibraryKeyRotationRecovery()
        switch libraryKeyRotationRecovery {
        case .none: break
        case .interruptedLegacy, .interruptedProfile: return .recoveryRequired
        case .heldSuccessor: return .heldSuccessor
        case .unavailable: return .unavailable
        }
        return await withLibraryKeyRotation { expected in
            // Flush the exact active activity projection before the first destructive remote write. Once this
            // returns, app presentation is frozen by MobileAppState and scheduling remains suppressed until outcome.
            guard await flushActivityForKeyRotation(started: expected) else { return .unavailable }
            guard current(expected), status == .ready, canManageDevices else { return .authorityLost }
            let (result, observation) = await synchronizeControl(expected: expected)
            guard current(expected), status == .ready, canManageDevices else { return .authorityLost }
            guard case .completed = result, let observation else { return .unavailable }
            switch observation.state {
            case .absent:
                guard activeProfile == nil, profileRuntime == nil, profileChoices.isEmpty,
                      library === activityModel else { return .authorityLost }
                freezeActivityForKeyRotation()
                return await rotateLegacyHousehold()
            case .valid:
                guard activeProfile?.role == .owner, validateActiveAuthority(observation) else {
                    return .authorityLost
                }
                guard let ownerPIN, !ownerPIN.isEmpty else { return .incorrectPIN }
                guard householdSettings.verifyOwnerPIN(ownerPIN) == .matches else { return .incorrectPIN }
                freezeActivityForKeyRotation()
                return await runProfileKeyReset(resumeOnly: false)
            case .invalid:
                return .unavailable
            }
        }
    }

    /// Continues durable work after launch. Once a journal exists, dismissing presentation does not abort it; callers
    /// may invoke this again until the journal is cleared or an explicit held-successor decision is required.
    public func finishInterruptedHouseholdKeyRotation(ownerPIN: String? = nil) async
        -> LibraryKeyRotationResult {
        guard active else { return .unavailable }
        guard !libraryKeyRotationInProgress, !isSelectingProfile, !controlPassInProgress else { return .busy }
        refreshLibraryKeyRotationRecovery()
        let recovery = libraryKeyRotationRecovery
        if recovery == .interruptedLegacy || hasLocalProfileKeyRotationJournal {
            return await resumeSavedHouseholdKeyRotation()
        }
        guard status == .ready, canManageDevices else { return .unavailable }
        guard recovery != .none else { return .cancelled }
        guard recovery != .heldSuccessor else { return .heldSuccessor }
        guard recovery != .unavailable else { return .unavailable }
        return await withLibraryKeyRotation { expected in
            let (result, observation) = await synchronizeControl(expected: expected)
            guard current(expected), status == .ready, canManageDevices else { return .authorityLost }
            guard case .completed = result, let observation else { return .unavailable }
            switch recovery {
            case .interruptedLegacy:
                guard case .absent = observation.state, activeProfile == nil, profileRuntime == nil else {
                    return .authorityLost
                }
                return await settleLegacyRotation()
            case .interruptedProfile:
                guard case .valid = observation.state, activeProfile?.role == .owner,
                      validateActiveAuthority(observation) else { return .authorityLost }
                guard let ownerPIN, !ownerPIN.isEmpty,
                      householdSettings.verifyOwnerPIN(ownerPIN) == .matches else { return .incorrectPIN }
                return await runProfileKeyReset(resumeOnly: true)
            case .none, .heldSuccessor, .unavailable:
                return .unavailable
            }
        }
    }
    // swiftlint:enable cyclomatic_complexity

    /// Resumes only this installation's durable transaction capability. It deliberately does not require the old
    /// library to remain live: after retirement the journal may be the sole route to the successor. A profile journal
    /// was created only after fresh Owner/PIN authorization, so replay never asks an already-retired old key to prove
    /// that authorization again.
    public func resumeSavedHouseholdKeyRotation() async -> LibraryKeyRotationResult {
        guard active, !libraryKeyRotationInProgress else { return .busy }
        refreshLibraryKeyRotationRecovery()
        switch libraryKeyRotationRecovery {
        case .interruptedLegacy:
            return await withLibraryKeyRotation { _ in await settleLegacyRotation() }
        case .interruptedProfile where hasLocalProfileKeyRotationJournal:
            return await withLibraryKeyRotation { _ in await resumeLocalProfileKeyReset() }
        case .heldSuccessor:
            return .heldSuccessor
        case .none:
            return .cancelled
        case .interruptedProfile, .unavailable:
            return .unavailable
        }
    }

    /// Re-reads protected journal storage, for example after first unlock. No remote mutation is attempted.
    public func refreshHouseholdKeyRotationRecovery() {
        refreshLibraryKeyRotationRecovery()
    }

    /// Takes up the newest ambiguous legacy successor only after the person explicitly confirms this device made it.
    public func adoptHeldHouseholdKeyRotation() async -> LibraryKeyRotationResult {
        guard active else { return .unavailable }
        guard !libraryKeyRotationInProgress else { return .busy }
        refreshLibraryKeyRotationRecovery()
        guard libraryKeyRotationRecovery == .heldSuccessor else { return .cancelled }
        return await withLibraryKeyRotation { _ in
            switch await legacyRotationCoordinator.adoptLatestHeld() {
            case .adopted:
                return .reset
            case .noWork:
                return .cancelled
            case .failed:
                return .unavailable
            }
        }
    }

    func makeRecoveryKeeper() -> RecoveryKeeper? {
        guard status == .ready, canManageDevices, let log = controlSync.openLog() else { return nil }
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        return RecoveryKeeper(
            rows: log,
            client: RecoveryClient(http: administrationHTTP, baseURL: administrationEdgeURL, keys: keys),
            libraryID: keys.id,
            device: localDeviceID
        )
    }

    private func withLibraryKeyRotation(
        _ operation: (UInt64) async -> LibraryKeyRotationResult
    ) async -> LibraryKeyRotationResult {
        guard let claim = await HouseholdProfileOperationGate.claim(
            householdID: namespaceID, secureStore: secureStore
        ) else { return .busy }
        let result = await withClaimedLibraryKeyRotation(operation)
        await HouseholdProfileOperationGate.release(claim)
        return result
    }

    private func withClaimedLibraryKeyRotation(
        _ operation: (UInt64) async -> LibraryKeyRotationResult
    ) async -> LibraryKeyRotationResult {
        libraryKeyRotationInProgress = true
        syncRequested = false
        let previousSync = scheduledSync
        previousSync?.cancel()
        await previousSync?.value
        scheduledSync = nil
        scheduledSyncID = nil
        let expected = generation
        let result = await operation(expected)
        libraryKeyRotationInProgress = false
        refreshLibraryKeyRotationRecovery()
        if !sessionWasReplaced(), active { await start() }
        if syncRequested { schedule(immediate: true) }
        return result
    }

    private func freezeActivityForKeyRotation() {
        if profileRuntime != nil {
            closeProfileActivity(using: nil, status: .unavailable)
        } else {
            closeActivity(as: .unavailable)
        }
    }

    private func rotateLegacyHousehold() async -> LibraryKeyRotationResult {
        let old = householdKey.base64EncodedString()
        let successor = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString()
        let moved = await legacyRotationCoordinator.move(from: old, to: successor, joining: false)
        if moved, sessionWasReplaced() { return .reset }
        refreshLibraryKeyRotationRecovery()
        if libraryKeyRotationRecovery == .heldSuccessor { return .heldSuccessor }
        if libraryKeyRotationRecovery == .interruptedLegacy { return .recoveryRequired }
        return .unavailable
    }

    private func settleLegacyRotation() async -> LibraryKeyRotationResult {
        switch await legacyRotationCoordinator.settlePending() {
        case .adopted:
            return .reset
        case .held:
            return .heldSuccessor
        case .noWork, .resolvedWithoutAdoption:
            return .cancelled
        case .stillPending:
            return .recoveryRequired
        case .failed:
            return .unavailable
        }
    }

    private func runProfileKeyReset(resumeOnly: Bool) async -> LibraryKeyRotationResult {
        let service = ProfileKeyResetService(
            http: administrationHTTP, edgeURL: administrationEdgeURL,
            householdKey: householdKey, device: localDeviceID,
            journalStore: secureStore, householdKeys: rotationKeyStore()
        )
        do {
            if resumeOnly {
                if try await service.resume() {
                    return .reset
                }
                switch try await service.recover() {
                case .rolledBack, .aborted:
                    await clearRemoteProfileKeyRotationMarker()
                    return .cancelled
                case .retired(let adopted):
                    return adopted ? .reset : .anotherDeviceMustFinish
                }
            }
            try await service.reset()
            return .reset
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await controlSync.rememberUpdateRequired(minimum)
            return .unavailable
        } catch ProfileKeyResetService.Failure.anotherDeviceMustFinish {
            return .anotherDeviceMustFinish
        } catch ProfileKeyResetService.Failure.aborted {
            return .cancelled
        } catch ProfileKeyResetService.Failure.recoveryInProgress {
            return .recoveryRequired
        } catch ProfileKeyResetService.Failure.stalled {
            return .recoveryRequired
        } catch {
            DenLog.shared.error(.library, "mobile household key rotation did not finish: \(DenLog.errorClass(error))")
            return .unavailable
        }
    }

    private func resumeLocalProfileKeyReset() async -> LibraryKeyRotationResult {
        let service = ProfileKeyResetService(
            http: administrationHTTP, edgeURL: administrationEdgeURL,
            householdKey: householdKey, device: localDeviceID,
            journalStore: secureStore, householdKeys: rotationKeyStore()
        )
        do {
            guard try await service.resume() else { return .cancelled }
            return .reset
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await controlSync.rememberUpdateRequired(minimum)
            return .unavailable
        } catch ProfileKeyResetService.Failure.anotherDeviceMustFinish {
            return .anotherDeviceMustFinish
        } catch ProfileKeyResetService.Failure.stalled {
            return .recoveryRequired
        } catch {
            DenLog.shared.error(.library, "mobile saved profile key rotation did not finish: \(DenLog.errorClass(error))")
            return .unavailable
        }
    }

    func rotationKeyStore() -> HouseholdSessionRotationKeyStore {
        HouseholdSessionRotationKeyStore(store: householdSessionStore, expectedSession: householdSession)
    }

    private func clearRemoteProfileKeyRotationMarker() async {
        do {
            try await controlSync.openLog()?.clearProfileSetupInProgress()
            remoteProfileKeyRotationInProgress = false
            refreshLibraryKeyRotationRecovery()
        } catch {
            remoteProfileKeyRotationInProgress = true
            refreshLibraryKeyRotationRecovery()
            DenLog.shared.error(.library, "mobile profile reset recovery finished but its local marker remains")
        }
    }

    private func sessionWasReplaced() -> Bool {
        guard case .session(let current) = householdSessionStore.load(),
              current != householdSession, current.libraryKey != householdKey,
              current.origin == .rotatedOnDevice else { return false }
        return true
    }

    var hasLocalProfileKeyRotationJournal: Bool {
        if case .value = secureStore.read(.profileKeyResetJournal) { return true }
        return false
    }

    func refreshLibraryKeyRotationRecovery() {
        switch secureStore.read(.profileKeyResetJournal) {
        case .value:
            libraryKeyRotationRecovery = .interruptedProfile
            return
        case .failed:
            libraryKeyRotationRecovery = .unavailable
            return
        case .missing:
            break
        }
        let journal = LegacyLibraryMoveJournal(secure: secureStore)
        switch journal.pendingState() {
        case .value:
            libraryKeyRotationRecovery = .interruptedLegacy
            return
        case .unreadable:
            libraryKeyRotationRecovery = .unavailable
            return
        case .missing:
            break
        }
        switch journal.heldState() {
        case .value(let moves) where !moves.isEmpty:
            libraryKeyRotationRecovery = .heldSuccessor
        case .unreadable:
            libraryKeyRotationRecovery = .unavailable
        case .missing, .value:
            libraryKeyRotationRecovery = remoteProfileKeyRotationInProgress ? .interruptedProfile : .none
        }
    }
}
