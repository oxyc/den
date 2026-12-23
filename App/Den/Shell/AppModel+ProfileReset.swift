import DenKit
import Foundation

/// The compound key reset of a profile household, behind the profiles activation gate (`Feature.profiles` enabled
/// by den-edge) and a fresh Owner PIN. Without the gate a profile household keeps the legacy reset's refusal (#277).
extension AppModel {
    /// Whether the compound reset may be offered: gate explicitly on, the Owner session, and a PIN to authorize it.
    var profileKeyResetAvailable: Bool {
        guard profileKeyResetAuthorized, let householdID = RouteResolver.libraryKeys()?.id else { return false }
        switch KidProfileCreationJournalProtection.evaluate(
            in: AppSecrets.secureStore, householdID: householdID
        ) {
        case .none, .foreign: return true
        case .owned, .unavailable: return false
        }
    }

    var profileKeyResetAuthorized: Bool {
        config.profileGate == .enabled && activeProfile.mode == .owner && parentalControls.hasPIN
    }

    var kidCreationBlocksProfileKeyReset: Bool {
        guard let householdID = RouteResolver.libraryKeys()?.id else { return true }
        switch KidProfileCreationJournalProtection.evaluate(
            in: AppSecrets.secureStore, householdID: householdID
        ) {
        case .none, .foreign: return false
        case .owned, .unavailable: return true
        }
    }

    func resetProfileHouseholdKey(pin: String) async -> LibraryLogSync.ProfileResetOutcome {
        guard profileKeyResetAvailable, parentalControls.verify(pin), let sync = librarySync else { return .failed }
        return await sync.rekeyProfileHousehold()
    }

    /// Finishes a reset another run left locked: resumes this device's journal or takes the lock over.
    func finishInterruptedProfileKeyReset(pin: String) async -> LibraryLogSync.ProfileResetOutcome {
        guard profileKeyResetAuthorized, parentalControls.verify(pin), let sync = librarySync else { return .failed }
        return await sync.finishInterruptedProfileReset()
    }
}
