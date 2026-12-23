import DenKit
import Foundation
import Synchronization
import Testing
@testable import Den

private final class PlaybackDiagnosticsCapture: LogSink, @unchecked Sendable {
    private let storage = Mutex<[LogEvent]>([])
    func write(_ event: LogEvent) { storage.withLock { $0.append(event) } }
    var messages: [String] { storage.withLock { $0.map(\.message) } }
}

/// Native playback diagnostics reach OSLog, the diagnostics ring and the remote collector. These tests put
/// recognizable release and provider values through the production load, fallback and anomaly paths and read the
/// events at the sink, where a redactor can no longer hide a leak.
@MainActor
@Suite("Playback telemetry privacy")
struct PlaybackTelemetryPrivacyTests {
    private static let privateValues = [
        "PRIVATE_RELEASE", "Show.S01E03", "private-provider", "cdn.private-provider.example",
        "PRIVATE_TICKET", "PRIVATE_TOKEN", "192.168.1.10", "mkv",
    ]

    private struct Capture {
        let log: DenLog
        let sinks: [PlaybackDiagnosticsCapture]
        let ring: RingBufferSink
    }

    private func capture() -> Capture {
        let device = PlaybackDiagnosticsCapture(), remote = PlaybackDiagnosticsCapture()
        let ring = RingBufferSink(capacity: 50)
        return Capture(log: DenLog(sinks: [device, ring, remote], minLevel: .debug), sinks: [device, remote], ring: ring)
    }

    private func assertClean(_ messages: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        let joined = messages.joined(separator: "\n")
        for value in Self.privateValues {
            #expect(!joined.contains(value), "leaked \(value) in \(joined)", sourceLocation: sourceLocation)
        }
    }

    @Test("loading add-on and CDN sources logs no release name, host or URL component")
    func loadAndFallbackLinesAreIdentityFree() async {
        let ticketURL = URL(string: "http://192.168.1.10:8080/p/PRIVATE_TICKET")!
        let addonURL = URL(string: "https://addon.private-provider.example/PRIVATE_TOKEN/PRIVATE_RELEASE.mkv")!
        let cdnURL = URL(string: "https://cdn.private-provider.example/files/Show.S01E03.mkv?token=PRIVATE_TOKEN")!
        let stub = StubBackend(kind: .avPlayer)
        stub.loadResults = [false, false, true]
        let captured = capture()
        let log = captured.log, sinks = captured.sinks, ring = captured.ring
        let model = PlayerModel(
            candidates: [ticketURL, addonURL, cdnURL], log: log,
            streamFilenames: [addonURL: "PRIVATE_RELEASE.Show.S01E03.mkv", ticketURL: "PRIVATE_RELEASE.mkv"],
            makeBackend: { _ in stub }
        )
        model.ticketAsking.ask = { _, _ in .open }
        await model.start()
        log.flush()

        let messages = sinks[0].messages
        #expect(messages.contains { $0.hasPrefix("loading source 0 via") })
        #expect(messages.contains { $0.contains("▶︎ playback") && $0.contains("source 2 attempt") })
        #expect(sinks[1].messages == messages)
        #expect(ring.snapshot().map(\.message) == messages)
        assertClean(messages)
    }

    @Test("anomaly, health and stall-probe lines carry the attempt label and no origin host")
    func anomalyLinesAreIdentityFree() async {
        let captured = capture()
        let log = captured.log, sinks = captured.sinks
        let logger = PlaybackTelemetryLogger(log: log)
        // Nothing listens on this port, so the stall probe fails quickly and logs its UNREACHABLE line.
        let origin = URL(string: "http://127.0.0.1:1/PRIVATE_RELEASE.mkv?token=PRIVATE_TOKEN")!
        logger.begin(label: "source 3 attempt 7", engine: "avPlayer", origin: origin)
        logger.sample(PlaybackTelemetry(engine: "avPlayer", bufferSeconds: 0.1, producerRestarts: 0))
        logger.sample(PlaybackTelemetry(engine: "avPlayer", bufferSeconds: 0.1, producerRestarts: 1))
        for _ in 0..<200 where !sinks[0].messages.contains(where: { $0.contains("stall probe") }) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        log.flush()

        let messages = sinks[0].messages
        #expect(messages.contains { $0.contains("buffer underrun") && $0.contains("source 3 attempt 7") })
        #expect(messages.contains { $0.contains("stall probe: origin") })
        #expect(sinks[1].messages == messages)
        assertClean(messages)
        #expect(!messages.joined().contains("127.0.0.1"))
        #expect(!messages.joined().contains(" · at "), "no media position belongs in an anomaly line")
    }
}
