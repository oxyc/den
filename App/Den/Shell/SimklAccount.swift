import DenKit
import Foundation
import Observation

/// Drives SIMKL PIN device auth (TRACK-01) and stores the token in the Keychain (CC-07). SIMKL access
/// tokens never expire, so there's no refresh — connect stores one token, disconnect clears it. The
/// client + secure store are injected so the flow is headless-testable.
@MainActor
@Observable
final class SimklAccount {
    enum Phase: Equatable {
        case idle
        case awaitingCode(userCode: String, url: String)
        /// A token is stored but no call has proven it works yet.
        case checking
        case connected
        /// A token is stored and SIMKL refused it.
        case unverified(String)
        case failed(String)
    }
    private(set) var phase: Phase

    private let client: SimklClient
    private let secure: any SecureStore
    private let pollInterval: TimeInterval

    private static let keychainReadFailure = "Den couldn’t read the saved SIMKL connection from Keychain. Try again."
    private static let keychainWriteFailure = "Den couldn’t save the SIMKL connection to Keychain. Try again."
    private static let keychainDeleteFailure = "Den couldn’t remove the saved SIMKL connection from Keychain. Try again."

    /// Derived from `phase` (tracked) so the Settings row re-renders on connect/disconnect.
    var isConnected: Bool { phase == .connected }
    /// Watchlist removals the library's removals latch holds until a person approves them (v4 §9).
    var heldRemovals = HeldRemovals()

    /// What Settings should say — derived from `phase` so the row can never claim a connection that
    /// hasn't answered.
    var health: ConnectionHealth {
        switch phase {
        case .idle, .awaitingCode, .failed: return .absent
        case .checking: return .checking
        case .connected: return .ok
        case .unverified(let why): return .failing(why)
        }
    }

    init(client: SimklClient, secure: any SecureStore = AppSecrets.secureStore, pollInterval: TimeInterval = 2) {
        self.client = client
        self.secure = secure
        self.pollInterval = pollInterval
        // `.checking`, never `.connected` — see `verify()`; a stored token proves nothing on its own. A failed
        // Keychain read is also unknown/checking, not absent: collapsing it to nil made Settings falsely say
        // "Not connected" and invited a person to replace a credential that might still be safely stored.
        switch secure.read(.simklAccessToken) {
        case .value(let token): self.phase = token.isEmpty ? .idle : .checking
        case .missing: self.phase = .idle
        case .failed: self.phase = .checking
        }
    }

    private var connectTask: Task<Void, Never>?

    /// Prove the stored token works with one cheap authorized call (SIMKL tokens don't expire, but they
    /// can be revoked, and the app must not claim a connection it hasn't seen answer).
    func verify() async {
        let token: String
        switch secure.read(.simklAccessToken) {
        case .value(let stored) where !stored.isEmpty:
            token = stored
        case .value, .missing:
            phase = .idle
            return
        case .failed:
            DenLog.shared.warning(.auth, "SIMKL Keychain read failed; preserving the saved connection")
            phase = .unverified(Self.keychainReadFailure)
            return
        }
        do {
            _ = try await client.activities(token: token)
            TrackerIdentity.recordSimkl(accountID: try await client.accountID(token: token), token: token)
            phase = .connected
        } catch {
            let reason = DenErrorCopy.message(for: error)
            DenLog.shared.error(.auth, "SIMKL rejected the stored token: \(error)")
            phase = .unverified(reason)
        }
    }

    func beginConnect() {
        connectTask?.cancel()
        connectTask = Task { await connect() }
    }

    func cancelConnect() {
        connectTask?.cancel()
        connectTask = nil
        phase = .idle
    }

    /// Requests a PIN, shows it, then polls until the user authorises on simkl.com/pin (or it expires).
    func connect() async {
        do {
            let pin = try await client.requestPin()
            phase = .awaitingCode(userCode: pin.userCode, url: pin.verificationURL)
            let deadline = Date().addingTimeInterval(TimeInterval(pin.expiresIn))
            // Never faster than the interval SIMKL handed out, and 5 s slower after each "slow down".
            var interval = max(pollInterval, TimeInterval(pin.interval))
            while Date() < deadline {
                if Task.isCancelled { return }
                switch await client.pollToken(userCode: pin.userCode) {
                case .authorized(let token):
                    guard secure.set(token, for: .simklAccessToken) else {
                        phase = .failed(Self.keychainWriteFailure)
                        return
                    }
                    do {
                        TrackerIdentity.recordSimkl(accountID: try await client.accountID(token: token), token: token)
                        phase = .connected
                        return
                    } catch {
                        phase = .unverified(DenErrorCopy.message(for: error))
                        return
                    }
                case .pending:
                    try? await Task.sleep(for: .seconds(interval))
                case .slowDown:
                    interval += 5
                    try? await Task.sleep(for: .seconds(interval))
                case .failed(let message):
                    phase = .failed(message); return
                }
            }
            phase = .failed("The code expired — try again.")
        } catch {
            phase = .failed(DenErrorCopy.message(for: error))
        }
    }

    func disconnect() {
        phase = secure.set(nil, for: .simklAccessToken)
            ? .idle
            : .unverified(Self.keychainDeleteFailure)
    }
}
