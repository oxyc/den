import Foundation
import Synchronization

/// The home check (den-spec routes-v1 §3) both Apple apps hand to `RouteRefresher`, and the one memory of a library
/// that refused this build as too old. The app supplies the HTTP client and where the library key comes from.
///
/// A library whose den-edge answered "update required" is remembered for the life of the process and never probed
/// again: the refusal is terminal, so every later probe would only repeat it.
public final class RouteHomeCheck: Sendable {
    /// A split household uses wire 5. The ordinary wire-4 default makes its LAN ownership probe look foreign.
    public static let householdWireVersion = 5

    public typealias Observer = @Sendable (_ libraryID: String, _ minimum: Int?) async -> Void

    private struct State {
        var requirements: [String: Int?] = [:]
        var observer: Observer?
    }

    private let http: any HTTPClient
    private let keys: @Sendable () -> LibraryWire.Keys?
    private let log: DenLog
    private let state = Mutex(State())

    /// - Parameter http: the probe's client; must not route through `OriginRoutes`.
    /// - Parameter keys: this device's library keys; nil before it has a library, which fails every check.
    public init(http: any HTTPClient, keys: @escaping @Sendable () -> LibraryWire.Keys?, log: DenLog = .shared) {
        self.http = http
        self.keys = keys
        self.log = log
    }

    /// Whether `candidate`'s log holds a row that opens under this device's library key.
    public func holdsLibrary(_ candidate: URL) async -> Bool {
        guard let keys = keys() else {
            log.warning(.config, "routes: home check has no library key")
            return false
        }
        return await holdsLibrary(candidate, keys: keys)
    }

    func holdsLibrary(_ candidate: URL, keys: LibraryWire.Keys) async -> Bool {
        guard !isUpdateRequired(keys.id) else { return false }
        do {
            let opens = try await LibraryLogClient(
                http: http, baseURL: candidate, keys: keys, wireVersion: Self.householdWireVersion
            ).checkedHoldsLibrary()
            log.info(.config, "routes: home check answered opens=\(opens)")
            return opens
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await rememberUpdateRequired(libraryID: keys.id, minimum: minimum)
            log.warning(.config, "routes: home check failed upgrade-required")
            return false
        } catch let error as LibraryLogClient.LogError {
            log.warning(.config, "routes: home check failed \(Self.reason(error))")
            return false
        } catch {
            log.warning(.config, "routes: home check failed transport")
            return false
        }
    }

    /// Whether a library refused this build. `.some(nil)` is a refusal with no minimum version named.
    public func requirement(for libraryID: String) -> Int?? {
        state.withLock { $0.requirements[libraryID] }
    }

    /// Tell `observer` which libraries refused this build: those already remembered now, later ones as they come.
    /// The observer is one slot; a new one replaces the old.
    public func observeUpdateRequired(_ observer: @escaping Observer) {
        let remembered = state.withLock { state in
            state.observer = observer
            return state.requirements
        }
        for (libraryID, minimum) in remembered {
            Task { await observer(libraryID, minimum) }
        }
    }

    private func isUpdateRequired(_ libraryID: String) -> Bool {
        requirement(for: libraryID) != nil
    }

    private func rememberUpdateRequired(libraryID: String, minimum: Int?) async {
        let observer = state.withLock { state in
            state.requirements[libraryID] = .some(minimum)
            return state.observer
        }
        await observer?(libraryID, minimum)
    }

    private static func reason(_ error: LibraryLogClient.LogError) -> String {
        switch error {
        case .unreachable: "unreachable"
        case .upgradeRequired: "upgrade-required"
        case .rewriteInProgress: "rewrite-in-progress"
        case .profileSetupInProgress: "profile-setup-in-progress"
        case .generationChanged: "generation-changed"
        case .libraryMoved: "library-moved"
        case .headChanged: "head-changed"
        case .newLibrariesClosed: "new-libraries-closed"
        case .refused(let status, _): "refused-\(status)"
        }
    }
}
