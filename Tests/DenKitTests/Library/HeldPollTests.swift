import Foundation
import Synchronization
import Testing
@testable import DenKit

/// `HeldPoll`: the foreground loop over den-edge's held reads (library `/changes?wait=`, `POST /inbox/drain?wait=`).
@Suite("Held poll")
struct HeldPollTests {
    private let poll = HeldPoll(interval: .seconds(30))

    @Test("a change polls again a second after it was asked; a held quiet answer at once; anything else waits")
    func test_delay() {
        #expect(poll.delay(after: .changed, took: .milliseconds(200)) == .milliseconds(800))
        #expect(poll.delay(after: .changed, took: .seconds(9)) == .zero)
        #expect(poll.delay(after: .quiet, took: .seconds(25)) == .zero, "held until den-edge's timeout")
        #expect(poll.delay(after: .quiet, took: .milliseconds(300)) == .milliseconds(29_700), "not held")
        #expect(poll.delay(after: .quiet, took: .seconds(40)) == .zero)
        #expect(poll.delay(after: .unheld, took: .seconds(20)) == .seconds(10), "slow, but never held")
        #expect(poll.delay(after: .failed, took: .milliseconds(300)) == .seconds(30))
        #expect(poll.delay(after: .failed, took: .seconds(35)) == .seconds(30), "a slow failure is no held answer")
    }

    private struct Ran {
        let polls: Int
        let pauses: [Duration]
        let thens: [HeldPoll.Outcome]
    }

    /// Runs polls answering `outcomes` in turn, each taking `took` of fake time, until they run out; returns how many
    /// ran, the pauses between them and what followed each.
    private func run(_ outcomes: [HeldPoll.Outcome], took: TimeInterval) async -> Ran {
        let time = TestTimeSource()
        let sleeper = RecordingSleeper()
        let count = Mutex(0)
        let thens = Mutex<[HeldPoll.Outcome]>([])
        await Task {
            await poll.run(time: time, sleep: { pause in
                try await sleeper.sleep(pause)
                time.advance(by: pause.seconds)
            }, poll: {
                time.advance(by: took)
                let index = count.withLock { $0 += 1; return $0 - 1 }
                if index == outcomes.count - 1 { withUnsafeCurrentTask { $0?.cancel() } }
                return outcomes[index]
            }, then: { answer in
                time.advance(by: 20)   // a slow sync must not pass for a held answer
                thens.withLock { $0.append(answer) }
            })
        }.value
        return Ran(polls: count.withLock { $0 }, pauses: sleeper.delays, thens: thens.withLock { $0 })
    }

    /// Within a millisecond: the fake clock is a `Date`, whose sub-second arithmetic isn't exact.
    private func close(_ pauses: [Duration], _ expected: [Duration]) -> Bool {
        pauses.count == expected.count && zip(pauses, expected).allSatisfy { abs(($0 - $1).seconds) < 0.001 }
    }

    @Test("early empty answers — a cap, an old den-edge — never spin: each waits out the old cadence")
    func test_noSpinWhenNotHeld() async {
        let ran = await run(Array(repeating: .quiet, count: 4), took: 0.1)
        #expect(ran.polls == 4)
        #expect(close(ran.pauses, Array(repeating: .milliseconds(29_900), count: 3)), "\(ran.pauses)")
        #expect(ran.thens == [.quiet, .quiet, .quiet], "a poll cancelled under it runs nothing after it")
    }

    @Test("a failure that outlasts a hold is no held answer: each waits a whole interval")
    func test_slowFailureWaitsTheInterval() async {
        let ran = await run(Array(repeating: .failed, count: 4), took: 35)
        #expect(ran.polls == 4)
        #expect(close(ran.pauses, Array(repeating: .seconds(30), count: 3)), "\(ran.pauses)")
        #expect(ran.thens == [.failed, .failed, .failed])
    }

    @Test("a slow answer known not to be held — a missing library — keeps the cadence from when it was asked")
    func test_unheldKeepsTheCadence() async {
        let ran = await run(Array(repeating: .unheld, count: 3), took: 20)
        #expect(close(ran.pauses, [.seconds(10), .seconds(10)]), "\(ran.pauses)")
    }

    @Test("held quiet answers follow each other at once, and each runs what follows it")
    func test_heldQuietPollsAgainAtOnce() async {
        let ran = await run([.quiet, .quiet, .quiet], took: 25)
        #expect(ran.polls == 3)
        #expect(ran.pauses.isEmpty)
        #expect(ran.thens == [.quiet, .quiet])
    }

