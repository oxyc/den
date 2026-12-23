import Foundation
import Testing
@testable import DenKit

/// Lets a test decide when the watcher's offline settle ends, so none of these wait on a clock.
private final class SettleGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Error>] = []
    private var requested: [Duration] = []
    var asked: [Duration] {
        lock.lock()
        defer { lock.unlock() }
        return requested
    }

    func sleep(_ duration: Duration) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                requested.append(duration)
                waiting.append(continuation)
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let all = waiting
            waiting = []
            lock.unlock()
            for continuation in all { continuation.resume(throwing: CancellationError()) }
        }
    }

    func end() {
        lock.lock()
        let all = waiting
        waiting = []
        lock.unlock()
        for continuation in all { continuation.resume() }
    }
}

@Suite("NetworkPathWatcher")
@MainActor
struct NetworkPathWatcherTests {
    private final class Recorder {
        var changes: [NetworkPathWatcher.Change] = []
        var online: [Bool] = []
    }

    private func watcher(_ recorder: Recorder, gate: SettleGate = SettleGate()) -> NetworkPathWatcher {
        NetworkPathWatcher(
            sleep: { try await gate.sleep($0) },
            onChange: { recorder.changes.append($0) },
            onOnlineChange: { recorder.online.append($0) }
        )
    }

    private func settled(_ watcher: NetworkPathWatcher, to online: Bool) async {
        while watcher.isOnline != online { await Task.yield() }
    }

    @Test("the first update is a change marked initial; the same path again is not one")
    func firstUpdate() {
        let recorder = Recorder()
        let watcher = watcher(recorder)
        watcher.update(satisfied: true, description: "wifi via 192.168.1.1")
        watcher.update(satisfied: true, description: "wifi via 192.168.1.1")
        #expect(recorder.changes == [.init(isOnline: true, isInitial: true)])
    }

    @Test("a move between two Wi-Fi networks is a change because the gateway differs")
    func gatewayChange() {
        let recorder = Recorder()
        let watcher = watcher(recorder)
        watcher.update(satisfied: true, description: "wifi via 192.168.1.1")
        watcher.update(satisfied: true, description: "wifi via 10.0.0.1")
        #expect(recorder.changes == [.init(isOnline: true, isInitial: true), .init(isOnline: true, isInitial: false)])
    }

    @Test("a change of interface with the path still satisfied is a change, and not an online transition")
    func interfaceChange() {
        let recorder = Recorder()
        let watcher = watcher(recorder)
        watcher.update(satisfied: true, description: "ethernet+wifi")
        watcher.update(satisfied: true, description: "wifi")
        #expect(recorder.changes.count == 2)
        #expect(recorder.online.isEmpty)
    }

    @Test("an outage reports offline only once it has lasted the settle")
    func offlineSettles() async {
        let recorder = Recorder()
        let gate = SettleGate()
        let watcher = watcher(recorder, gate: gate)
        watcher.update(satisfied: true, description: "wifi")
        watcher.update(satisfied: false, description: "no interface")
        #expect(watcher.isOnline)
        #expect(recorder.online.isEmpty)
        while gate.asked.isEmpty { await Task.yield() }
        #expect(gate.asked == [NetworkPathWatcher.offlineSettle])
        gate.end()
        await settled(watcher, to: false)
        #expect(recorder.online == [false])
    }

    @Test("a dip shorter than the settle never reports, and does not retry")
    func blipIsAbsorbed() async {
        let recorder = Recorder()
        let gate = SettleGate()
        let watcher = watcher(recorder, gate: gate)
        watcher.update(satisfied: true, description: "wifi")
        watcher.update(satisfied: false, description: "no interface")
        while gate.asked.isEmpty { await Task.yield() }
        watcher.update(satisfied: true, description: "wifi")
        gate.end()
        await Task.yield()
        #expect(watcher.isOnline)
        #expect(recorder.online.isEmpty)
    }

    @Test("coming back after a settled outage reports online at once, once")
    func backOnlineRetries() async {
        let recorder = Recorder()
        let gate = SettleGate()
        let watcher = watcher(recorder, gate: gate)
        watcher.update(satisfied: true, description: "wifi")
        watcher.update(satisfied: false, description: "no interface")
        while gate.asked.isEmpty { await Task.yield() }
        gate.end()
        await settled(watcher, to: false)

        watcher.update(satisfied: true, description: "wifi")
        watcher.update(satisfied: true, description: "wifi")
        #expect(watcher.isOnline)
        #expect(recorder.online == [false, true])
    }
}
