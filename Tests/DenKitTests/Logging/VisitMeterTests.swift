@testable import DenKit
import Foundation
import Testing

@Suite("Per-screen visit meter")
struct VisitMeterTests {
    // MARK: Latency

    @Test("percentiles are nearest-rank over the samples, in any order")
    func percentiles() throws {
        let hundred = try #require(VisitMeter.Latency((1...100).shuffled()))
        #expect(hundred == .init(count: 100, p50: 50, p95: 95, max: 100))
        let four = try #require(VisitMeter.Latency([40, 10, 30, 20]))
        #expect(four.p50 == 20, "the 2nd of 4, not an average of the middle two")
        #expect(four.p95 == 40)
        let twenty = try #require(VisitMeter.Latency(Array(1...19) + [900]))
        #expect(twenty.p95 == 19, "one outlier in twenty is the max, not the 95th percentile")
        #expect(twenty.max == 900)
        #expect(VisitMeter.Latency([7]) == .init(count: 1, p50: 7, p95: 7, max: 7))
        #expect(VisitMeter.Latency([]) == nil)
    }

    @Test("a visit's focus samples drain into count, p50, p95 and max, and the next visit starts empty")
    func focusDrain() {
        let meter = VisitMeter()
        for _ in 0..<5 { meter.focusMoved() }
        [120, 30, 60, 45].forEach(meter.recordFocus)
        [140, 50, 80, 61].forEach(meter.recordFocusFrame)
        let visit = meter.drain()
        #expect(visit.focusMoves == 5)
        #expect(visit.focus == .init(count: 4, p50: 45, p95: 120, max: 120))
        #expect(visit.focusFrame == .init(count: 4, p50: 61, p95: 140, max: 140))
        #expect(meter.drain() == VisitMeter.Visit())
    }

    // MARK: Requests

