import Observation
import SwiftUI

/// Shell-owned facts that decide whether a retained destination may do presentation-only work. Navigation stacks
/// remain mounted to preserve their scroll and route state; this value makes that retention explicit instead of
/// relying on opacity or SwiftUI disappearance as a lifecycle signal.
struct MobilePresentationContext: Equatable, Sendable {
    let destinationSelected: Bool
    let sceneActive: Bool
    let playerCovered: Bool

    static let active = Self(destinationSelected: true, sceneActive: true, playerCovered: false)
}

struct MobilePresentationActivity: Equatable, Hashable, Sendable {
    let destinationSelected: Bool
    let routeVisible: Bool
    let sceneActive: Bool
    let playerCovered: Bool

    var allowsWork: Bool {
        destinationSelected && routeVisible && sceneActive && !playerCovered
    }

    static let active = Self(
        destinationSelected: true, routeVisible: true, sceneActive: true, playerCovered: false
    )
}

/// A cancellation check alone is insufficient when a shared resolver deliberately outlives one waiter. Every
/// presentation owner also fences publication so a result released after a tab switch, push, player cover, or
/// background transition cannot construct or restart media.
struct MobilePresentationPublicationFence: Equatable, Sendable {
    private var generation: UInt64 = 0

    mutating func begin(_ activity: MobilePresentationActivity) -> UInt64? {
        guard activity.allowsWork else { return nil }
        generation &+= 1
        return generation
    }

    mutating func invalidate() { generation &+= 1 }

    func accepts(
        _ token: UInt64, activity: MobilePresentationActivity, cancelled: Bool = Task.isCancelled
    ) -> Bool {
        token == generation && activity.allowsWork && !cancelled
    }
}

/// Counts the real presentation boundaries in integration tests and device diagnostics without changing their
/// ownership. The observer is nil in production; tests install one while mounting the actual mobile shell.
@MainActor
enum MobilePresentationWorkAudit {
    enum Operation: String, CaseIterable, Sendable {
        case resolve, prepare, play, pause, derivedBuild, publish, tick
    }

    struct Event: Equatable, Sendable {
        let operation: Operation
        let surface: String
        let value: String?
    }

#if DEBUG
    static var observer: ((Event) -> Void)?
    static var beforePublication: ((String) async -> Void)?
    static var beforeNetwork: ((String) async -> Void)?
#endif

    static func record(_ operation: Operation, surface: String, value: String? = nil) {
#if DEBUG
        observer?(Event(operation: operation, surface: surface, value: value))
#endif
    }

    static func waitBeforePublication(surface: String) async {
#if DEBUG
        await beforePublication?(surface)
#endif
    }

    static func waitBeforeNetwork(surface: String) async {
#if DEBUG
        await beforeNetwork?(surface)
#endif
    }
}

/// Remembers that a presentation revision changed while its route was inactive and admits exactly the newest
/// revision once on return. Separate lane names let one retained screen coalesce independent projections.
@MainActor
final class MobilePresentationRefreshGate {
    private var completed: [String: AnyHashable] = [:]
    private var inFlight: [String: AnyHashable] = [:]
    private var pending: [String: AnyHashable] = [:]

    func admit<Key: Hashable>(lane: String, key: Key, activity: MobilePresentationActivity) -> Bool {
        let key = AnyHashable(key)
        guard activity.allowsWork else {
            suspend(lane: lane, key: key)
            return false
        }
        if pending.removeValue(forKey: lane) == key {
            inFlight[lane] = key
            return true
        }
        guard completed[lane] != key, inFlight[lane] != key else { return false }
        inFlight[lane] = key
        return true
    }

    func suspend<Key: Hashable>(lane: String, key: Key) {
        suspend(lane: lane, key: AnyHashable(key))
    }

    func complete<Key: Hashable>(lane: String, key: Key) {
        let key = AnyHashable(key)
        guard inFlight[lane] == key else { return }
        inFlight.removeValue(forKey: lane)
        completed[lane] = key
        if pending[lane] == key { pending.removeValue(forKey: lane) }
    }

    /// Releases only the still-current attempt. Unlike suspension, an active cancellation does not manufacture
    /// hidden work; the next task for this key may simply admit it again.
    func abandon<Key: Hashable>(lane: String, key: Key) {
        let key = AnyHashable(key)
        guard inFlight[lane] == key else { return }
        inFlight.removeValue(forKey: lane)
    }

    private func suspend(lane: String, key: AnyHashable) {
        if inFlight[lane] == key || completed[lane] != key { pending[lane] = key }
        inFlight.removeValue(forKey: lane)
    }
}

/// Owns requests whose answers are presentation state. A completed key stays quiet across an inactive round trip,
/// while an interrupted key and any revisions received while hidden collapse into one newest request on return.
@MainActor
final class MobilePresentationRequestGate {
    private var completed: [String: AnyHashable] = [:]
    private var inFlight: [String: AnyHashable] = [:]
    private var pending: [String: AnyHashable] = [:]

    func admit<Key: Hashable>(lane: String, key: Key, activity: MobilePresentationActivity) -> Bool {
        let key = AnyHashable(key)
        guard activity.allowsWork else {
            suspend(lane: lane, key: key)
            return false
        }
        if pending.removeValue(forKey: lane) == key {
            inFlight[lane] = key
            return true
        }
        guard completed[lane] != key, inFlight[lane] != key else { return false }
        inFlight[lane] = key
        return true
    }

