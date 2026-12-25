import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

extension PairedLibrarySessionTests {
    @Test("notePresentationPainted wakes cached-profile control reconciliation without waiting out the fallback delay")
    func notePresentationPaintedWakesReconciliationImmediately() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        try injectProfiles(into: edge)
        let cached = item(991_201, "Cached before first paint")
        try injectApprovals([cached.identifier], kid: kidID, into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }

        let firstStart = Task { await first.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await firstStart.value
        #expect(await first.paired.selectProfile(kidID) == .activated)
        await first.paired.library?.addToWatchlist(cached)
        await first.paired.library?.refresh()
        await first.paired.scheduledSyncFinished()
        first.paired.deactivate()

        await gate.arm()
        let relaunched = try await makeSession(edge: edge, root: first.root)
        // A long fallback cap makes a quick wake-up prove the first-paint signal actually drove reconciliation.
        relaunched.paired.firstPaintFallbackDelay = .seconds(5)
        relaunched.paired.onPresentationPublished = {
            relaunched.paired.notePresentationPainted()
        }
        let started = ContinuousClock.now
        let reconciliation = Task { await relaunched.paired.start() }
        await gate.waitUntilEntered()
        let elapsed = started.duration(to: .now)
        #expect(elapsed < .seconds(2), "control reconciliation must start on first paint instead of sleeping 5 s")

        await gate.release()
        await reconciliation.value
        #expect(relaunched.paired.status == .ready)
        relaunched.paired.deactivate()
    }

    @Test("deactivating while waiting for first paint exits cleanly without hanging")
    func deactivateResumesFirstPaintWaiter() async throws {
        let gate = RequestGate()
        let edge = RuntimeEdge(gate: gate)
        try injectProfiles(into: edge)
        let cached = item(991_202, "Deactivated during first paint")
        try injectApprovals([cached.identifier], kid: kidID, into: edge)
        let first = try await makeSession(edge: edge)
        defer { try? FileManager.default.removeItem(at: first.root) }

        let firstStart = Task { await first.paired.start() }
        await gate.waitUntilEntered()
        await gate.release()
        await firstStart.value
        #expect(await first.paired.selectProfile(kidID) == .activated)
        await first.paired.library?.addToWatchlist(cached)
        await first.paired.library?.refresh()
        await first.paired.scheduledSyncFinished()
        first.paired.deactivate()

        let relaunched = try await makeSession(edge: edge, root: first.root)
        relaunched.paired.firstPaintFallbackDelay = .seconds(5)
        relaunched.paired.onPresentationPublished = {
            Task { @MainActor in relaunched.paired.deactivate() }
        }
        let started = ContinuousClock.now
        await relaunched.paired.start()
        let elapsed = started.duration(to: .now)
        #expect(elapsed < .seconds(2), "deactivate() must wake any pending first-paint waiter immediately")
    }
}
