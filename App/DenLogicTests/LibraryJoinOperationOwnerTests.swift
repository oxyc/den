import DenKit
import Foundation
import SwiftUI
import Testing
@testable import Den

@MainActor
@Suite("Library join presentation ownership", .serialized)
struct LibraryJoinOperationOwnerTests {
    @Test("the shared production hook handler invalidates every held pre-commit join")
    func lifecycleInvalidatesBeforeCommit() async {
        await assertLifecycleInvalidates(.screen) { $0.screenVisibilityChanged(isPresented: false) }
        await assertLifecycleInvalidates(.tab) { $0.routerSelectionChanged("home") }
        await assertLifecycleInvalidates(.background) { $0.scenePhaseChanged(.background) }
        await assertLifecycleInvalidates(.authorityReplacement, resumes: 1) { $0.authorityReplaced() }

        var resumes = 0
        let active = LibraryJoinPresentationHooks(resume: { resumes += 1 }, end: { _ in
            Issue.record("an active presentation was ended")
        })
        active.screenVisibilityChanged(isPresented: true)
        active.routerSelectionChanged(Router.settingsTag)
        active.scenePhaseChanged(.active)
        active.scenePhaseChanged(.inactive)
        #expect(resumes == 3)
    }

    private func assertLifecycleInvalidates(
        _ reason: RecoveryCodePresentationLifecycle.EndReason,
        resumes expectedResumes: Int = 0,
        drive: (LibraryJoinPresentationHooks) -> Void
    ) async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let links = CompanionLinks(store: InMemorySecureStore())
        let owner = LibraryJoinOperationOwner()
        let held = JoinOperationGate()
        let done = JoinOperationCount()
        var mutations = 0

        let started = owner.start(app: app, links: links) { lease in
            await held.pause()
            if lease.isCurrent { mutations += 1 }
            await done.fire()
        }
        #expect(started)
        await held.started()

        var resumed = 0
        drive(LibraryJoinPresentationHooks(
            resume: { resumed += 1 },
            end: { ended in
                #expect(ended == reason)
                owner.invalidate()
            }
        ))
        await held.open()
        await done.wait(for: 1)

