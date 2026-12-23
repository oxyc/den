import Foundation
import Network

/// What the device's network path is doing, for the Apple apps: tvOS shows an offline banner and refreshes the
/// routes table, the iPhone refreshes the routes table and retries its sources. One watcher, so the two decide
/// "the network changed" and "the network is really back" the same way.
@MainActor
public final class NetworkPathWatcher {
    /// A change of path: reachability, interface or gateway.
    public struct Change: Sendable, Equatable {
        /// The path is satisfied (this is the raw state, not the settled one).
        public let isOnline: Bool
        /// The first path update since `start`, which has nothing to compare against.
        public let isInitial: Bool
    }

    /// How long the path must stay unsatisfied before `isOnline` goes false. A device with two interfaces up drops
    /// the path for a moment when it moves between them; that is not an outage worth a banner or a retry. The log
    /// records every transition regardless.
    public static let offlineSettle: Duration = .seconds(4)

    /// Reachability as the UI should see it: back online at once, offline only once it sticks.
    public private(set) var isOnline = true

    private let settle: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let log: DenLog
    private let onChange: @MainActor (Change) -> Void
    private let onOnlineChange: @MainActor (Bool) -> Void
    private var signature: String?
    private var offlineTask: Task<Void, Never>?
    private let monitor = NWPathMonitor()

    /// - Parameters:
    ///   - onChange: the path's reachability, interfaces or gateways differ from the last update (a move from
    ///     Wi-Fi to cellular, or between two Wi-Fi networks): each service's address may be another too.
    ///   - onOnlineChange: `isOnline` changed. Going back online is the moment to retry what failed while away;
    ///     a dip shorter than `settle` never reports.
    public init(
        settle: Duration = NetworkPathWatcher.offlineSettle,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        log: DenLog = .shared,
        onChange: @escaping @MainActor (Change) -> Void,
        onOnlineChange: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        self.settle = settle
        self.sleep = sleep
        self.log = log
        self.onChange = onChange
        self.onOnlineChange = onOnlineChange
    }

    /// Begin watching the system path. Not called by tests, which feed `update` directly.
    public func start() {
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let description = Self.describe(path)
            Task { @MainActor in self?.update(satisfied: satisfied, description: description) }
        }
        monitor.start(queue: DispatchQueue(label: "fi.oxy.den.network"))
    }

    /// One path update. `description` is what `describe` made of the path: any difference in it is a change.
    public func update(satisfied: Bool, description: String) {
        let next = "\(satisfied):\(description)"
        let previous = signature
        signature = next
        // A change of INTERFACE counts as well as one of reachability: a device with Ethernet and Wi-Fi both up
        // moves the default route between them without ever becoming unreachable, and every live TCP connection
        // dies at that moment, including the one carrying a stream.
        if previous != next {
            log.info(.app, "network \(satisfied ? "online" : "offline") via \(description)")
            onChange(Change(isOnline: satisfied, isInitial: previous == nil))
        }
        offlineTask?.cancel()
        offlineTask = nil
        if satisfied {
            if !isOnline {
                isOnline = true
                log.info(.app, "network online again")
                onOnlineChange(true)
            }
        } else if isOnline {
            let settle = settle, sleep = sleep
            offlineTask = Task { [weak self] in
                try? await sleep(settle)
                guard !Task.isCancelled, let self else { return }
                isOnline = false
                onOnlineChange(false)
            }
        }
    }

    /// The interfaces and the gateways they route through, plus the flags that change how the path behaves. Two
    /// Wi-Fi networks (home and guest) use the same interface type, so only the gateway tells a move between them
    /// apart.
    public nonisolated static func describe(_ path: NWPath) -> String {
        var parts: [String] = []
        if path.usesInterfaceType(.wiredEthernet) { parts.append("ethernet") }
        if path.usesInterfaceType(.wifi) { parts.append("wifi") }
        if path.usesInterfaceType(.cellular) { parts.append("cellular") }
        if path.usesInterfaceType(.other) { parts.append("other") }
        if path.isExpensive { parts.append("expensive") }
        if path.isConstrained { parts.append("constrained") }
        let interfaces = parts.isEmpty ? "no interface" : parts.joined(separator: "+")
        let gateways = path.gateways.map { "\($0)" }.sorted().joined(separator: ",")
        return gateways.isEmpty ? interfaces : "\(interfaces) via \(gateways)"
    }

    deinit { monitor.cancel() }
}
