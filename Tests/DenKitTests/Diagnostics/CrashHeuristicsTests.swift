import Foundation
import Testing
@testable import DenKit

@Suite("CrashHeuristics (CC-02)")
struct CrashHeuristicsTests {
    private let seen = Date(timeIntervalSince1970: 10_000)

    @Test("no receipt → first launch")
    func test_firstLaunch() {
        #expect(CrashHeuristics.classify(nil) == .firstLaunch)
    }

    @Test("a backgrounded session ending is normal")
    func test_endedInBackground() {
        #expect(CrashHeuristics.classify(.init(phase: .background, lastSeen: seen)) == .endedInBackground)
    }

    /// The bug this replaces: a flag set on background and never cleared until the next launch made every
    /// crash after the first Home-screen trip look clean. The receipt goes back to foreground on return.
    @Test("returning to the foreground re-arms detection")
    func test_foregroundAfterBackground() {
        var receipt = CrashHeuristics.Receipt(phase: .background, lastSeen: seen)
        receipt.phase = .foreground
        receipt.lastSeen = seen + 600
        #expect(CrashHeuristics.classify(receipt) == .diedInForeground(lastSeen: seen + 600, afterMemoryWarning: false))
    }

    @Test("a recent memory warning is attached; an old one isn't")
    func test_memoryWarning() {
        let recent = CrashHeuristics.Receipt(phase: .foreground, lastSeen: seen, memoryWarningAt: seen - 30)
        #expect(CrashHeuristics.classify(recent) == .diedInForeground(lastSeen: seen, afterMemoryWarning: true))
        let old = CrashHeuristics.Receipt(phase: .foreground, lastSeen: seen, memoryWarningAt: seen - 3600)
        #expect(CrashHeuristics.classify(old) == .diedInForeground(lastSeen: seen, afterMemoryWarning: false))
    }
}
