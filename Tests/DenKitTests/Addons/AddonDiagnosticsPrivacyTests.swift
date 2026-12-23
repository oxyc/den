import Foundation
import Synchronization
import Testing
@testable import DenKit

private final class AddonDiagnosticsCapture: LogSink, @unchecked Sendable {
    private let storage = Mutex<[LogEvent]>([])
    func write(_ event: LogEvent) { storage.withLock { $0.append(event) } }
    var messages: [String] { storage.withLock { $0.map(\.message) } }
}

/// `AddonClient.send` logs every add-on request to OSLog, the diagnostics ring and the remote sink. These tests read
/// the events at those sinks with a hostile provider (host, install segment, error text, response headers), so a
/// regression at the call site cannot be hidden by a redactor.
@Suite("Add-on diagnostics privacy")
struct AddonDiagnosticsPrivacyTests {
    private let base = URL(string: "https://private-provider.example:8443/INSTALL_SECRET/")!
    private static let privateValues = [
        "private-provider", "8443", "INSTALL_SECRET", "PRIVATE_ERROR", "PRIVATE_DESC", "PRIVATE_REASON", "PRIVATE_BODY",
    ]

    private struct KnownIMDb: ExternalIDSource {
        func externalIDs(_ id: MediaIdentifier) async throws -> ExternalIDs { ExternalIDs(imdb: IMDbID("tt0137523")) }
    }

    private struct PrivateFailure: Error, CustomStringConvertible {
        let description = "https://private-provider.example:8443/INSTALL_SECRET/stream PRIVATE_ERROR"
    }

    private func run(_ mock: MockHTTPClient) async -> (messages: [String], errors: [any Error]) {
        let device = AddonDiagnosticsCapture(), remote = AddonDiagnosticsCapture()
        let ring = RingBufferSink(capacity: 20)
        let log = DenLog(sinks: [device, ring, remote], minLevel: .debug)
        let client = AddonClient(httpClient: mock, baseURL: base, diagnostics: log)
        var errors: [any Error] = []
        do { _ = try await client.streamsResult(type: .movie, id: "tt0111161") } catch { errors.append(error) }
        log.flush()
        #expect(remote.messages == device.messages)
        #expect(ring.snapshot().map(\.message) == device.messages)
        return (device.messages, errors)
    }

    private func assertClean(_ messages: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        let joined = messages.joined(separator: "\n")
        for value in Self.privateValues {
            #expect(!joined.contains(value), "leaked \(value) in \(joined)", sourceLocation: sourceLocation)
        }
        // Every line still ends with the request id the add-on's own log carries.
        for message in messages { #expect(message.contains("rid="), sourceLocation: sourceLocation) }
    }

    @Test("a success logs the resource, status, timing and rid, with the headers validated")
    func successLine() async {
        let mock = MockHTTPClient().on("/stream/", .json("{\"streams\":[]}").with(headers: [
            "Server-Timing": "scrape;dur=412.6;desc=\"PRIVATE_DESC\", PRIVATE_DESC;dur=x, bad name;dur=1, db;dur=7",
            "X-Den-Degraded": "PRIVATE_REASON",
        ]))
        let (messages, errors) = await run(mock)
        #expect(errors.isEmpty)
        #expect(messages.count == 2)
        #expect(messages[0].hasPrefix("stream 200 "))
        #expect(messages[0].contains("scrape=412ms db=7ms"))
        #expect(messages[1].hasPrefix("stream: degraded (other) rid="))
        assertClean(messages)
    }

    @Test("a known degraded reason is kept")
    func knownDegradedReason() async {
        let mock = MockHTTPClient().on("/stream/", .json("{\"streams\":[]}").with(headers: ["X-Den-Degraded": "service"]))
        let (messages, _) = await run(mock)
        #expect(messages.contains { $0.hasPrefix("stream: degraded (service) rid=") })
    }

    @Test("a transport failure logs and throws its class, not the error text")
    func transportFailure() async {
        let (messages, errors) = await run(MockHTTPClient().setFallback(.failure(PrivateFailure())))
        #expect(messages.count == 1)
        #expect(messages[0].hasPrefix("stream failed: PrivateFailure "))
        #expect(errors.first as? AddonError == .transport("PrivateFailure"))
        assertClean(messages)
    }

    @Test("a refused request logs its status, and a server body stays out")
    func httpFailure() async {
        let mock = MockHTTPClient().setFallback(.status(503, body: Data("PRIVATE_BODY".utf8))
            .with(headers: ["Server-Timing": "scrape;dur=9"]))
        let (messages, errors) = await run(mock)
        #expect(messages.count == 1)
        #expect(messages[0].hasPrefix("stream 503 "))
        #expect(errors.first as? AddonError == .http(503))
        assertClean(messages)
    }

    @Test("a timeout keeps its own outcome")
    func timeout() async {
        let (messages, errors) = await run(MockHTTPClient().setFallback(.failure(URLError(.timedOut))))
        #expect(messages.count == 1)
        #expect(messages[0].hasPrefix("stream timed out "))
        #expect(errors.first as? AddonError == .timedOut)
        assertClean(messages)
    }

    @Test("the resolver names an addon by position, never its address, for degraded and failed answers")
    func resolverLines() async {
        let device = AddonDiagnosticsCapture()
        let log = DenLog(sinks: [device], minLevel: .debug)
        let degraded = AddonClient(
            httpClient: MockHTTPClient().on("/stream/", .json("{\"streams\":[]}")
                .with(headers: ["X-Den-Degraded": "PRIVATE_REASON"])),
            baseURL: base, diagnostics: log)
        let failing = AddonClient(
            httpClient: MockHTTPClient().setFallback(.failure(PrivateFailure())), baseURL: base, diagnostics: log)
        let resolver = AddonResolver(
            addons: [degraded, failing],
            idResolver: IDResolver(source: KnownIMDb()), diagnostics: log)
        _ = await resolver.resolveOutcome(MediaIdentifier(550, .movie))
        log.flush()
        let sources = device.messages.filter { $0.hasPrefix("sources:") }
        #expect(sources.contains("sources: addon 0 reports itself degraded (other)"))
        #expect(sources.contains("sources: addon 1 stream request failed"))
        #expect(!device.messages.joined(separator: "\n").contains("private-provider"))
        #expect(!device.messages.joined(separator: "\n").contains("PRIVATE_REASON"))
    }

    @Test("an unrecognised first path component logs as other")
    func unknownResource() async {
        let device = AddonDiagnosticsCapture()
        let log = DenLog(sinks: [device], minLevel: .debug)
        let mock = MockHTTPClient().setFallback(.json("{}"))
        let client = AddonClient(httpClient: mock, baseURL: base, diagnostics: log)
        _ = try? await client.send(URLRequest(url: base.appendingPathComponent("PRIVATE_BODY/x")), maxBytes: 1024)
        log.flush()
        #expect(device.messages.count == 1)
        #expect(device.messages[0].hasPrefix("other 200 "))
        assertClean(device.messages)
    }
}
