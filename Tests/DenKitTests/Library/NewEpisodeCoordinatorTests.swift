import Foundation
import Synchronization
import Testing
@testable import DenKit

@Suite("New episode trigger coordination")
struct NewEpisodeCoordinatorTests {
    private let series = TMDBID(259909)
    private let now = ISO8601DateFormatter().date(from: "2026-10-31T07:00:00Z")!

    /// den-core's answer for a viewer caught up on Dexter: Resurrection the day after S2E1 came out.
    private var news: [NewEpisodePolicy.New] {
        [NewEpisodePolicy.New(series: series, title: "Dexter: Resurrection",
                              coord: EpisodeCoord(season: 2, episode: 1), released: EpisodeCoord(season: 2, episode: 1),
                              service: "Paramount+")]
    }

    private final class Count: Sendable {
        private let value = Mutex(0)
        @discardableResult func increment() -> Int { value.withLock { $0 += 1; return $0 } }
        var current: Int { value.withLock { $0 } }
    }

    private actor Gate {
        private var open = false
        private var held = 0
        private var blocked: [CheckedContinuation<Void, Never>] = []
        private var observers: [CheckedContinuation<Void, Never>] = []

        func hold() async {
            guard !open else { return }
            held += 1
            let waiting = observers
            observers.removeAll()
            waiting.forEach { $0.resume() }
            await withCheckedContinuation { blocked.append($0) }
        }

        func waitUntilHeld() async {
            guard held == 0 else { return }
            await withCheckedContinuation { observers.append($0) }
        }

        func release() {
            open = true
            let waiting = blocked
            blocked.removeAll()
            waiting.forEach { $0.resume() }
        }
    }

    private func suite() -> String {
        let name = "den.tests.newEpisodeCoordinator.\(UUID().uuidString)"
        UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        return name
    }

    private func makeMonitor(suite: String, scope: String, writes: Count = Count()) -> NewEpisodeMonitor {
        let now = now
        return NewEpisodeMonitor(suiteName: suite, scope: scope, now: { now }, didWrite: { writes.increment() })
    }

    /// A source search that finds sources, counted, and held at `gate` until it opens.
    private func search(_ searches: Count, gate: Gate? = nil) -> @Sendable (TMDBID, EpisodeCoord) async -> Bool {
        { _, _ in
            searches.increment()
            if let gate { await gate.hold() }
            return true
        }
    }

    @Test("overlapping Home and background triggers share the source search, write and notification claim")
    func overlappingTriggers() async {
        let name = suite()
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let gate = Gate()
        let searches = Count(), writes = Count()
        let monitor = makeMonitor(suite: name, scope: "household:A:profile:owner:owner", writes: writes)
        let coordinator = NewEpisodeTriggerCoordinator()
        let news = news, search = search(searches, gate: gate)
        let operation: @Sendable () async -> [NewEpisode] = { await monitor.check(news, search: search) }

        let home = Task { await coordinator.run(authority: "A-owner", operation: operation) }
        await gate.waitUntilHeld()
        let background = Task { await coordinator.run(authority: "A-owner", operation: operation) }
        await Task.yield()
        await gate.release()
        let first = await home.value
        let second = await background.value

        #expect(first.map(\.code) == ["S2E1"] && second == first)
        #expect(searches.current == 1)
        #expect(writes.current == 1)
        let one = await monitor.claimNotifications(first)
        let duplicate = await monitor.claimNotifications(second)
        #expect(one.map(\.code) == ["S2E1"] && duplicate.isEmpty)
        #expect(writes.current == 1, "a transient claim performs no durable write")
        guard let firstClaim = one.first else { return }
        await monitor.releaseNotification(firstClaim)
        let retry = await monitor.claimNotifications([])
        #expect(retry.map(\.code) == ["S2E1"], "an existing unnotified find is retried without a fresh result")
        guard let retryClaim = retry.first else { return }
        await monitor.commitNotification(retryClaim)
        #expect(writes.current == 2, "successful delivery adds exactly one durable dedupe write")
        #expect(await monitor.claimNotifications([]).isEmpty)

        let reopened = makeMonitor(suite: name, scope: "household:A:profile:owner:owner")
        #expect(await reopened.current().map(\.code) == ["S2E1"])
    }