    func suspend<Key: Hashable>(lane: String, key: Key) {
        suspend(lane: lane, key: AnyHashable(key))
    }

    func complete<Key: Hashable>(lane: String, key: Key) {
        let key = AnyHashable(key)
        guard inFlight[lane] == key else { return }
        inFlight.removeValue(forKey: lane)
        completed[lane] = key
        if pending[lane] == key { pending.removeValue(forKey: lane) }
    }

    func abandon<Key: Hashable>(lane: String, key: Key) {
        let key = AnyHashable(key)
        guard inFlight[lane] == key else { return }
        inFlight.removeValue(forKey: lane)
    }

    private func suspend(lane: String, key: AnyHashable) {
        if inFlight[lane] == key || completed[lane] != key { pending[lane] = key }
        inFlight.removeValue(forKey: lane)
    }
}

private struct MobilePresentationContextKey: EnvironmentKey {
    static let defaultValue = MobilePresentationContext.active
}

private struct MobilePresentationActivityKey: EnvironmentKey {
    static let defaultValue = MobilePresentationActivity.active
}

@MainActor
@Observable
final class MobilePresentationRouteRegistry {
    private struct Claim {
        let depth: Int
        let order: UInt64
    }

    private var claims: [UUID: Claim] = [:]
    private var ownerOrder: [UUID: UInt64] = [:]
    private var order: UInt64 = 0

    func claim(_ owner: UUID, depth: Int) {
        let stableOrder: UInt64
        if let existing = ownerOrder[owner] {
            stableOrder = existing
        } else {
            order &+= 1
            stableOrder = order
            ownerOrder[owner] = stableOrder
        }
        claims[owner] = Claim(depth: depth, order: stableOrder)
    }

    func release(_ owner: UUID) {
        claims.removeValue(forKey: owner)
        ownerOrder.removeValue(forKey: owner)
    }

#if DEBUG
    var retainedOwnershipCount: Int { ownerOrder.count }
#endif

    func ownsPresentation(_ owner: UUID) -> Bool {
        guard let winner = claims.max(by: {
            $0.value.depth != $1.value.depth
                ? $0.value.depth < $1.value.depth : $0.value.order < $1.value.order
        }) else { return false }
        return winner.key == owner
    }
}

private struct MobilePresentationRouteRegistryKey: EnvironmentKey {
    static let defaultValue: MobilePresentationRouteRegistry? = nil
}

private struct MobilePresentationRouteDepthKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    var mobilePresentationContext: MobilePresentationContext {
        get { self[MobilePresentationContextKey.self] }
        set { self[MobilePresentationContextKey.self] = newValue }
    }

    var mobilePresentationActivity: MobilePresentationActivity {
        get { self[MobilePresentationActivityKey.self] }
        set { self[MobilePresentationActivityKey.self] = newValue }
    }

    fileprivate var mobilePresentationRouteRegistry: MobilePresentationRouteRegistry? {
        get { self[MobilePresentationRouteRegistryKey.self] }
        set { self[MobilePresentationRouteRegistryKey.self] = newValue }
    }

    fileprivate var mobilePresentationRouteDepth: Int {
        get { self[MobilePresentationRouteDepthKey.self] }
        set { self[MobilePresentationRouteDepthKey.self] = newValue }
    }
}

private struct MobilePresentationRouteModifier: ViewModifier {
    @Environment(\.mobilePresentationContext) private var context
    @Environment(\.mobilePresentationRouteRegistry) private var inheritedRegistry
    @Environment(\.mobilePresentationRouteDepth) private var inheritedDepth
    @State private var ownedRegistry = MobilePresentationRouteRegistry()
    @State private var owner = UUID()

    private var registry: MobilePresentationRouteRegistry { inheritedRegistry ?? ownedRegistry }
    private var depth: Int { inheritedDepth + 1 }

    private var activity: MobilePresentationActivity {
        MobilePresentationActivity(
            destinationSelected: context.destinationSelected,
            routeVisible: registry.ownsPresentation(owner),
            sceneActive: context.sceneActive,
            playerCovered: context.playerCovered
        )
    }

    func body(content: Content) -> some View {
        content
            .environment(\.mobilePresentationActivity, activity)
            .environment(\.mobilePresentationRouteRegistry, registry)
            .environment(\.mobilePresentationRouteDepth, depth)
            .onAppear { registry.claim(owner, depth: depth) }
            .onDisappear { registry.release(owner) }
    }
}

private struct MobilePresentationNavigationModifier: ViewModifier {
    @State private var registry = MobilePresentationRouteRegistry()

    func body(content: Content) -> some View {
        content
            .environment(\.mobilePresentationRouteRegistry, registry)
            .environment(\.mobilePresentationRouteDepth, 0)
    }
}

extension View {
    /// Gives every retained route in a navigation stack one ownership registry, including destinations whose
    /// environment is captured by SwiftUI outside the root route's modifier chain.
    func mobilePresentationNavigation() -> some View {
        modifier(MobilePresentationNavigationModifier())
    }

    /// Marks one NavigationStack route as the current presentation owner. A pushed detail gets its own scope, so
    /// the retained root immediately loses permission while the detail is visible without losing any state.
    func mobilePresentationRoute() -> some View {
        modifier(MobilePresentationRouteModifier())
    }
}
