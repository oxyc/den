import DenKit
import Foundation
import Synchronization
import Testing
@testable import Den

@MainActor
private final class HeldConfigSource {
    private var requests = 0
    private var held: [Int: CheckedContinuation<RemoteConfig, Never>] = [:]
    private var arrivals: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func fetch() async -> RemoteConfig {
        requests += 1
        let request = requests
        let waiting = arrivals.filter { requests >= $0.count }
        arrivals.removeAll { requests >= $0.count }
        waiting.forEach { $0.continuation.resume() }
        return await withCheckedContinuation { held[request] = $0 }
    }

    func waitForRequests(_ count: Int) async {
        if requests >= count { return }
        await withCheckedContinuation { arrivals.append((count, $0)) }
    }

    func release(_ request: Int, with config: RemoteConfig) {
        held.removeValue(forKey: request)?.resume(returning: config)
    }
}

@MainActor
private final class CurrentConfigSource {
    var value: RemoteConfig? = .permissiveDefault
    func fetch() -> RemoteConfig? { value }
}

/// CC-09 — proves the app applies the remote config: kill-switches gate features and the
/// min-version gate triggers (the client existed but AppModel never fetched).
@MainActor
@Suite("ConfigModel (CC-09)")
struct ConfigModelTests {
    @Test("profiles remain off unless explicitly enabled")
    func profilesDefaultOff() async {
        let enabled = RemoteConfig(minSupportedVersion: SemanticVersion(0, 0, 0), recommendedVersion: nil,
                                   features: [Feature.profiles: true], notice: nil)
        let model = ConfigModel(currentVersion: SemanticVersion(1, 0, 0), fetcher: { enabled })
        #expect(!model.profilesEnabled)
        #expect(model.profileGate == .unavailable)
        await model.refresh()
        #expect(model.profilesEnabled)
        #expect(model.profileGate == .enabled)
    }

    @Test("profile config distinguishes explicit rollback from an unavailable response")
    func profileGateStates() async {
        let disabled = RemoteConfig(minSupportedVersion: SemanticVersion(0, 0, 0), recommendedVersion: nil,
                                    features: [Feature.profiles: false], notice: nil)
        let rollback = ConfigModel(currentVersion: SemanticVersion(1, 0, 0), fetcher: { disabled })
        await rollback.refresh()
        #expect(rollback.profileGate == .disabled)

        let unavailable = ConfigModel(currentVersion: SemanticVersion(1, 0, 0), fetcher: { .permissiveDefault })
        await unavailable.refresh()
        #expect(unavailable.profileGate == .unavailable)
    }

    @Test("a kill-switch disables the addon module (AC1)")
    func test_config_killSwitchGates() async {
        let killed = RemoteConfig(minSupportedVersion: SemanticVersion(0, 0, 0), recommendedVersion: nil,
                                  features: ["addonModule": false], notice: nil)
        let model = ConfigModel(currentVersion: SemanticVersion(1, 0, 0), fetcher: { killed })
        #expect(model.addonsEnabled)            // permissive default before the fetch
        await model.refresh()
        #expect(!model.addonsEnabled)           // killed after applying the remote config
    }

    @Test("below the min supported version → a hard update gate (AC2)")
    func test_config_minVersionGate() async {
        let needsUpdate = RemoteConfig(minSupportedVersion: SemanticVersion(2, 0, 0), recommendedVersion: nil,
                                       features: [:], notice: nil)
        let model = ConfigModel(currentVersion: SemanticVersion(1, 0, 0), fetcher: { needsUpdate })
        #expect(model.updateRequirement == .none)   // permissive before fetch
        await model.refresh()
        #expect(model.updateRequirement == .hard)
    }

    @Test("a superseded foreground response cannot reopen a newer hard gate")
    func staleConcurrentRefreshCannotReopenContent() async {
        let hard = RemoteConfig(minSupportedVersion: SemanticVersion(99, 0, 0), recommendedVersion: nil,
                                features: [:], notice: nil)
        let source = HeldConfigSource()
        let model = ConfigModel(currentVersion: SemanticVersion(1, 0, 0), fetcher: { await source.fetch() })
        let router = Router()
        let admission = ConfigRefreshAdmission(config: model, router: router)
        var hardEntries = 0
        var recoveries = 0

        let olderAllowed = Task {
            await admission.refresh(onHard: { hardEntries += 1 }, onAllowed: { recoveries += 1 })
        }
        await source.waitForRequests(1)
        let newerHard = Task {
            await admission.refresh(onHard: { hardEntries += 1 }, onAllowed: { recoveries += 1 })
        }
        await source.waitForRequests(2)
        source.release(2, with: hard)
        #expect(await newerHard.value == .hard)
        #expect(model.updateRequirement == .hard && !router.contentAllowed && hardEntries == 1)
        source.release(1, with: .permissiveDefault)
        #expect(await olderAllowed.value == nil)
        #expect(model.updateRequirement == .hard && !router.contentAllowed)
        #expect(hardEntries == 1 && recoveries == 0)
    }

