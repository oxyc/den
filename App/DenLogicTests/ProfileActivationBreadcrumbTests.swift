import Foundation
import Testing
@testable import Den

@MainActor
struct ProfileActivationBreadcrumbTests {
    @Test("stalled open publishes its entered stage before release and one success")
    func stalledOpenIsLive() async {
        var elapsed = 0
        var events: [ProfileActivationBreadcrumbs.Event] = []
        let breadcrumbs = ProfileActivationBreadcrumbs(elapsed: { _ in elapsed }, report: { events.append($0) })
        let hold = AsyncHold()

        let task = Task { @MainActor in
            let authority = breadcrumbs.begin()
            breadcrumbs.enter(.selectedProfile, authority: authority)
            await hold.wait()
            breadcrumbs.finish(.succeeded, authority: authority)
        }
        await hold.waitUntilHeld()

        #expect(events == [.began, .entered(.selectedProfile, elapsedMs: 0)])
        elapsed = 37
        await hold.release()
        await task.value
        #expect(events == [
            .began,
            .entered(.selectedProfile, elapsedMs: 0),
            .ended(.succeeded, lastStage: .selectedProfile, elapsedMs: 37),
        ])
    }

    @Test("ordered stages and terminal failure are bounded and contain no caller data")
    func stagesAreBoundedAndPrivate() {
        var elapsed = 0
        var events: [ProfileActivationBreadcrumbs.Event] = []
        let breadcrumbs = ProfileActivationBreadcrumbs(elapsed: { _ in elapsed }, report: { events.append($0) })
        let authority = breadcrumbs.begin()

        for (index, stage) in ProfileActivationBreadcrumbs.Stage.allCases.enumerated() {
            elapsed = index + 1
            #expect(breadcrumbs.enter(stage, authority: authority))
            #expect(!breadcrumbs.enter(stage, authority: authority), "a repeated stage cannot grow the log")
        }
        elapsed = 5
        #expect(breadcrumbs.finish(.failed, authority: authority))
        #expect(!breadcrumbs.finish(.succeeded, authority: authority), "one activation has one terminal event")

        #expect(events.count == ProfileActivationBreadcrumbs.Stage.allCases.count + 2)
        #expect(events.last == .ended(.failed, lastStage: .selectedProfile, elapsedMs: 5))
        let text = events.map(\.message).joined(separator: " ")
        #expect(!text.contains("profile-id"))
        #expect(!text.contains("https://"))
        #expect(!text.contains("token"))
    }

    @Test("cancellation closes once at the last entered stage")
    func cancellationClosesOnce() {
        var events: [ProfileActivationBreadcrumbs.Event] = []
        let breadcrumbs = ProfileActivationBreadcrumbs(elapsed: { _ in 12 }, report: { events.append($0) })
        let authority = breadcrumbs.begin()
        breadcrumbs.enter(.householdSync, authority: authority)

        #expect(breadcrumbs.finish(.cancelled, authority: authority))
        #expect(!breadcrumbs.finish(.succeeded, authority: authority))
        #expect(events.last == .ended(.cancelled, lastStage: .householdSync, elapsedMs: 12))
    }

    @Test("replacement retires old authority and ignores its late completion")
    func replacementRetiresOldAuthority() {
        var events: [ProfileActivationBreadcrumbs.Event] = []
        let breadcrumbs = ProfileActivationBreadcrumbs(elapsed: { _ in 8 }, report: { events.append($0) })
        let first = breadcrumbs.begin()
        breadcrumbs.enter(.savedDirectory, authority: first)

        let replacement = breadcrumbs.begin()
        #expect(!breadcrumbs.enter(.selectedProfile, authority: first))
        #expect(!breadcrumbs.finish(.succeeded, authority: first))
        breadcrumbs.enter(.selectedProfile, authority: replacement)
        #expect(breadcrumbs.finish(.succeeded, authority: replacement))

        #expect(events.filter { if case .ended(.retired, _, _) = $0 { true } else { false } }.count == 1)
        #expect(events.filter { if case .ended(.succeeded, _, _) = $0 { true } else { false } }.count == 1)
        #expect(events.last == .ended(.succeeded, lastStage: .selectedProfile, elapsedMs: 8))
    }

    @Test("explicit retirement is terminal and idempotent")
    func retirementIsTerminal() {
        var events: [ProfileActivationBreadcrumbs.Event] = []
        let breadcrumbs = ProfileActivationBreadcrumbs(elapsed: { _ in 4 }, report: { events.append($0) })
        let authority = breadcrumbs.begin()
        breadcrumbs.enter(.sessions, authority: authority)

        #expect(breadcrumbs.retireCurrent())
        #expect(!breadcrumbs.retireCurrent())
        #expect(!breadcrumbs.finish(.succeeded, authority: authority))
        #expect(events.last == .ended(.retired, lastStage: .sessions, elapsedMs: 4))
    }
}

private actor AsyncHold {
    private var waitContinuation: CheckedContinuation<Void, Never>?
    private var heldContinuation: CheckedContinuation<Void, Never>?
    private var isHeld = false

    func wait() async {
        await withCheckedContinuation {
            waitContinuation = $0
            isHeld = true
            heldContinuation?.resume()
            heldContinuation = nil
        }
    }

    func waitUntilHeld() async {
        if isHeld { return }
        await withCheckedContinuation { heldContinuation = $0 }
    }

    func release() {
        waitContinuation?.resume()
        waitContinuation = nil
    }
}
