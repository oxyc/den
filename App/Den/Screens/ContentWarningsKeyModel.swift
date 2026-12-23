import DenKit
import Foundation
import Observation

/// Validates + stores the BYO doesthedogdie.com key (CW-01). With it, den-edge can look up a title nobody has
/// opened yet; without it, the warnings den-edge already keeps still show. The key lives in the Keychain (CC-07);
/// `AppModel.reloadContentWarnings()` applies it in place, no relaunch.
@MainActor
@Observable
final class ContentWarningsKeyModel {
    enum Phase: Equatable { case idle, validating, valid, invalid(String) }
    private(set) var phase: Phase = .idle
    var key: String
    /// Called after a valid key is stored — the screen rebuilds the warnings provider in place.
    var onSaved: (() -> Void)?

    private let http: any HTTPClient
    private let secure: any SecureStore

    init(http: any HTTPClient, secure: any SecureStore = AppSecrets.secureStore, current: String = AppSecrets.doesTheDogDieKey) {
        self.http = http
        self.secure = secure
        self.key = current
    }

    /// Validates the key with a real doesthedogdie request, asked through den-edge, and stores it on success.
    func save(lease: ValidatedKeySaveOwner.Lease) async {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { phase = .invalid("Enter your doesthedogdie.com key."); return }
        phase = .validating
        do {
            try await DoesTheDogDieClient(httpClient: http, baseURL: DenEdge.baseURL()).check(key: trimmed)
        } catch DoesTheDogDieError.http(let code) where code == 401 || code == 403 {
            guard lease.isCurrent(fieldValue: key, credential: .contentWarnings) else { return }
            phase = .invalid("doesthedogdie didn't accept this key."); return
        } catch {
            guard lease.isCurrent(fieldValue: key, credential: .contentWarnings) else { return }
            phase = .invalid(DenErrorCopy.message(for: error)); return
        }
        guard lease.isCurrent(fieldValue: key, credential: .contentWarnings) else { return }
        guard secure.set(trimmed, for: .doesTheDogDieKey) else {
            phase = .invalid("Den couldn’t save this key in Keychain. Your previous key is unchanged; try again.")
            return
        }
        guard lease.isCurrent(fieldValue: key, credential: .contentWarnings) else { return }
        phase = .valid
        guard lease.isCurrent(fieldValue: key, credential: .contentWarnings) else { return }
        onSaved?()
    }

    func retireAttempt() {
        if phase == .validating { phase = .idle }
    }
}