    @Test("the production config admission retires playback and recovery revives no queued route")
    func refreshAdmissionRetiresAndRecoversWithoutRevival() async {
        let hard = RemoteConfig(minSupportedVersion: SemanticVersion(99, 0, 0), recommendedVersion: nil,
                                features: [:], notice: nil)
        let source = CurrentConfigSource()
        let model = ConfigModel(currentVersion: SemanticVersion(1, 0, 0), fetcher: { await source.fetch() })
        let router = Router()
        router.permitsContent = { model.updateRequirement != .hard }
        let admission = ConfigRefreshAdmission(config: model, router: router)
        let active = PlayRoute(candidates: [URL(string: "https://media.example/active.mp4")!])
        let queued = PlayRoute(candidates: [URL(string: "https://media.example/queued.mp4")!])
        router.play(active)
        router.play(queued)
        var stopped = 0
        var resumed = 0

        source.value = hard
        #expect(await admission.refresh(onHard: { stopped += 1 }, onAllowed: { resumed += 1 }) == .hard)
        #expect(router.playRoute == nil && stopped == 1 && resumed == 0)
        router.queueAutoAdvance(queued)
        router.askStillWatching(queued)

        source.value = .permissiveDefault
        #expect(await admission.refresh(onHard: { stopped += 1 }, onAllowed: { resumed += 1 })
                == UpdateRequirement.none)
        router.advanceIfPending()
        #expect(router.playRoute == nil, "recovery must not revive pre-gate or gate-time work")
        #expect(stopped == 1 && resumed == 1)
        router.play(queued)
        #expect(router.playRoute?.id == queued.id, "a fresh command is admitted after recovery")
    }

    @Test("an unavailable refresh retains a hard gate until a valid permissive response arrives")
    func refreshFailureCannotLiftHardGate() async {
        let hard = RemoteConfig(minSupportedVersion: SemanticVersion(99, 0, 0), recommendedVersion: nil,
                                features: [:], notice: nil)
        let source = CurrentConfigSource()
        let model = ConfigModel(currentVersion: SemanticVersion(1, 0, 0), fetcher: { await source.fetch() })
        let router = Router()
        router.permitsContent = { model.updateRequirement != .hard }
        let admission = ConfigRefreshAdmission(config: model, router: router)
        var hardEntries = 0
        var recoveries = 0

        source.value = hard
        #expect(await admission.refresh(onHard: { hardEntries += 1 }, onAllowed: { recoveries += 1 }) == .hard)
        source.value = nil
        #expect(await admission.refresh(onHard: { hardEntries += 1 }, onAllowed: { recoveries += 1 }) == nil)
        #expect(model.updateRequirement == .hard && !router.contentAllowed)
        #expect(hardEntries == 1 && recoveries == 0)

        source.value = .permissiveDefault
        #expect(await admission.refresh(onHard: { hardEntries += 1 }, onAllowed: { recoveries += 1 })
                == UpdateRequirement.none)
        #expect(model.updateRequirement == .none && router.contentAllowed)
        #expect(hardEntries == 1 && recoveries == 1)
    }

    @Test("a saved config is in force before any fetch, and a failed fetch retains it")
    func savedConfigAppliesBeforeTheNetworkAnswers() async {
        let saved = RemoteConfig(minSupportedVersion: SemanticVersion(99, 0, 0), recommendedVersion: nil,
                                 features: [Feature.profiles: true], notice: nil)
        let model = ConfigModel(currentVersion: SemanticVersion(1, 0, 0), saved: saved, fetcher: { nil })
        #expect(model.startedFromSavedConfig)
        #expect(model.profileGate == .enabled)
        #expect(model.updateRequirement == .hard, "the saved hard gate holds until a fresh answer lifts it")
        #expect(await model.refresh() == nil)
        #expect(model.updateRequirement == .hard && model.profileGate == .enabled)
        #expect(!ConfigModel(currentVersion: SemanticVersion(1, 0, 0), fetcher: { nil }).startedFromSavedConfig)
    }

    @Test("a fresh answer replaces the saved config and is persisted only when it differs")
    func freshAnswerReplacesAndPersistsOnChange() async {
        let saved = RemoteConfig(minSupportedVersion: SemanticVersion(99, 0, 0), recommendedVersion: nil,
                                 features: [:], notice: nil)
        let written = Mutex<[RemoteConfig]>([])
        let source = CurrentConfigSource()
        let model = ConfigModel(currentVersion: SemanticVersion(1, 0, 0), saved: saved,
                                persist: { config in written.withLock { $0.append(config) } },
                                fetcher: { await source.fetch() })
        source.value = saved
        #expect(await model.refresh() == .hard)
        #expect(written.withLock { $0 }.isEmpty, "the answer on disk is unchanged")
        source.value = .permissiveDefault
        #expect(await model.refresh() == UpdateRequirement.none)
        #expect(written.withLock { $0 } == [.permissiveDefault])
        #expect(await model.refresh() == UpdateRequirement.none)
        #expect(written.withLock { $0.count } == 1)
    }
}