        #expect(mutations == 0)
        #expect(!owner.isRunning)
        #expect(resumed == expectedResumes)
    }

    @Test("an exact profile replacement fences a held join without relying on cancellation")
    func profileReplacementFencesBeforeCommit() async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let links = CompanionLinks(store: InMemorySecureStore())
        let owner = LibraryJoinOperationOwner()
        let held = JoinOperationGate()
        let done = JoinOperationCount()
        var mutations = 0

        let started = owner.start(app: app, links: links) { lease in
            await held.pause()
            if lease.isCurrent { mutations += 1 }
            await done.fire()
        }
        #expect(started)
        await held.started()
        app.household.activate(Self.profile("replacement", mode: .kid))
        LibraryJoinPresentationHooks(resume: {}, end: { _ in owner.invalidate() }).authorityReplaced()
        await held.open()
        await done.wait(for: 1)

        #expect(mutations == 0)
        #expect(!owner.isRunning)
    }

    @Test("Recovery adoption does not cross a cancelled pre-commit boundary")
    func recoveryAdoptionPreCommitCancellation() async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let links = CompanionLinks(store: InMemorySecureStore())
        links.add(inboxKey: "paired", name: "Phone", linkKey: Data(repeating: 1, count: 32))
        let owner = LibraryJoinOperationOwner(forgetLink: { _ in
            Issue.record("pre-commit recovery adoption forgot a credential")
        })
        let model = RecoveryCodeModel()
        let redemptionCalls = JoinOperationCount()
        let joinCalls = JoinOperationCount()
        let cancellation = JoinCancellationObservation()
        let boundary = JoinOperationGate()
        let done = JoinOperationCount()
        let key = Data(repeating: 4, count: 32)
        let operation = RecoveryCodeAdoptionOperation(adopt: { commit in
            await redemptionCalls.fire()
            await boundary.pause()
            await cancellation.record(Task.isCancelled)
            return await commit(key)
        }, join: { _, _ in
            await joinCalls.fire()
            return true
        })

        let started = owner.start(app: app, links: links) { lease in
            await model.adopt(operation, app: app, lease: lease)
            await done.fire()
        }
        #expect(started)
        await boundary.started()
        let hooks = LibraryJoinPresentationHooks(resume: {}, end: { _ in
            owner.invalidate()
            model.leaveRedemption()
        })
        hooks.screenVisibilityChanged(isPresented: false)
        await boundary.open()
        await done.wait(for: 1)

        let redemptionCount = await redemptionCalls.current()
        let joinCount = await joinCalls.current()
        let sawCancellation = await cancellation.value()
        #expect(redemptionCount == 1)
        #expect(joinCount == 0)
        #expect(sawCancellation)
        #expect(links.devices.map(\.inboxKey) == ["paired"])
        #expect(model.redeemMessage == nil)
        #expect(model.redeeming == false)
    }

    @Test("Recovery adoption reconciles its exact credentials after a cancelled commit")
    func recoveryAdoptionPostCommitCancellation() async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let initiatingStore = InMemorySecureStore()
        let initiatingLinks = CompanionLinks(store: initiatingStore)
        initiatingLinks.add(inboxKey: "old", name: "Old phone", linkKey: Data(repeating: 1, count: 32))
        initiatingLinks.add(inboxKey: "reused", name: "First phone", linkKey: Data(repeating: 2, count: 32))
        let forgotten = JoinStringLog()
        let owner = LibraryJoinOperationOwner(forgetLink: { await forgotten.append($0) })
        let model = RecoveryCodeModel()
        let redemptionCalls = JoinOperationCount()
        let joinCalls = JoinOperationCount()
        let cancellation = JoinCancellationObservation()
        let committedBoundary = JoinOperationGate()
        let done = JoinOperationCount()
        let key = Data(repeating: 4, count: 32)
        let operation = RecoveryCodeAdoptionOperation(adopt: { commit in
            await redemptionCalls.fire()
            return await commit(key)
        }, join: { _, _ in
            await joinCalls.fire()
            await committedBoundary.pause()
            await cancellation.record(Task.isCancelled)
            return true
        })

        let started = owner.start(app: app, links: initiatingLinks) { lease in
            await model.adopt(operation, app: app, lease: lease)
            await done.fire()
        }
        #expect(started)
        await committedBoundary.started()
        initiatingLinks.remove("reused")
        let replacementKey = Data(repeating: 9, count: 32)
        initiatingLinks.add(inboxKey: "reused", name: "Replacement phone", linkKey: replacementKey)
        app.household.activate(Self.profile("recovery-replacement", mode: .kid))
        let hooks = LibraryJoinPresentationHooks(resume: {}, end: { _ in
            owner.invalidate()
            model.leaveRedemption()
        })
        hooks.authorityReplaced()
        await committedBoundary.open()
        await done.wait(for: 1)

        let result = RecoveryPostCommitResult(
            redemptionCalls: redemptionCalls, joinCalls: joinCalls, cancellation: cancellation,
            forgotten: forgotten, store: initiatingStore, replacementKey: replacementKey, model: model)
        await expectRecoveryPostCommit(result)
    }

    @Test("Link Phone does not cross a cancelled pairing boundary")
    func linkPhonePreCommitCancellation() async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let links = CompanionLinks(store: InMemorySecureStore())
        links.add(inboxKey: "paired", name: "Phone", linkKey: Data(repeating: 1, count: 32))
        let owner = LibraryJoinOperationOwner(forgetLink: { _ in
            Issue.record("pre-commit Link Phone join forgot a credential")
        })
        let pairingCalls = JoinOperationCount()
        let joinCalls = JoinOperationCount()
        let cancellation = JoinCancellationObservation()
        let pairingBoundary = JoinOperationGate()
        let done = JoinOperationCount()
        let handover = Self.handover()
        var publication: LinkPhoneJoinOperation.Outcome?
        let operation = LinkPhoneJoinOperation(pair: {
            await pairingCalls.fire()
            await pairingBoundary.pause()
            await cancellation.record(Task.isCancelled)
            return .joined(handover)
        }, join: { _, _ in
            await joinCalls.fire()
            return true
        })

        let started = owner.start(app: app, links: links) { lease in
            await operation.run(lease: lease) { publication = $0 }
            await done.fire()
        }
        #expect(started)
        await pairingBoundary.started()
        let hooks = LibraryJoinPresentationHooks(resume: {}, end: { _ in owner.invalidate() })
        hooks.routerSelectionChanged("home")
        await pairingBoundary.open()
        await done.wait(for: 1)

        let pairingCount = await pairingCalls.current()
        let joinCount = await joinCalls.current()
        let sawCancellation = await cancellation.value()
        #expect(pairingCount == 1)
        #expect(joinCount == 0)
        #expect(sawCancellation)
        #expect(publication == nil)
        #expect(links.devices.map(\.inboxKey) == ["paired"])
    }

    @Test("Link Phone reconciles its exact links and host after a cancelled commit")
    func linkPhonePostCommitCancellation() async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let initiatingStore = InMemorySecureStore()
        let initiatingLinks = CompanionLinks(store: initiatingStore)
        initiatingLinks.add(inboxKey: "old", name: "Old phone", linkKey: Data(repeating: 1, count: 32))
        initiatingLinks.add(inboxKey: "reused", name: "First phone", linkKey: Data(repeating: 2, count: 32))
        let replacementStore = InMemorySecureStore()
        let replacementLinks = CompanionLinks(store: replacementStore)
        replacementLinks.add(inboxKey: "replacement", name: "New profile", linkKey: Data(repeating: 8, count: 32))
        let forgotten = JoinStringLog()
        let owner = LibraryJoinOperationOwner(forgetLink: { await forgotten.append($0) })
        let pairingCalls = JoinOperationCount()
        let joinCalls = JoinOperationCount()
        let cancellation = JoinCancellationObservation()
        let committedBoundary = JoinOperationGate()
        let done = JoinOperationCount()
        let handover = Self.handover()
        var publication: LinkPhoneJoinOperation.Outcome?
        let receivedLibraryKey = JoinDataLog()
        let operation = LinkPhoneJoinOperation(pair: {
            await pairingCalls.fire()
            return .joined(handover)
        }, join: { _, key in
            await receivedLibraryKey.set(key)
            await joinCalls.fire()
            await committedBoundary.pause()
            await cancellation.record(Task.isCancelled)
            return true
        })

        let started = owner.start(app: app, links: initiatingLinks) { lease in
            await operation.run(lease: lease) { publication = $0 }
            await done.fire()
        }
        #expect(started)
        await committedBoundary.started()
        initiatingLinks.remove("reused")
        let reusedKey = Data(repeating: 9, count: 32)
        initiatingLinks.add(inboxKey: "reused", name: "Replacement phone", linkKey: reusedKey)
        app.household.activate(Self.profile("link-replacement", mode: .kid))
        let hooks = LibraryJoinPresentationHooks(resume: {}, end: { _ in owner.invalidate() })
        hooks.scenePhaseChanged(.background)
        await committedBoundary.open()
        await done.wait(for: 1)

        let joinedKey = await receivedLibraryKey.value()
        let result = LinkPostCommitResult(
            pairingCalls: pairingCalls, joinCalls: joinCalls, cancellation: cancellation, forgotten: forgotten,
            initiatingStore: initiatingStore, replacementStore: replacementStore, handover: handover,
            reusedKey: reusedKey, receivedLibraryKey: joinedKey, publication: publication)
        await expectLinkPostCommit(result)
    }

    @Test("a newer attempt may finish first and an older completion cannot replace it")
    func reversedCompletionKeepsNewAttempt() async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let links = CompanionLinks(store: InMemorySecureStore())
        let owner = LibraryJoinOperationOwner()
        let oldHeld = JoinOperationGate()
        let done = JoinOperationCount()
        var publications: [String] = []

        let oldStarted = owner.start(app: app, links: links) { lease in
            await oldHeld.pause()
            if lease.isCurrent { publications.append("old") }
            await done.fire()
        }
        #expect(oldStarted)
        await oldHeld.started()
        let newStarted = owner.start(app: app, links: links) { lease in
            if lease.isCurrent { publications.append("new") }
            await done.fire()
        }
        #expect(newStarted)
        await done.wait(for: 1)
        await oldHeld.open()
        await done.wait(for: 2)

        #expect(publications == ["new"])
        #expect(!owner.isRunning)
    }

    private static func profile(_ identity: String, mode: ProfileMode) -> ProfileSession {
        let trackers = WatchSync([])
        return ProfileSession(
            identity: ProfileIdentity(rawValue: identity), mode: mode,
            store: ExistingProfileStore(
                library: LibraryModel(store: InMemoryLibraryStore()),
                episodeProgress: EpisodeProgressStore(
                    defaults: UserDefaults(suiteName: "join-owner-\(UUID().uuidString)")!),
                watchSync: trackers, pushOutbox: PushOutbox(sync: trackers, requireJournal: true)
            ),
            preferences: UserPreferences(
                defaults: UserDefaults(suiteName: "join-owner-prefs-\(UUID().uuidString)")!)
        )
    }

    private static func handover() -> Pairing.Handover {
        Pairing.Handover(host: "Living room", hostDeviceId: "0123456789abcdef",
                         linkKey: Data(repeating: 3, count: 32), libraryKey: Data(repeating: 4, count: 32))
    }

    private func expectRecoveryPostCommit(_ result: RecoveryPostCommitResult) async {
        let reopened = CompanionLinks(store: result.store)
        let replacement = reopened.devices.first { $0.inboxKey == "reused" }
        let redemptionCount = await result.redemptionCalls.current()
        let joinCount = await result.joinCalls.current()
        let sawCancellation = await result.cancellation.value()
        let forgottenKeys = await result.forgotten.values()
        #expect(redemptionCount == 1)
        #expect(joinCount == 1)
        #expect(sawCancellation)
        #expect(forgottenKeys == ["old"])
        #expect(reopened.devices.count == 1)
        #expect(replacement?.name == "Replacement phone")
        #expect(replacement?.linkKey == result.replacementKey.base64EncodedString())
        #expect(result.model.redeemMessage == nil)
        #expect(result.model.redeeming == false)
        #expect(result.model.loaded == false)
    }

    private func expectLinkPostCommit(_ result: LinkPostCommitResult) async {
        let initiating = CompanionLinks(store: result.initiatingStore)
        let replacementLinks = CompanionLinks(store: result.replacementStore)
        let hostCredential = Pairing.linkCredential(result.handover.linkKey)
        let host = initiating.devices.first { $0.inboxKey == hostCredential }
        let replacement = initiating.devices.first { $0.inboxKey == "reused" }
        let pairingCount = await result.pairingCalls.current()
        let joinCount = await result.joinCalls.current()
        let sawCancellation = await result.cancellation.value()
        let forgottenKeys = await result.forgotten.values()
        #expect(pairingCount == 1)
        #expect(joinCount == 1)
        #expect(result.receivedLibraryKey == result.handover.libraryKey)
        #expect(sawCancellation)
        #expect(forgottenKeys == ["old"])
        #expect(result.publication == nil)
        #expect(host?.name == result.handover.host)
        #expect(host?.linkKey == result.handover.linkKey.base64EncodedString())
        #expect(host?.isOutgoing == true)
        #expect(replacement?.name == "Replacement phone")
        #expect(replacement?.linkKey == result.reusedKey.base64EncodedString())
        #expect(replacementLinks.devices.map(\.inboxKey) == ["replacement"])
    }
}

