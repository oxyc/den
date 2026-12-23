import CryptoKit
import DenKit
import Foundation

/// The compound key reset of a profile household (den-spec profiles-v1 §9, §9.1): the household and every live
/// persistent profile move to new keys as one fenced operation. The legacy one-library `rekey()` refuses a profile
/// household (#277); `AppModel.resetProfileHouseholdKey(pin:)` reaches this only behind the profiles activation gate
/// and a fresh Owner PIN.
extension LibraryLogSync {
    enum ProfileResetOutcome: Equatable {
        /// Every old library is retired and the successor household key is installed.
        case reset
        /// The reset was released before it committed (or rolled back): nothing moved, try again.
        case cancelled
        /// Retirement began on another device, which alone holds the successor key.
        case anotherDeviceMustFinish
        case busy
        case failed
    }

    /// Starts a compound reset, or resumes the journaled one (the journal holds the keys, so it is resumed rather
    /// than replaced). The journal-less recovery takeover is `finishInterruptedProfileReset()`.
    func rekeyProfileHousehold() async -> ProfileResetOutcome {
        await runProfileReset { service in
            try await service.reset()
            return .reset
        }
    }

    /// An interrupted reset: this device resumes its own journal, or, with none, takes the lock over (§9.1 recovery)
    /// and rolls the reset back or aborts it. A reset already past its retirement door can only be finished by a
    /// device that holds the successor key.
    func finishInterruptedProfileReset() async -> ProfileResetOutcome {
        await runProfileReset { service in
            if try await service.resume() { return .reset }
            switch try await service.recover() {
            case .retired(let adopted): return adopted ? .reset : .anotherDeviceMustFinish
            case .rolledBack, .aborted: return .cancelled
            }
        }
    }

    private func runProfileReset(_ body: (ProfileKeyResetService) async throws -> ProfileResetOutcome) async
        -> ProfileResetOutcome {
        guard managesHouseholdKeyLifecycle, !isMoving, statePath != nil,
              case .value(let stored) = secure.read(.libraryKey), let key = Data(base64Encoded: stored),
              key.count == 32 else { return .failed }
        let householdID = LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id
        guard let claim = await HouseholdProfileOperationGate.claim(
            householdID: householdID, secureStore: secure
        ) else { return .busy }
        let result = await runClaimedProfileReset(
            key: key, authorityGeneration: compatibilityAuthorityGeneration, body: body
        )
        await HouseholdProfileOperationGate.release(claim)
        return result
    }

    private func runClaimedProfileReset(
        key: Data, authorityGeneration: UInt64,
        body: (ProfileKeyResetService) async throws -> ProfileResetOutcome
    ) async -> ProfileResetOutcome {
        isMoving = true
        defer { isMoving = false }
        await sync()
        let service = ProfileKeyResetService(http: http, edgeURL: DenEdge.baseURL(), householdKey: key,
                                             device: deviceID, secure: secure)
        do {
            let outcome = try await body(service)
            await sync()
            if outcome == .reset {
                onKeyReset?()
                DenLog.shared.info(.library, "profile household moved to new keys")
            }
            return outcome
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            let refused = LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id
            await rememberUpdateRequired(minimum, for: refused, generation: authorityGeneration)
            return .failed
        } catch ProfileKeyResetService.Failure.anotherDeviceMustFinish {
            DenLog.shared.notice(.library, "profile key reset: another device must finish the reset")
            return .anotherDeviceMustFinish
        } catch ProfileKeyResetService.Failure.aborted(let reason) {
            DenLog.shared.notice(.library, "profile key reset released before it committed: \(reason)")
            return .cancelled
        } catch {
            DenLog.shared.error(.library, "profile key reset did not finish; it resumes from its journal: \(error)")
            return .failed
        }
    }
}
