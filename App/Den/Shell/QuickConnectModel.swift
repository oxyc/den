import DenKit
import Foundation
import Observation

/// Drives 6-char code login (V2-10): Jellyfin Quick Connect (initiate → poll → exchange) and
/// Plex PIN/link, saving the server on success.
@MainActor
@Observable
final class QuickConnectModel {
    struct Failure: Equatable {
        enum Kind: String, Equatable { case initialRequest, poll, denied, timedOut, persistence }

        let kind: Kind
        let message: String
    }

    enum Phase: Equatable {
        case idle
        case requesting
        case waiting(String)
        case connected(String)
        case failed(Failure)
    }
    private(set) var phase: Phase = .idle

    private let http: any HTTPClient
    private let store: ServerStore
    private let pollInterval: TimeInterval
    private let maxPollAttempts: Int
    private var generation: UInt64 = 0
    private var activeGeneration: UInt64?
    private var lastRequest: Request?

    private enum Request {
        case jellyfin(URL)
        case plex(URL, clientID: String)
    }

    init(http: any HTTPClient, store: ServerStore, pollInterval: TimeInterval = 2, maxPollAttempts: Int = 200) {
        self.http = http
        self.store = store
        self.pollInterval = pollInterval
        self.maxPollAttempts = maxPollAttempts
    }

    func jellyfinQuickConnect(url: URL) async {
        lastRequest = .jellyfin(url)
        let token = beginAttempt()
        let client = JellyfinClient(httpClient: http, serverURL: url)
        let handshake: JellyfinQuickConnect
        do {
            handshake = try await client.quickConnectInitiate()
        } catch {
            fail(.initialRequest, "Couldn’t start Quick Connect. \(DenErrorCopy.message(for: error))", token)
            return
        }
        guard accepts(token) else { return }
        phase = .waiting(handshake.code)
        for _ in 0..<maxPollAttempts {
            let authenticated: Bool
            do {
                authenticated = try await client.quickConnectAuthenticated(secret: handshake.secret)
            } catch {
                fail(.poll, "Quick Connect stopped while waiting for approval. \(DenErrorCopy.message(for: error))", token)
                return
            }
            guard accepts(token) else { return }
            if authenticated {
                await finishJellyfin(client, handshake: handshake, url: url, token: token)
                return
            }
            guard await waitForNextPoll(token) else { return }
        }
        fail(.timedOut, "Quick Connect timed out before it was approved. Try a new code.", token)
    }

    func plexLink(url: URL, clientID: String) async {
        lastRequest = .plex(url, clientID: clientID)
        let attempt = beginAttempt()
        let auth = PlexAuth(http: http)
        let pin: PlexPIN
        do {
            pin = try await auth.requestPIN(clientID: clientID)
        } catch {
            fail(.initialRequest, "Couldn’t request a Plex link code. \(DenErrorCopy.message(for: error))", attempt)
            return
        }
        guard accepts(attempt) else { return }
        phase = .waiting(pin.code)
        for _ in 0..<maxPollAttempts {
            do {
                if let token = try await auth.pollPIN(id: pin.id, clientID: clientID) {
                    guard accepts(attempt) else { return }
                    guard store.save(ConnectedServer(kind: .plex, url: url, userID: nil, token: token)) else {
                        fail(.persistence, Self.storageFailure, attempt)
                        return
                    }
                    phase = .connected(url.host ?? url.absoluteString)
                    return
                }
            } catch PlexAuth.PlexAuthError.denied {
                fail(.denied, "Plex denied this link request. Try a new code.", attempt)
                return
            } catch {
                fail(.poll, "Plex linking stopped while waiting for approval. \(DenErrorCopy.message(for: error))", attempt)
                return
            }
            guard accepts(attempt) else { return }
            guard await waitForNextPoll(attempt) else { return }
        }
        fail(.timedOut, "Plex linking timed out before it was approved. Try a new code.", attempt)
    }

    func retry() async {
        guard let lastRequest else { return }
        switch lastRequest {
        case .jellyfin(let url): await jellyfinQuickConnect(url: url)
        case .plex(let url, let clientID): await plexLink(url: url, clientID: clientID)
        }
    }

    func cancel() {
        activeGeneration = nil
        generation &+= 1
        phase = .idle
    }

    private func beginAttempt() -> UInt64 {
        generation &+= 1
        let token = generation
        activeGeneration = token
        phase = .requesting
        return token
    }

    private func accepts(_ token: UInt64) -> Bool { activeGeneration == token && !Task.isCancelled }

    private func fail(_ kind: Failure.Kind, _ message: String, _ token: UInt64) {
        guard accepts(token) else { return }
        phase = .failed(Failure(kind: kind, message: message))
    }

    private func finishJellyfin(_ client: JellyfinClient, handshake: JellyfinQuickConnect,
                                url: URL, token: UInt64) async {
        do {
            let session = try await client.authenticateWithQuickConnect(secret: handshake.secret)
            guard accepts(token) else { return }
            guard store.save(ConnectedServer(kind: .jellyfin, url: url, userID: session.userID,
                                             token: session.accessToken)) else {
                fail(.persistence, Self.storageFailure, token)
                return
            }
            phase = .connected(url.host ?? url.absoluteString)
        } catch JellyfinError.unauthorized {
            fail(.denied, "Jellyfin didn’t approve this Quick Connect sign-in. Try a new code.", token)
        } catch {
            fail(.poll, "Quick Connect was approved, but sign-in could not finish. "
                + DenErrorCopy.message(for: error), token)
        }
    }

    private func waitForNextPoll(_ token: UInt64) async -> Bool {
        do {
            try await Task.sleep(for: .seconds(pollInterval))
            return accepts(token)
        } catch {
            return false
        }
    }

    private static let storageFailure =
        "Den couldn’t save this server in Keychain. Your previous server is unchanged; try again."
}