    @Test("a change runs what follows it, then polls again a second after it was asked")
    func test_changePollsAgainSoon() async {
        let ran = await run([.changed, .changed, .changed], took: 0.25)
        #expect(ran.polls == 3)
        #expect(close(ran.pauses, [.milliseconds(750), .milliseconds(750)]), "\(ran.pauses)")
        #expect(ran.thens == [.changed, .changed])
    }

    @Test("a poll that answers cancelled — its owner replaced — ends the loop with nothing after it")
    func test_cancelledEndsTheLoop() async {
        let time = TestTimeSource()
        let sleeper = RecordingSleeper()
        let polls = Mutex(0)
        let thens = Mutex(0)
        await poll.run(time: time, sleep: { try await sleeper.sleep($0) }, poll: {
            polls.withLock { $0 += 1 }
            return .cancelled
        }, then: { _ in thens.withLock { $0 += 1 } })
        #expect(polls.withLock { $0 } == 1)
        #expect(thens.withLock { $0 } == 0)
        #expect(sleeper.delays.isEmpty)
    }

    // MARK: - Two held reads as one poll

    @Test("one read's early failure leaves the other's hold running, and its later change answers")
    func test_togetherEarlyFailureThenChange() async {
        let household = HeldRead()
        let profile = HeldRead()
        let together = Task { await HeldPoll.together([{ await household.wait() }, { await profile.wait() }]) }
        await household.started()
        await profile.started()
        await household.finish(.failed)
        await profile.finish(.changed)
        #expect(await together.value == .changed)
        #expect(await !profile.wasCancelled, "the healthy hold was not cut short")
    }

    @Test("the first change answers at once, and the other read is cancelled and drained")
    func test_togetherChangeCancelsTheOther() async {
        let household = HeldRead()
        let profile = HeldRead()
        let together = Task { await HeldPoll.together([{ await household.wait() }, { await profile.wait() }]) }
        await household.started()
        await profile.started()
        await household.finish(.changed)
        #expect(await together.value == .changed)
        #expect(await profile.wasCancelled)
        #expect(await profile.returned, "drained before the answer")
    }

    @Test("with no change, the least healthy answer paces the poll", arguments: [
        ([HeldPoll.Outcome.quiet, .quiet], HeldPoll.Outcome.quiet),
        ([.failed, .quiet], .failed),
        ([.quiet, .failed], .failed),
        ([.unheld, .quiet], .quiet),
        ([.unheld, .unheld], .unheld),
        ([.unheld, .failed], .failed),
    ])
    func test_togetherWithoutChange(answers: [HeldPoll.Outcome], expected: HeldPoll.Outcome) async {
        let reads: [@Sendable () async -> HeldPoll.Outcome] = answers.map { answer in { answer } }
        #expect(await HeldPoll.together(reads) == expected)
    }

    @Test("cancelling the poll cancels both held reads promptly")
    func test_togetherCancellation() async {
        let household = HeldRead()
        let profile = HeldRead()
        let together = Task { await HeldPoll.together([{ await household.wait() }, { await profile.wait() }]) }
        await household.started()
        await profile.started()
        together.cancel()
        #expect(await together.value == .cancelled)
        #expect(await household.wasCancelled)
        #expect(await profile.wasCancelled)
    }
}

/// One held read under the test's control: it answers what `finish` says, or `.cancelled` when its task is.
private actor HeldRead {
    private var continuation: CheckedContinuation<HeldPoll.Outcome, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var wasCancelled = false
    private(set) var returned = false

    func wait() async -> HeldPoll.Outcome {
        let outcome: HeldPoll.Outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<HeldPoll.Outcome, Never>) in
                if Task.isCancelled {
                    wasCancelled = true
                    continuation.resume(returning: .cancelled)
                } else {
                    self.continuation = continuation
                    waiters.forEach { $0.resume() }
                    waiters.removeAll()
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
        returned = true
        return outcome
    }

    /// Returns once the read is being held.
    func started() async {
        guard continuation == nil, !returned else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func finish(_ outcome: HeldPoll.Outcome) {
        continuation?.resume(returning: outcome)
        continuation = nil
    }

    private func cancel() {
        wasCancelled = true
        continuation?.resume(returning: .cancelled)
        continuation = nil
    }
}
