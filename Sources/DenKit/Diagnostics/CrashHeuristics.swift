import Foundation

/// Crash/abnormal-termination heuristics (CC-02).
///
/// **Platform note:** MetricKit's `MXCrashDiagnostic`/`MXHangDiagnostic` subscriber
/// API is *not available on tvOS* (iOS-only), contrary to an earlier SPEC note. On
/// tvOS the running app keeps a small receipt current (its phase, a heartbeat, its last
/// memory warning) and the next launch judges how the session ended from it; this is the
/// pure, tested core.
public enum CrashHeuristics {
    /// Where the app was when it last wrote its receipt.
    public enum Phase: String, Codable, Sendable {
        case foreground, background
    }

    /// What the running app keeps current for the next launch to read.
    public struct Receipt: Codable, Equatable, Sendable {
        public var phase: Phase
        /// Last proof of life: every phase change, and a heartbeat while in front.
        public var lastSeen: Date
        public var memoryWarningAt: Date?

        public init(phase: Phase, lastSeen: Date, memoryWarningAt: Date? = nil) {
            self.phase = phase
            self.lastSeen = lastSeen
            self.memoryWarningAt = memoryWarningAt
        }
    }

    public enum Outcome: Equatable, Sendable {
        case firstLaunch
        /// Ended while backgrounded: tvOS reclaiming a suspended app, or the viewer closing it. Normal.
        case endedInBackground
        /// Ended while on screen: a crash, a hang the watchdog killed, or an out-of-memory kill. tvOS has no
        /// way to quit an app that is in front, so this is never the viewer's doing.
        case diedInForeground(lastSeen: Date, afterMemoryWarning: Bool)
    }

    /// How the previous session ended. A foreground receipt means the app never got to say it was leaving.
    ///
    /// A single clean-exit flag used to stand in for this, set when the app backgrounded and cleared only
    /// at launch — so after the first trip to the Home screen every later crash in that process read as a
    /// clean exit.
    public static func classify(_ receipt: Receipt?, memoryWarningWindow: TimeInterval = 120) -> Outcome {
        guard let receipt else { return .firstLaunch }
        switch receipt.phase {
        case .background:
            return .endedInBackground
        case .foreground:
            let warned = receipt.memoryWarningAt.map { receipt.lastSeen.timeIntervalSince($0) <= memoryWarningWindow }
            return .diedInForeground(lastSeen: receipt.lastSeen, afterMemoryWarning: warned ?? false)
        }
    }
}
