import DenKit
import Foundation

/// Keeps `OriginRoutes` on the address each of Den's services answers on from where this TV is now (den-spec
/// routes-v1): at launch and on every network change (`OfflineMonitor`), and after a request to a
/// chosen address fails. The refresh and the home check are DenKit's `RouteRefresher` and `RouteHomeCheck`, which
/// the iPhone shares; the library key is this TV's.
@MainActor
enum RouteResolver {
    nonisolated static let homeCheck = RouteHomeCheck(http: URLSession.uncached, keys: { libraryKeys() })
    private static let refresher = RouteRefresher(
        edge: { DenEdge.bootstrapURL() }, probe: URLSession.uncached,
        homeCheck: { await homeCheck.holdsLibrary($0) }
    )

    static func observeUpdateRequired(
        _ observer: @escaping @MainActor @Sendable (String, Int?) async -> Void
    ) {
        homeCheck.observeUpdateRequired(observer)
    }

    static func refresh() {
        guard !AppEnvironment.current.isTestRun else { return }
        refresher.refresh()
    }

    static func routeFailed() {
        refresher.routeFailed()
    }

    /// This TV's library on den-edge, from the Keychain; nil before it has one. Asked on every TMDB and metadata
    /// request, so the read goes through the secret cache and the keys are derived once per key value.
    nonisolated static func libraryKeys() -> LibraryWire.Keys? {
        guard case .value(let key) = AppSecrets.secureStore.read(.libraryKey) else { return nil }
        return LibraryWire.Keys.derived(fromBase64: key)
    }
}
