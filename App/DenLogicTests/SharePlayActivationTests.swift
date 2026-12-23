import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("SharePlay activation outcomes")
struct SharePlayActivationTests {
    private let activity = DenWatchActivity(
        tmdbID: 550, mediaType: "movie", title: "Example", episodeTitle: nil,
        season: nil, episode: nil
    )

    @Test("the activation boundary preserves every typed outcome")
    func typedOutcomes() async {
        let outcomes: [SharePlayActivationOutcome] = [.started, .cancelled, .unavailable, .failed]
        for expected in outcomes {
            let center = DenSharePlayCenter(activation: { _ in expected })
            #expect(await center.activate(activity) == expected)
        }
    }

    @Test("only unavailable and failed outcomes need a recovery notice")
    func noticePolicy() {
        #expect(SharePlayActivationNotice(.started) == nil)
        #expect(SharePlayActivationNotice(.cancelled) == nil)
        #expect(SharePlayActivationNotice(.unavailable) == .unavailable)
        #expect(SharePlayActivationNotice(.failed) == .failed)
    }

    @Test("an activation result cannot publish after its player loses ownership")
    func ownershipFence() async {
        let gate = SharePlayActivationGate()
        let request = SharePlayActivationRequest()
        var ownsPlayer = true
        var received: SharePlayActivationOutcome?
        let started = request.start(
            activate: gate.activate,
            stillOwnsPlayer: { ownsPlayer },
            receive: { received = $0 }
        )
        #expect(started)
        await gate.waitForArrival()

        ownsPlayer = false
        gate.release(.failed)
        await gate.waitForCompletion()

        #expect(received == nil)
        #expect(!request.isRunning)
    }
}

@MainActor
private final class SharePlayActivationGate {
    private var arrived = false
    private var completed = false
    private var continuation: CheckedContinuation<SharePlayActivationOutcome, Never>?

    func activate() async -> SharePlayActivationOutcome {
        arrived = true
        let outcome = await withCheckedContinuation { continuation = $0 }
        completed = true
        return outcome
    }

    func release(_ outcome: SharePlayActivationOutcome) {
        continuation?.resume(returning: outcome)
        continuation = nil
    }

    func waitForArrival() async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while !arrived, clock.now < deadline { await Task.yield() }
        if !arrived { Issue.record("Timed out waiting for SharePlay activation") }
    }

    func waitForCompletion() async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while !completed, clock.now < deadline { await Task.yield() }
        if !completed { Issue.record("Timed out waiting for SharePlay activation completion") }
        await Task.yield()
    }
}