private struct RecoveryPostCommitResult {
    let redemptionCalls: JoinOperationCount
    let joinCalls: JoinOperationCount
    let cancellation: JoinCancellationObservation
    let forgotten: JoinStringLog
    let store: InMemorySecureStore
    let replacementKey: Data
    let model: RecoveryCodeModel
}

private struct LinkPostCommitResult {
    let pairingCalls: JoinOperationCount
    let joinCalls: JoinOperationCount
    let cancellation: JoinCancellationObservation
    let forgotten: JoinStringLog
    let initiatingStore: InMemorySecureStore
    let replacementStore: InMemorySecureStore
    let handover: Pairing.Handover
    let reusedKey: Data
    let receivedLibraryKey: Data?
    let publication: LinkPhoneJoinOperation.Outcome?
}

private actor JoinOperationGate {
    private var entered = false
    private var opened = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var openWaiter: CheckedContinuation<Void, Never>?

    func pause() async {
        entered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        guard !opened else { return }
        await withCheckedContinuation { openWaiter = $0 }
    }

    func started() async {
        guard !entered else { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }

    func open() {
        opened = true
        openWaiter?.resume()
        openWaiter = nil
    }
}

private actor JoinOperationCount {
    private var value = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func fire() {
        value += 1
        let ready = waiters.filter { $0.0 <= value }
        waiters.removeAll { $0.0 <= value }
        ready.forEach { $0.1.resume() }
    }

    func wait(for target: Int) async {
        guard value < target else { return }
        await withCheckedContinuation { waiters.append((target, $0)) }
    }

    func current() -> Int { value }
}

private actor JoinCancellationObservation {
    private var cancelled = false

    func record(_ value: Bool) { cancelled = cancelled || value }
    func value() -> Bool { cancelled }
}

private actor JoinStringLog {
    private var entries: [String] = []

    func append(_ value: String) { entries.append(value) }
    func values() -> [String] { entries }
}

private actor JoinDataLog {
    private var entry: Data?

    func set(_ value: Data) { entry = value }
    func value() -> Data? { entry }
}
