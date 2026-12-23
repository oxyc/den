import Darwin
import DenKit
import Foundation
import os
import UIKit

/// tvOS-viable crash/abnormal-termination capture (CC-02). MetricKit's diagnostics are iOS-only, so:
///
/// - a **session receipt** (phase + heartbeat + last memory warning) the next launch classifies with
///   `CrashHeuristics`, so a death on screen is told apart from tvOS reclaiming a suspended app;
/// - a **crash marker file**, opened at launch and written from inside the crash — a fatal signal (a Swift
///   trap, a bad access) or an uncaught exception. It contains only a closed classification: backtraces,
///   exception reasons and paths stay in Apple's local system crash report and never enter remote diagnostics;
/// - **memory warnings**, logged with the footprint and remaining headroom at the time.
///
/// Apple retains the detailed system crash report locally; Den sends only the closed classification below.
@MainActor
final class CrashReporter {
    /// Where builds before the receipt file kept it; read once, then removed.
    private static let receiptKey = "den.sessionReceipt"
    /// Headroom below which the end is close enough to say so out loud. tvOS does not reliably warn first —
    /// two out-of-memory kills on this device arrived with no memory warning at all.
    private static let lowHeadroomMB = 400
    /// The receipt's writes, in order and off the main thread. A small file rather than UserDefaults: the heartbeat
    /// rewrites it every 20 s, and every UserDefaults write wakes whatever observes the defaults.
    private static let writer = DispatchQueue(label: "fi.oxy.den.session-receipt", qos: .utility)
    private let receiptURL: URL
    private let log: DenLog
    private var receipt: CrashHeuristics.Receipt
    private let previousFailure: PreviousFailure?
    private let crashMarker: StructuredCrashMarker
    private var heartbeat: Task<Void, Never>?
    private var memoryWatch: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, log: DenLog = .shared,
         markerURL: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
             .appendingPathComponent("den-crash-marker.txt"),
         receiptURL: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
             .appendingPathComponent("den-session-receipt.json")) {
        self.receiptURL = receiptURL
        self.log = log
        let crashMarker = StructuredCrashMarker(markerURL: markerURL)
        self.crashMarker = crashMarker

        let previous = Self.readReceipt(receiptURL)
            ?? defaults.decodeQuarantining(CrashHeuristics.Receipt.self, forKey: Self.receiptKey)
        if defaults.object(forKey: Self.receiptKey) != nil { defaults.removeObject(forKey: Self.receiptKey) }
        var previousFailure: PreviousFailure?
        switch CrashHeuristics.classify(previous) {
        case .firstLaunch, .endedInBackground:
            break
        case .diedInForeground(let lastSeen, let afterMemoryWarning):
            previousFailure = .foregroundDeath
            log.error(.metrics, "previous session died on screen (last seen \(lastSeen.formatted(.iso8601)))"
                      + (afterMemoryWarning ? " shortly after a memory warning — likely an out-of-memory kill" : ""))
        }
        if let marker = crashMarker.previous {
            previousFailure = marker == .exception ? .exception : .signal
            log.error(.metrics, "previous session crashed (\(previousFailure == .exception ? "exception" : "signal"))")
        }
        self.previousFailure = previousFailure

        receipt = CrashHeuristics.Receipt(phase: .foreground, lastSeen: Date())
        save()
        startHeartbeat()
        memoryWatch = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: UIApplication.didReceiveMemoryWarningNotification) {
                self?.noteMemoryWarning()
            }
        }
    }

    /// Called after the app has configured the structured transport. Property initialization intentionally reads
    /// the prior marker earlier than that; retaining this closed classification avoids retaining its raw contents.
    func reportPreviousFailure() {
        guard let previousFailure else { return }
        FailureAudit.report(operation: .uncaught,
                            kind: previousFailure == .foregroundDeath ? .other : .uncaught,
                            errorClass: .unknown, module: .app,
                            uncaught: previousFailure == .foregroundDeath ? nil : true)
    }

    /// The app came to the front (including the first activation after launch).
    func enteredForeground() {
        receipt.phase = .foreground
        receipt.lastSeen = Date()
        save()
        startHeartbeat()
    }

    /// The app left the screen — from here an ending is tvOS reclaiming it, not a crash.
    func enteredBackground() {
        heartbeat?.cancel()
        heartbeat = nil
        receipt.phase = .background
        receipt.lastSeen = Date()
        save()
    }

    private func startHeartbeat() {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                // Twenty seconds, not sixty: the footprint climbs about a hundred megabytes a minute, so a
                // minute's spacing puts only one or two samples either side of a transition — and whether the
                // slope changes when playback starts and stops is the question that decides where to look.
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let self else { return }
                self.receipt.lastSeen = Date()
                self.save()
                // A footprint trace from the app's own side. The engine's memprobe covers playback only, and
                // the memory-warning path never fires on this device, so an out-of-memory kill was preceded in
                // the log by nothing at all — the last line before death was a healthy one.
                if os_proc_available_memory() / 1_048_576 < Self.lowHeadroomMB {
                    self.log.warning(.metrics, "memory low: \(Self.memorySummary())")
                } else {
                    self.log.debug(.metrics, "memory: \(Self.memorySummary())")
                }
            }
        }
    }

    private func noteMemoryWarning() {
        receipt.memoryWarningAt = Date()
        save()
        log.warning(.metrics, "memory warning: \(Self.memorySummary())")
        PerformanceAudit.memoryWarning()
    }

    private func save() {
        let data: Data
        do {
            data = try JSONEncoder().encode(receipt)
        } catch {
            log.error(.metrics, "session receipt write failed: \(error)")
            return
        }
        let url = receiptURL, log = self.log
        Self.writer.async {
            do { try data.write(to: url, options: .atomic) } catch {
                log.error(.metrics, "session receipt write failed: \(error)")
            }
        }
    }

    private static func readReceipt(_ url: URL) -> CrashHeuristics.Receipt? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try JSONDecoder().decode(CrashHeuristics.Receipt.self, from: data)
        } catch {
            DenLog.shared.error(.metrics, "session receipt doesn't decode: \(error)")
            return nil
        }
    }

    /// Footprint and remaining headroom. Headroom is the figure that matters: tvOS sends routine memory
    /// warnings with hundreds of megabytes still free.
    nonisolated static func memorySummary() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let footprint = result == KERN_SUCCESS ? "\(info.phys_footprint / 1_048_576) MB" : "unknown"
        return "footprint \(footprint), headroom \(os_proc_available_memory() / 1_048_576) MB"
    }
}

private enum PreviousFailure: Equatable { case foregroundDeath, signal, exception }
