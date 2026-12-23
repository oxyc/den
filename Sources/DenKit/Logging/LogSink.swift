import Foundation
import Synchronization
import os

/// Severity, ordered so a sink can filter by threshold.
public enum LogLevel: Int, Comparable, Sendable, CaseIterable {
    case debug = 0, info, notice, warning, error
    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool { lhs.rawValue < rhs.rawValue }

    var osLogType: OSLogType {
        switch self {
        case .debug: return .debug
        case .info: return .info
        case .notice: return .default
        case .warning: return .error
        case .error: return .fault
        }
    }
}

/// Per-subsystem categories. One `os.Logger` per category.
public enum LogCategory: String, Sendable, CaseIterable {
    case app, http, tmdb, ratings, reco, ranker, player, subtitle, addon, denedge, library, pairing, auth, config, metrics
    /// The streaming-service directory and channel screens.
    case services
    /// AetherEngine's own diagnostics, forwarded from its `EngineLog.handler`.
    case engine
    /// Navigation breadcrumbs: which screen or tab the viewer was on.
    case ui
    /// Journey durations (launch, a screen's first content, search, play start) and main-thread stalls.
    case perf
}

/// The trust boundary a sink applies to an already-rendered event. Subtitle metadata is deliberately distinct
/// from an ordinary redacted string: the ordinary redactor cannot recognize dialogue or source-provided labels.
public enum LogEventClassification: Sendable, Equatable {
    case general
    case subtitleMetadata
}

/// One already-redacted log record.
public struct LogEvent: Sendable, Equatable {
    public let time: Date
    public let level: LogLevel
    public let category: LogCategory
    public let message: String
    public let classification: LogEventClassification

    /// The ordinary event initializer can mint only the general classification. The subtitle-metadata
    /// initializer is file-private beside `DenLog.subtitle`, so another DenKit caller cannot forge the seal.
    init(time: Date, level: LogLevel, category: LogCategory, message: String) {
        self.time = time
        self.level = level
        self.category = category
        self.message = message
        self.classification = .general
    }

    /// A subtitle-category event is accepted only when it came from the closed typed renderer in `DenLog`.
    var isSafeForSink: Bool { category != .subtitle || classification == .subtitleMetadata }
}

/// Where redacted events go. Default sinks: `OSLogSink` (unified logging) +
/// `RingBufferSink` (feeds the Diagnostics screen, CC-04).
public protocol LogSink: Sendable {
    func write(_ event: LogEvent)
}

/// Bridges to `os.Logger`, one logger per category, mapped to the right `OSLogType`.
public struct OSLogSink: LogSink {
    /// Den's unified-logging subsystem. Fixed rather than the bundle identifier, so `make logs` and the perf
    /// predicates find the app's lines whichever identity the build was signed as.
    public static let defaultSubsystem = "den"
    private let subsystem: String
    public init(subsystem: String = OSLogSink.defaultSubsystem) { self.subsystem = subsystem }

    /// Test seam for the gate immediately in front of unified logging. It deliberately exposes no logger or
    /// message-writing hook: tests can prove a hostile event is refused without writing it to the process log.
    static func accepts(_ event: LogEvent) -> Bool { event.isSafeForSink }

    public func write(_ event: LogEvent) {
        guard Self.accepts(event) else { return }
        let logger = Logger(subsystem: subsystem, category: event.category.rawValue)
        logger.log(level: event.level.osLogType, "\(event.message, privacy: .public)")
    }
}

/// Retains the last `capacity` events in memory for diagnostics + crash reports.
/// Thread-safe by construction (`Mutex`).
public final class RingBufferSink: LogSink, @unchecked Sendable {
    private let capacity: Int
    private let storage = Mutex<[LogEvent]>([])

    public init(capacity: Int = 200) { self.capacity = capacity }

    public func write(_ event: LogEvent) {
        guard event.isSafeForSink else { return }
        storage.withLock { buffer in
            buffer.append(event)
            if buffer.count > capacity { buffer.removeFirst(buffer.count - capacity) }
        }
    }

    /// A snapshot of recent events (oldest → newest), for the bounded inline diagnostics report.
    public func snapshot() -> [LogEvent] { storage.withLock { $0 } }

    public func clear() { storage.withLock { $0.removeAll() } }
}
