import DenKit
import Foundation

/// Reports the network coming back after it was lost, for den-core's one automatic source retry, and a move to
/// another network, for the routes table. Neither fires on the first path update. The path logic is DenKit's
/// `NetworkPathWatcher`, which tvOS shares.
@MainActor
final class MobileConnectivityMonitor {
    private(set) var isOnline = true
    private let watcher: NetworkPathWatcher

    /// - Parameters:
    ///   - restored: an offline→online transition, once the path has stayed down long enough to count. Changes
    ///     between two working interfaces don't count.
    ///   - changed: the path's reachability, interfaces or gateways differ from the last update.
    init(restored: @escaping @MainActor () -> Void, changed: @escaping @MainActor () -> Void) {
        var monitor: MobileConnectivityMonitor?
        watcher = NetworkPathWatcher(
            onChange: { change in
                monitor?.isOnline = change.isOnline
                if !change.isInitial { changed() }
            },
            onOnlineChange: { online in
                monitor?.isOnline = online
                if online { restored() }
            }
        )
        monitor = self
        watcher.start()
    }
}