    @Test("one cancelled monitor waiter cannot cancel a shared check needed by another waiter")
    func monitorWaiterCancellation() async throws {
        let name = suite()
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let gate = Gate()
        let searches = Count(), writes = Count()
        let monitor = makeMonitor(suite: name, scope: "household:A:profile:owner:owner", writes: writes)
        let news = news, search = search(searches, gate: gate)
        let operation: @Sendable () async -> [NewEpisode] = { await monitor.check(news, search: search) }

        let cancelled = Task { await operation() }
        await gate.waitUntilHeld()
        let retained = Task { await operation() }
        for _ in 0..<100 {
            if await monitor.activeFlightWaiterCount() == 2 { break }
            await Task.yield()
        }
        try #require(await monitor.activeFlightWaiterCount() == 2)
        cancelled.cancel()
        await gate.release()

        #expect(await cancelled.value.isEmpty)
        #expect(await retained.value.map(\.code) == ["S2E1"])
        #expect(searches.current == 1 && writes.current == 1)
    }

    @Test("an expired background waiter does not cancel the overlapping foreground pass")
    func overlappingBackgroundExpiration() async {
        let name = suite()
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let gate = Gate()
        let searches = Count(), writes = Count()
        let monitor = makeMonitor(suite: name, scope: "household:A:profile:owner:owner", writes: writes)
        let coordinator = NewEpisodeTriggerCoordinator()
        let news = news, search = search(searches, gate: gate)
        let operation: @Sendable () async -> [NewEpisode] = { await monitor.check(news, search: search) }

        let foreground = Task { await coordinator.run(authority: "A-owner", operation: operation) }
        await gate.waitUntilHeld()
        let background = Task { await coordinator.run(authority: "A-owner", operation: operation) }
        await Task.yield()
        background.cancel()
        await gate.release()

        #expect(await foreground.value.map(\.code) == ["S2E1"])
        #expect(await background.value.isEmpty)
        #expect(searches.current == 1 && writes.current == 1)
        #expect(await monitor.current().map(\.code) == ["S2E1"])
    }

    @Test("household replacement cancels A even when B with the same Owner id completes first")
    func replacementFencesLateWork() async {
        let name = suite()
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let gate = Gate()
        let writesA = Count(), writesB = Count()
        let a = makeMonitor(suite: name, scope: "household:A:profile:owner:owner", writes: writesA)
        let b = makeMonitor(suite: name, scope: "household:B:profile:owner:owner", writes: writesB)
        let coordinator = NewEpisodeTriggerCoordinator()
        let news = news, held = search(Count(), gate: gate), open = search(Count())
        let first = Task {
            await coordinator.run(authority: "A-owner-runtime-1") { await a.check(news, search: held) }
        }
        await gate.waitUntilHeld()
        let replacement = Task {
            await coordinator.run(authority: "B-owner-runtime-1") { await b.check(news, search: open) }
        }
        let bResult = await replacement.value
        #expect(bResult.map(\.code) == ["S2E1"])
        await gate.release()
        #expect(await first.value.isEmpty)
        #expect(writesA.current == 0 && writesB.current == 1)
        #expect(await a.current().isEmpty)
        #expect(await b.current().map(\.code) == ["S2E1"])
    }

    @Test("same viewer runtime replacement starts before an uncancellable old transport returns")
    func runtimeReplacementDoesNotJoinCancelledMonitorFlight() async {
        let name = suite()
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let gate = Gate(), searches = Count(), writes = Count()
        let monitor = makeMonitor(suite: name, scope: "household:A:profile:owner:owner", writes: writes)
        let coordinator = NewEpisodeTriggerCoordinator()
        let news = news
        let search: @Sendable (TMDBID, EpisodeCoord) async -> Bool = { _, _ in
            if searches.increment() == 1 { await gate.hold() }
            return true
        }
        let old = Task {
            await coordinator.run(authority: "A-owner-runtime-1") { await monitor.check(news, search: search) }
        }
        await gate.waitUntilHeld()
        let replacement = Task {
            await coordinator.run(authority: "A-owner-runtime-2") { await monitor.check(news, search: search) }
        }
        #expect(await replacement.value.map(\.code) == ["S2E1"])
        #expect(searches.current == 2 && writes.current == 1)
        await gate.release()
        #expect(await old.value.isEmpty)
        #expect(await monitor.current().map(\.code) == ["S2E1"])
    }

