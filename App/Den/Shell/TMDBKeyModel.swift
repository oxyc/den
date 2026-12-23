import DenKit
import Foundation
import Observation

/// Validates + stores the BYO TMDB key (M5-09). The empty-states tell the user to "add your
/// TMDB key in Settings" — this is where they do it. The key lives in the Keychain (CC-07);
/// it's applied on next launch (read by `AppModel` at init).
@MainActor
@Observable
final class TMDBKeyModel {
    enum Phase: Equatable { case idle, validating, valid, invalid(String) }
    private(set) var phase: Phase = .idle
    var key: String
    /// Called after a valid key is stored (UX-03) — the screen reloads discovery in place, so the
    /// user doesn't have to relaunch.
    var onSaved: (() -> Void)?

    private let http: any HTTPClient
    private let secure: any SecureStore

    init(http: any HTTPClient, secure: any SecureStore = AppSecrets.secureStore, current: String = AppSecrets.tmdbAPIKey) {
        self.http = http
        self.secure = secure
        self.key = current
    }

    /// Validates the key against TMDB (a real request) and stores it on success.
    func save(lease: ValidatedKeySaveOwner.Lease) async {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { phase = .invalid("Enter your TMDB key."); return }
        phase = .validating
        do {
            _ = try await TMDBClient(httpClient: http, apiKey: trimmed).movies(.popular, page: 1)
            guard lease.isCurrent(fieldValue: key, credential: .tmdb) else { return }
            guard secure.set(trimmed, for: .tmdbAPIKey) else {
                phase = .invalid("Den couldn’t save this key in Keychain. Your previous key is unchanged; try again.")
                return
            }
            guard lease.isCurrent(fieldValue: key, credential: .tmdb) else { return }
            phase = .valid
            guard lease.isCurrent(fieldValue: key, credential: .tmdb) else { return }
            onSaved?()
        } catch {
            guard lease.isCurrent(fieldValue: key, credential: .tmdb) else { return }
            // Surface the real reason (rejected key vs offline vs timeout), not a fixed string.
            phase = .invalid(DenErrorCopy.message(for: error))
        }
    }

    func retireAttempt() {
        if phase == .validating { phase = .idle }
    }
}