    @Test("concurrent requests: the peak is how many ran at once, cancellations counted, each kind tallied")
    func concurrentRequests() async {
        let meter = VisitMeter()
        let gate = Gate(count: 8)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask {
                    let kind: VisitMeter.RequestKind = index < 5 ? .catalog : .stream
                    _ = try? await meter.track(kind) {
                        await gate.arrive()   // every request is running before any finishes
                        if index == 6 { throw CancellationError() }
                        if index == 7 { throw URLError(.cancelled) }
                        if index == 4 { throw URLError(.timedOut) }
                        return index
                    }
                }
            }
        }
        let visit = meter.drain()
        #expect(visit.maxInFlight == 8)
        #expect(visit.requests == [.catalog: 5, .stream: 3])
        #expect(visit.cancelled == 2, "a timeout is a failure, not a cancellation")
        #expect(meter.drain() == VisitMeter.Visit(), "nothing still running, so the next visit starts at zero")
    }

    @Test("requests that only overlap in pairs peak at two")
    func sequentialPeak() {
        let meter = VisitMeter()
        meter.begin(.details)
        meter.begin(.externalIDs)
        meter.end(cancelled: false)
        meter.begin(.other)
        meter.end(cancelled: true)
        meter.end(cancelled: false)
        let visit = meter.drain()
        #expect(visit.maxInFlight == 2)
        #expect(visit.cancelled == 1)
        #expect(visit.requests == [.details: 1, .externalIDs: 1, .other: 1])
    }

    @Test("a request still running when the screen changes counts toward the next visit's peak")
    func carriesOver() {
        let meter = VisitMeter()
        meter.begin(.stream)
        #expect(meter.drain().maxInFlight == 1)
        meter.begin(.prepare)
        let next = meter.drain()
        #expect(next.maxInFlight == 2)
        #expect(next.requests == [.prepare: 1], "the earlier request was counted against the visit it started in")
        meter.end(cancelled: false)
        meter.end(cancelled: false)
        #expect(meter.drain().maxInFlight == 2, "the peak of the visit they ran in")
        #expect(meter.drain().maxInFlight == 0)
    }

    @Test("a cancelled task's request counts as cancelled even when the transport throws its own error")
    func taskCancellation() async {
        let meter = VisitMeter()
        let task = Task {
            try await meter.track(.catalog) { () async throws -> Int in
                try? await Task.sleep(for: .seconds(30))
                throw URLError(.networkConnectionLost)
            }
        }
        task.cancel()
        _ = await task.result
        #expect(meter.drain().cancelled == 1)
    }

    @Test("request kinds come from a closed set")
    func kinds() {
        #expect(VisitMeter.RequestKind(addonResource: "stream") == .stream)
        #expect(VisitMeter.RequestKind(addonResource: "prepare") == .prepare)
        #expect(VisitMeter.RequestKind(addonResource: "catalog") == .catalog)
        #expect(VisitMeter.RequestKind(addonResource: "meta") == .other)
        #expect(VisitMeter.RequestKind(tmdbPath: "/movie/157336") == .details)
        #expect(VisitMeter.RequestKind(tmdbPath: "/tv/1399") == .details)
        #expect(VisitMeter.RequestKind(tmdbPath: "/tv/1399/external_ids") == .externalIDs)
        #expect(VisitMeter.RequestKind(tmdbPath: "/tv/1399/season/1") == .other)
        #expect(VisitMeter.RequestKind(tmdbPath: "/search/multi") == .other)
    }

    @Test("the line's parts carry the counts and no parenthesis")
    func parts() {
        var visit = VisitMeter.Visit()
        visit.focusMoves = 28
        visit.focus = VisitMeter.Latency([40, 40, 120, 300])
        visit.focusFrame = VisitMeter.Latency([56, 60, 140, 320])
        visit.requests = [.catalog: 20, .stream: 2, .externalIDs: 3]
        visit.maxInFlight = 6
        visit.cancelled = 3
        visit.syncCoreCalls = 120
        visit.touches = VisitMeter.Latency([9, 12])
        #expect(visit.parts == [
            "focus 28 moves, 4 timed p50 40ms p95 300ms max 300ms, to frame p50 60ms p95 320ms max 320ms",
            "touches 2 p50 9ms p95 12ms max 12ms",
            "requests 25, max 6 in flight, 3 cancelled: stream 2, catalog 20, external_ids 3",
            "sync core 120 calls"
        ])
        #expect(!visit.parts.joined().contains("("))
        #expect(VisitMeter.Visit().parts.isEmpty)
    }

    // MARK: Press pairing

    @Test("a press pairs with the next move its way, timed from the press's event time")
    func pressThenMove() {
        var matcher = FocusPressMatcher()
        #expect(matcher.press(.right, pressedAt: 10.0, deliveredAt: 10.3) == nil)
        #expect(matcher.moved([.left], at: 10.4) == nil, "a move the other way is not this press's")
        let match = matcher.moved([.right], at: 10.5)
        #expect(match?.milliseconds == 500)
        #expect(matcher.moved([.right], at: 10.6) == nil, "a held arrow's repeat has no press of its own")
    }

    @Test("a move committed before the observer saw the press still pairs with it")
    func moveThenPress() {
        var matcher = FocusPressMatcher()
        #expect(matcher.moved([.down], at: 20.08) == nil)
        #expect(matcher.press(.down, pressedAt: 20.0, deliveredAt: 20.1)?.milliseconds == 80)
        #expect(matcher.moved([.up], at: 30.0) == nil)
        #expect(matcher.press(.up, pressedAt: 30.01, deliveredAt: 30.02) == nil,
                "a move from before the press happened was not caused by it")
    }

    @Test("a press that moves nothing expires, and a newer press replaces it")
    func expiry() {
        var matcher = FocusPressMatcher()
        _ = matcher.press(.right, pressedAt: 1.0, deliveredAt: 1.0)
        #expect(matcher.moved([.right], at: 1.0 + FocusPressMatcher.window + 0.1) == nil)
        _ = matcher.press(.left, pressedAt: 5.0, deliveredAt: 5.0)
        _ = matcher.press(.left, pressedAt: 6.0, deliveredAt: 6.0)
        #expect(matcher.moved([.left], at: 6.25)?.milliseconds == 250)
    }
}

/// Holds every arriving task until `count` have arrived.
private actor Gate {
    private let count: Int
    private var arrived = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(count: Int) { self.count = count }

    func arrive() async {
        arrived += 1
        guard arrived < count else {
            waiting.forEach { $0.resume() }
            waiting.removeAll()
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }
}