    @Test("background expiration makes no partial write and the next trigger retries")
    func cancellationThenRetry() async {
        let name = suite()
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let gate = Gate(), writes = Count(), searches = Count()
        let monitor = makeMonitor(suite: name, scope: "household:A:profile:owner:owner", writes: writes)
        let coordinator = NewEpisodeTriggerCoordinator()
        let news = news, held = search(searches, gate: gate), open = search(searches)
        let expired = Task {
            await coordinator.run(authority: "A-owner") { await monitor.check(news, search: held) }
        }
        await gate.waitUntilHeld()
        expired.cancel()
        await gate.release()
        #expect(await expired.value.isEmpty)
        #expect(writes.current == 0, "a search answered after cancellation records nothing")

        let retry = await coordinator.run(authority: "A-owner") { await monitor.check(news, search: open) }
        #expect(retry.map(\.code) == ["S2E1"])
        #expect(writes.current == 1 && searches.current == 2, "the cancelled search started no recheck wait")
    }

    @Test("transient source failure is not throttled, while success is durable")
    func transientRetry() async {
        let name = suite()
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let writes = Count(), searches = Count()
        let monitor = makeMonitor(suite: name, scope: "household:A:profile:owner:owner", writes: writes)
        let news = news
        let failed = await monitor.check(news, search: { _, _ in searches.increment(); return .retry })
        #expect(failed.isEmpty && writes.current == 0)
        let retry = await monitor.check(news, search: { _, _ in searches.increment(); return .found })
        #expect(retry.map(\.code) == ["S2E1"])
        #expect(searches.current == 2 && writes.current == 1)
    }

    @Test("an old same-time notification receipt cannot retract a newer durable commit")
    func notificationReceiptHasUniquePersistedIdentity() async throws {
        let name = suite()
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let scope = "household:A:profile:owner:owner"
        let monitor = makeMonitor(suite: name, scope: scope)
        let fresh = await monitor.check(news, search: { _, _ in NewEpisodeSearchResult.found })
        let firstClaim = try #require(await monitor.claimNotifications(fresh).first)
        let firstReceipt = try #require(await monitor.commitNotification(firstClaim))
        #expect(await monitor.retractNotification(firstReceipt))

        let secondClaim = try #require(await monitor.claimNotifications([]).first)
        let secondReceipt = try #require(await monitor.commitNotification(secondClaim))
        let reopened = makeMonitor(suite: name, scope: scope)

        #expect(await !reopened.retractNotification(firstReceipt),
                "the first receipt must not match a replacement committed at the same injected time")
        #expect(await reopened.claimNotifications([]).isEmpty,
                "rejecting the old receipt must preserve the newer durable dedupe")
        #expect(await reopened.retractNotification(secondReceipt),
                "the replacement token must survive persistence and reopen")
        #expect(await reopened.claimNotifications([]).map(\.code) == ["S2E1"])
    }

    @Test("Coming Up removal clears the durable mark; a later due pass remains throttled")
    func comingUpRemoval() async {
        let name = suite()
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let searches = Count(), writes = Count()
        let monitor = makeMonitor(suite: name, scope: "household:A:profile:owner:owner", writes: writes)
        let news = news
        _ = await monitor.check(news, search: { _, _ in searches.increment(); return .found })
        _ = await monitor.check([], search: { _, _ in NewEpisodeSearchResult.found })
        #expect(await monitor.current().isEmpty)
        let reopened = makeMonitor(suite: name, scope: "household:A:profile:owner:owner")
        #expect(await reopened.current().isEmpty)
        _ = await reopened.check(news, search: { _, _ in searches.increment(); return .found })
        #expect(searches.current == 1, "the existing 30-minute check throttle survives removal")
        #expect(writes.current == 2, "one found write and one removal write")
    }

    @Test("the ambiguous legacy Owner key is retired, never migrated into a household")
    func legacyOwnerRetirement() async {
        let name = suite()
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let legacy = makeMonitor(suite: name, scope: "owner")
        _ = await legacy.check(news, search: { _, _ in NewEpisodeSearchResult.found })
        let defaults = UserDefaults(suiteName: name)!
        #expect(defaults.data(forKey: "den.newEpisodes.v1.owner") != nil)
        let now = now
        let household = NewEpisodeMonitor(
            suiteName: name, scope: "household:B:profile:owner:owner", retiringLegacyScopes: ["owner"],
            now: { now }
        )
        #expect(defaults.data(forKey: "den.newEpisodes.v1.owner") == nil)
        #expect(await household.current().isEmpty)
    }
}
