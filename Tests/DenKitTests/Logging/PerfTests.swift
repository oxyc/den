import Foundation
import Testing
import os
@testable import DenKit

@Suite("Perf timings")
struct PerfTests {
    /// Waits for the report itself rather than a fixed time, and checks the bounds the watchdog promises: a ping
    /// measures from when it was sent, and on a loaded machine its utility-priority timer can send it late in the
    /// hold, so the report is at least the threshold and at most the hold, never a fixed fraction of it.
    @Test("a blocked monitored queue is reported with how long it was held", .timeLimit(.minutes(1)))
    func test_watchdog_reportsAStall() async throws {
        let (reports, report) = AsyncStream.makeStream(of: Int.self)
        let monitored = DispatchQueue(label: "fi.oxy.den.watchdog.test")
        let watchdog = MainThreadWatchdog(threshold: .milliseconds(250), interval: .milliseconds(20),
                                          monitoredQueue: monitored) { report.yield($0) }
        let held = OSAllocatedUnfairLock<Int>(initialState: 0)
        monitored.async {
            let start = ContinuousClock.now
            // Long enough that a ping sent even 1.7 s late still waits past the threshold.
            Thread.sleep(forTimeInterval: 2.0)
            held.withLock { $0 = Perf.since(start) }
        }
        var first: Int?
        for await ms in reports {
            first = ms
            break
        }
        withExtendedLifetime(watchdog) {}
        let stall = try #require(first)
        #expect(stall >= 250, "reported \(stall)ms, below the threshold it reports at")
        #expect(stall <= held.withLock { $0 } + 50, "reported \(stall)ms for a \(held.withLock { $0 })ms hold")
    }

    @Test("milliseconds keep the sub-second part of a duration")
    func test_milliseconds() {
        #expect(Perf.milliseconds(.milliseconds(1_234)) == 1_234)
        #expect(Perf.milliseconds(.seconds(2)) == 2_000)
    }
}
