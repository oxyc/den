import Foundation

/// The logging facade (CC-01). All Den code logs through this — never `print`,
/// never a raw `os.Logger` — so every message is **redacted** before any sink and
/// captured in the ring buffer. Categories keep subsystems separable.
///
/// Headless-testable: inject a capturing sink + a `TimeSource`; assert the redacted
/// output. The app uses `DenLog.shared` (OSLog + a shared ring buffer).
public final class DenLog: Sendable {
    private let sinks: [any LogSink]
    private let minLevel: LogLevel
    private let redactor: Redactor
    private let time: any TimeSource
    /// Serial, so events reach every sink in the order they were logged. Redaction and the sinks run
    /// here, never on the caller's thread: a debug line costs the caller one string and one enqueue.
    private let queue = DispatchQueue(label: "fi.oxy.den.log", qos: .utility)

    public init(
        sinks: [any LogSink],
        minLevel: LogLevel = .info,
        redactor: Redactor = Redactor(),
        time: any TimeSource = SystemTimeSource()
    ) {
        self.sinks = sinks
        self.minLevel = minLevel
        self.redactor = redactor
        self.time = time
    }

    public func log(_ level: LogLevel, _ category: LogCategory, _ message: @autoclosure () -> String) {
        // Arbitrary strings cannot claim the subtitle category. Dialogue is not secret-shaped, so the generic
        // redactor cannot make such a line safe; only the closed event overload below may mint that classification.
        guard category != .subtitle else { return }
        emit(level, category, message())
    }

    private func emit(_ level: LogLevel, _ category: LogCategory, subtitleMetadata: Bool = false,
                      _ message: @autoclosure () -> String) {
        guard level >= minLevel else { return }
        // Only the raw line and its timestamp are captured here. Every sink (OSLog, the Diagnostics
        // ring buffer, the remote collector) is fed from the queue below, after redaction, so no sink
        // can ever see an unredacted line.
        let raw = message()
        let now = time.now
        let write: @Sendable () -> Void = { [sinks, redactor] in
            let redacted = redactor.redact(raw)
            let event = subtitleMetadata
                ? LogEvent(subtitleMetadataAt: now, level: level, message: redacted)
                : LogEvent(time: now, level: level, category: category, message: redacted)
            for sink in sinks { sink.write(event) }
        }
        // Warnings and errors are rare and are what a crash leaves behind, so they wait until written;
        // the same serial queue keeps them in order with the debug lines before them.
        if level >= .warning { queue.sync(execute: write) } else { queue.async(execute: write) }
    }

    /// Blocks until every line logged so far has been redacted and written to the sinks. For readers of
    /// a sink's contents (the Diagnostics screen, tests); logging itself never waits.
    public func flush() { queue.sync {} }

    /// Debug lines are kept: a build that ships its log to a collector. Diagnostics that cost anything to
    /// gather run only then.
    public var logsDebug: Bool { minLevel <= .debug }

    public func debug(_ category: LogCategory, _ message: @autoclosure () -> String) { log(.debug, category, message()) }
    public func info(_ category: LogCategory, _ message: @autoclosure () -> String) { log(.info, category, message()) }
    public func notice(_ category: LogCategory, _ message: @autoclosure () -> String) { log(.notice, category, message()) }
    public func warning(_ category: LogCategory, _ message: @autoclosure () -> String) { log(.warning, category, message()) }
    public func error(_ category: LogCategory, _ message: @autoclosure () -> String) { log(.error, category, message()) }

    /// Subtitle diagnostics have a closed metadata schema. Unlike the general logger, this overload cannot accept
    /// an arbitrary string, so cue/dialogue content cannot reach any sink through the subtitle boundary.
    public func subtitle(_ level: LogLevel = .info, _ event: SubtitleDiagnosticEvent) {
        emit(level, .subtitle, subtitleMetadata: true, event.message)
    }

    @available(*, unavailable, message: "Use SubtitleDiagnosticEvent; subtitle diagnostics cannot accept strings")
    public func subtitle(_ level: LogLevel = .info, _ message: String) {}

    // MARK: Shared default (app)

    /// The ring buffer behind `shared`, exposed for the Diagnostics screen (CC-04).
    public static let sharedRingBuffer = RingBufferSink(capacity: 300)

    /// Process-wide default logger: OSLog + the shared ring buffer.
    /// The collector for the LAN log sink, read once at startup — the deploy kit's
    /// (`deploy/log-collector.py`, read with `journalctl --namespace=den-device`) on your own server, or
    /// the same script run from a terminal. Unset ⇒ no sink, no
    /// requests, no behaviour change. Debug level while it's on: the point is to see the ordinary chatter
    /// around a failure, not just the failure.
    private static let remoteSink = RemoteLogSink(
        endpoint: remoteLogEndpoint,
        fallbacks: remoteLogEndpoint == nil ? [] : [publicLogEndpoint].compactMap { $0 },
        token: (Bundle.main.object(forInfoDictionaryKey: "DenRemoteLogToken") as? String).flatMap { $0.isEmpty ? nil : $0 })

    /// `den.remoteLogURL` in defaults (a full URL), else the `DenRemoteLogHost` Info.plist key — HOST:PORT,
    /// set from the gitignored Secrets.xcconfig so a device build can carry it without a Settings screen for
    /// a throwaway tool. Host rather than URL because `//` opens a comment in an xcconfig: a scheme written
    /// there silently truncates to "http:", which is exactly how this first shipped sending nothing.
    /// den-edge's `/device-log` on the device API name: the same collector, reached from away from home, for a
    /// build that has one. None when the build names no den-edge.
    private static let publicLogEndpoint = DenServerConfiguration.current.api?.appending(path: "device-log")

    private static var remoteLogEndpoint: URL? {
        if let s = UserDefaults.standard.string(forKey: "den.remoteLogURL"), let url = URL(string: s) { return url }
        #if targetEnvironment(simulator)
        // A simulator — every test run included — isn't the TV, and its lines in the device log read as the TV's.
        // `den.remoteLogURL` above still sends them when that's wanted.
        return nil
        #else
        guard let host = Bundle.main.object(forInfoDictionaryKey: "DenRemoteLogHost") as? String, !host.isEmpty
        else { return nil }
        return URL(string: "http://\(host)/log")
        #endif
    }

    public static let shared = DenLog(sinks: [OSLogSink(), sharedRingBuffer] + (remoteSink.map { [$0] } ?? []),
                                      minLevel: remoteSink == nil ? .info : .debug)
}

extension LogEvent {
    /// The only constructor for the seal accepted by subtitle sinks. `fileprivate` confines it to this typed
    /// rendering boundary; other DenKit files can construct only `.general` events, even with `@testable` access.
    fileprivate init(subtitleMetadataAt time: Date, level: LogLevel, message: String) {
        self.time = time
        self.level = level
        self.category = .subtitle
        self.message = message
        self.classification = .subtitleMetadata
    }
}
