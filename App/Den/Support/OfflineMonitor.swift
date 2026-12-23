import DenKit
import Foundation
import Observation

/// Network reachability (CC-06): a global online/offline signal so
/// the UI can show an offline banner and serve cached metadata/posters. The path logic is DenKit's
/// `NetworkPathWatcher`, which the iPhone shares.
@MainActor
@Observable
final class OfflineMonitor {
    var isOnline = true
    @ObservationIgnored private var watcher: NetworkPathWatcher?

    init() {
        let watcher = NetworkPathWatcher(
            onChange: { change in
                RouteResolver.refresh()   // another network: each service's address may be another too
                if change.isOnline { FailureAudit.resume() }
            },
            onOnlineChange: { [weak self] online in self?.isOnline = online }
        )
        self.watcher = watcher
        watcher.start()
    }
}
