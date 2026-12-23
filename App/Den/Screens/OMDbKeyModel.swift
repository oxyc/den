import DenKit
import Foundation
import Observation

/// Validates + stores the BYO OMDb key. OMDb powers the IMDb / Rotten Tomatoes / Metacritic ratings on the detail
/// page; with a key den-edge can look up a title nobody has opened yet, and without one the ratings it already keeps
/// still show. The key lives in the Keychain (CC-07); `AppModel.reloadRatings()` applies it in place, no relaunch.
@MainActor
@Observable
final class OMDbKeyModel {
    enum Phase: Equatable { case idle, validating, valid, invalid(String) }
    private(set) var phase: Phase = .idle
    var key: String
    /// Called after a valid key is stored — the screen rebuilds the ratings provider in place.
    var onSaved: (() -> Void)?

    private let http: any HTTPClient
    private let secure: any SecureStore

    init(http: any HTTPClient, secure: any SecureStore = AppSecrets.secureStore, current: String = AppSecrets.omdbAPIKey) {
        self.http = http
        self.secure = secure
        self.key = current
    }

    /// Validates the key against OMDb (a real request, asked through den-edge) and stores it on success.
    func save(lease: ValidatedKeySaveOwner.Lease) async {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { phase = .invalid("Enter your OMDb key."); return }
        phase = .validating
        do {
            try await RatingsClient(httpClient: http, baseURL: DenEdge.baseURL()).check(key: trimmed)
            guard lease.isCurrent(fieldValue: key, credential: .omdb) else { return }
            guard secure.set(trimmed, for: .omdbAPIKey) else {
                phase = .invalid("Den couldn’t save this key in Keychain. Your previous key is unchanged; try again.")
                return
            }
            guard lease.isCurrent(fieldValue: key, credential: .omdb) else { return }
            phase = .valid
            guard lease.isCurrent(fieldValue: key, credential: .omdb) else { return }
            onSaved?()
        } catch RatingsError.http(let code) where code == 401 || code == 403 {
            guard lease.isCurrent(fieldValue: key, credential: .omdb) else { return }
            phase = .invalid("OMDb didn't accept this key.")
        } catch {
            guard lease.isCurrent(fieldValue: key, credential: .omdb) else { return }
            phase = .invalid(DenErrorCopy.message(for: error))
        }
    }

    func retireAttempt() {
        if phase == .validating { phase = .idle }
    }
}
