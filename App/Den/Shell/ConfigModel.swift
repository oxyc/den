import DenKit
import Foundation
import Observation

/// Fetches + applies the signed den-edge remote config on launch (CC-09). The client + gates
/// existed in DenKit but `AppModel` never fetched, so kill-switches and the min-version gate
/// were dead. The initial permissive value keeps launch fail-open; after a config is accepted, a failed refresh
/// retains it so an outage cannot lift a hard gate or reverse a kill-switch.
@MainActor
@Observable
final class ConfigModel {
    enum ProfileGate: Equatable { case enabled, disabled, unavailable }

    private(set) var config: RemoteConfig

    /// The config this launch started from came off disk, not from the network: it is the last accepted answer, and
    /// stays in force until a fresh one replaces it.
    let startedFromSavedConfig: Bool

    private let currentVersion: SemanticVersion
    private let fetcher: @Sendable () async -> RemoteConfig?
    private let persist: @Sendable (RemoteConfig) -> Void
    /// What is on disk, so a poll that returns the same answer writes nothing.
    private var persisted: RemoteConfig?
    /// A foreground wake and the periodic owner can overlap when a slow request ignores cancellation. Only the
    /// newest request may publish; otherwise an older permissive answer can reopen content after a newer hard gate.
    private var refreshSequence: UInt64 = 0

    /// `saved` seeds the config with the last accepted answer (nil: the fail-open default); `persist` receives each
    /// accepted answer that differs from the one on disk.
    init(currentVersion: SemanticVersion, saved: RemoteConfig? = nil,
         persist: @escaping @Sendable (RemoteConfig) -> Void = { _ in },
         fetcher: @escaping @Sendable () async -> RemoteConfig?) {
        self.currentVersion = currentVersion
        self.fetcher = fetcher
        self.persist = persist
        config = saved ?? .permissiveDefault
        persisted = saved
        startedFromSavedConfig = saved != nil
    }

    private(set) var playbackGeneration: UInt64 = 0

    @discardableResult
    func refresh() async -> UpdateRequirement? {
        refreshSequence &+= 1
        let sequence = refreshSequence
        let previous = updateRequirement
        let fetched = await fetcher()
        guard sequence == refreshSequence, !Task.isCancelled else { return nil }
        guard let fetched else { return nil }
        config = fetched
        if fetched != persisted {
            persisted = fetched
            persist(fetched)
        }
        if previous != updateRequirement, previous == .hard || updateRequirement == .hard {
            playbackGeneration &+= 1
        }
        return updateRequirement
    }

    func permitsPlayback(generation: UInt64) -> Bool {
        updateRequirement != .hard && playbackGeneration == generation && !Task.isCancelled
    }

    /// The addon-stream module (compiled in here) unless the remote kills it.
    var addonsEnabled: Bool { FeatureGate.addonModuleEnabled(compiledIn: true, remoteConfig: config) }

    /// Profiles are preparation-only until den-edge explicitly enables them. Unlike permissive kill-switches,
    /// a missing value must stay off so an unreachable config service can never activate profile behavior.
    var profilesEnabled: Bool { config.isEnabled(Feature.profiles, default: false) }

    /// Missing is deliberately distinct from `false`: a 404, malformed body or transport failure all resolve to
    /// the permissive config with no profile key. Devices with restricted history must restore it in that case,
    /// while an explicit `false` is the operator's rollback signal.
    var profileGate: ProfileGate {
        switch config.features[Feature.profiles] {
        case true: .enabled
        case false: .disabled
        case nil: .unavailable
        }
    }

    /// Whether the running version must/should update.
    var updateRequirement: UpdateRequirement { config.updateRequirement(current: currentVersion) }
}

/// Applies one accepted config refresh to the runtime boundary. RootView uses this for launch, foreground and
/// periodic refreshes; tests use the same path rather than manually mutating Router beside ConfigModel.
@MainActor
struct ConfigRefreshAdmission {
    let config: ConfigModel
    let router: Router
    var additionalHardRequired: () -> Bool = { false }

    @discardableResult
    func refresh(onHard: () -> Void, onAllowed: () -> Void) async -> UpdateRequirement? {
        guard let requirement = await config.refresh() else { return nil }
        apply(requirement, onHard: onHard, onAllowed: onAllowed)
        return requirement
    }

    func apply(_ requirement: UpdateRequirement, onHard: () -> Void, onAllowed: () -> Void) {
        let hard = requirement == .hard || additionalHardRequired()
        guard router.setHardUpdateRequired(hard) else { return }
        if hard { onHard() } else { onAllowed() }
    }
}
