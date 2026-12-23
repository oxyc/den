import Foundation
import Synchronization
import Testing
@testable import DenKit

/// A URLProtocol private to this suite, capturing the bodies the sink posts.
private final class CaptureProtocol: URLProtocol, @unchecked Sendable {
    private static let bodies = Mutex<[String]>([])
    private static let authorizations = Mutex<[String?]>([])
    static func reset() {
        bodies.withLock { $0 = [] }
        authorizations.withLock { $0 = [] }
    }
    static var posted: [String] { bodies.withLock { $0 } }
    static var postedAuthorizations: [String?] { authorizations.withLock { $0 } }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CaptureProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.bodies.withLock { $0.append(postedBody(request)) }
        Self.authorizations.withLock { $0.append(request.value(forHTTPHeaderField: "Authorization")) }
        let response = HTTPURLResponse(url: request.url!, statusCode: 204,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// A request body as URLProtocol hands it over: as a stream, so read it rather than `httpBody` (nil here).
private func postedBody(_ request: URLRequest) -> String {
    let body = request.httpBody ?? request.httpBodyStream.map { stream -> Data in
        stream.open()
        defer { stream.close() }
        var data = Data()
        let size = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: size)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    } ?? Data()
    return String(decoding: body, as: UTF8.self)
}

/// A collector answering every post with `status`, counting the posts.
private final class RefusingProtocol: URLProtocol, @unchecked Sendable {
    private static let state = Mutex((status: 503, bodies: [String]()))
    static func reset(status: Int) { state.withLock { $0 = (status, []) } }
    static func answer(with status: Int) { state.withLock { $0.status = status } }
    static var posts: Int { state.withLock { $0.bodies.count } }
    static var lastBody: String { state.withLock { $0.bodies.last ?? "" } }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RefusingProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = postedBody(request)
        let status = Self.state.withLock { state in state.bodies.append(body); return state.status }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// The LAN collector unreachable (a device away from home), every other host capturing like `CaptureProtocol`.
private final class AwayProtocol: URLProtocol, @unchecked Sendable {
    private static let state = Mutex([(host: String, body: String)]())
    static func reset() { state.withLock { $0 = [] } }
    static var posts: [(host: String, body: String)] { state.withLock { $0 } }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AwayProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host ?? ""
        Self.state.withLock { $0.append((host, postedBody(request))) }
        guard host != "127.0.0.1" else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// The field-diagnosis sink. It has carried every playback investigation this week, so its one real
/// promise matters: a log with a silent gap in it is worse than one that admits the gap.
///
/// The 1 s flush tick and the backoff run on a `TestTimeSource`, advanced by the test. The only real waits left are
/// for URLSession to hand a post to the capturing protocol, which is outside the sink.
@Suite("RemoteLogSink", .serialized, .timeLimit(.minutes(1)))
struct RemoteLogSinkTests {
    private let endpoint = URL(string: "http://127.0.0.1:8787/log")!

    private func event(_ message: String) -> LogEvent {
        LogEvent(time: Date(timeIntervalSince1970: 0), level: .info, category: .player, message: message)
    }

    /// A sink on `clock`, with the full backoff step (jitter 1).
    private func makeSink(_ clock: TestTimeSource, token: String? = nil,
                          session: URLSession = CaptureProtocol.session()) throws -> RemoteLogSink {
        let sink = RemoteLogSink(endpoint: endpoint, token: token, session: session, jitter: { 1 },
                                 time: clock, sleep: { try await clock.sleep(for: $0) })
        return try #require(sink)
    }

    /// Waits for a post to reach the collector — URLSession's delivery, not a timer of the sink's.
    private func delivered(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    /// No collector configured means no sink at all — not a sink that quietly posts nowhere.
    @Test("without an endpoint there is no sink")
    func test_noEndpointNoSink() {
        #expect(RemoteLogSink(endpoint: nil) == nil)
    }

    /// Away from home the LAN collector can't be reached at all; the batch must arrive through den-edge instead
    /// of waiting for the device to come home.
    @Test("a batch the LAN collector can't take goes to the public collector, not into a backoff")
    func test_awayFallsBackToThePublicCollector() async throws {
        AwayProtocol.reset()
        let clock = TestTimeSource()
        let publicCollector = URL(string: "https://d-api.example/device-log")!
        let made = RemoteLogSink(endpoint: endpoint, fallbacks: [publicCollector], token: "t",
                                 session: AwayProtocol.session(), jitter: { 1 }, time: clock,
                                 sleep: { try await clock.sleep(for: $0) })
        let sink = try #require(made)
        sink.write(event("away line"))
        await clock.untilSleeping()
        clock.advance(by: 1)
        #expect(try await delivered { !AwayProtocol.posts.isEmpty && !sink.isPosting })
        // The batch is back in the queue for the next collector, with no backoff before it.
        await clock.untilSleeping()
        clock.advance(by: 1)
        #expect(try await delivered { AwayProtocol.posts.contains { $0.host == "d-api.example" } })
        #expect(AwayProtocol.posts.map(\.host) == ["127.0.0.1", "d-api.example"])
        #expect(AwayProtocol.posts.last?.body.contains("away line") == true)
    }

    @Test("lines are batched into one request, in order")
    func test_batches() async throws {
        CaptureProtocol.reset()
        let clock = TestTimeSource()
        let sink = try makeSink(clock)
        sink.write(event("first"))
        sink.write(event("second"))
        await clock.untilSleeping()
        #expect(sink.isFlushArmed && !sink.isPosting, "nothing leaves before the tick")
        clock.advance(by: 0.9)
        #expect(clock.sleeping == 1 && !sink.isPosting, "the tick is 1 s, not sooner")
        clock.advance(by: 0.1)   // the flush runs on a 1 s timer
        #expect(try await delivered { !CaptureProtocol.posted.isEmpty })

        let body = CaptureProtocol.posted.joined(separator: "\n")
        #expect(body.contains("first"))
        #expect(body.contains("second"))
        #expect(CaptureProtocol.posted.count == 1, "two lines are one POST, not two")
        // The stall being diagnosed must never be made worse by the diagnosis.
        #expect(body.range(of: "first")!.lowerBound < body.range(of: "second")!.lowerBound)
    }

    /// The promise. Past the cap lines ARE dropped — memory can't grow without bound when a collector
    /// goes away — but the next batch says how many, so a gap is never silent.
    @Test("dropped lines are counted and reported, never hidden")
    func test_dropsAreAdmitted() async throws {
        CaptureProtocol.reset()
        let clock = TestTimeSource()
        let sink = try makeSink(clock)
        for i in 0..<700 { sink.write(event("line\(i)")) }   // cap is 500
        await clock.untilSleeping()
        clock.advance(by: 1)
        #expect(try await delivered { !CaptureProtocol.posted.isEmpty })

        let body = CaptureProtocol.posted.joined(separator: "\n")
        #expect(body.contains("dropped"), "a gap must be admitted: \(body.suffix(200))")
        #expect(body.contains("line0"), "the lines it did keep are the earliest ones")
    }

    /// A warning is the line a crash is most likely to follow, and a crash takes the pending batch with it.
    @Test("a warning is sent at once, not on the next tick")
    func test_warningFlushesNow() async throws {
        CaptureProtocol.reset()
        let sink = try makeSink(TestTimeSource())   // never advanced: no tick can carry it
        sink.write(LogEvent(time: Date(timeIntervalSince1970: 0), level: .warning, category: .player,
                            message: "stall"))
        #expect(try await delivered { CaptureProtocol.posted.joined().contains("stall") })
    }

    /// What leaves the device. Redaction now happens on `DenLog`'s queue rather than the caller's thread, so
    /// prove the collector still only ever receives the redacted line — an error line included.
    @Test("a line logged through DenLog reaches the collector redacted")
    func test_shippedLineIsRedacted() async throws {
        CaptureProtocol.reset()
        let clock = TestTimeSource()
        let sink = try makeSink(clock)
        let log = DenLog(sinks: [sink], minLevel: .debug, time: clock)
        log.error(.addon, "stream failed https://scout.tld/p/TICKET123 token=SEKRET Bearer abc.def")
        log.flush()
        // An error is posted at once, not on the 1 s tick, which this clock never reaches.
        #expect(try await delivered { !CaptureProtocol.posted.isEmpty })

        let body = CaptureProtocol.posted.joined()
        #expect(body.contains("scout.tld"))
        for secret in ["TICKET123", "SEKRET", "abc.def"] {
            #expect(!body.contains(secret), "\(secret) reached the collector")
        }
    }

    /// Subtitle events use a metadata-only formatter before the common logger fans the same event out to
    /// OSLog, the diagnostics ring and this configured collector. Dialogue is not a secret-shaped field the
    /// generic redactor could recognize, so the producer contract itself must keep it out of the request.
    @Test("subtitle diagnostics sent remotely contain metadata, never cue dialogue")
    func test_subtitleMetadataOnly() async throws {
        CaptureProtocol.reset()
        let clock = TestTimeSource()
        let sink = try makeSink(clock)
        let ring = RingBufferSink(capacity: 10)
        let log = DenLog(sinks: [ring, sink], minLevel: .debug, time: clock)
        let dialogue = #"PRIVATE-REMOTE-DIALOGUE <i>nearest</i> {\an8}shown"#

        log.subtitle(.debug, .sanitised(start: 44, result: .changed))
        log.subtitle(.info, .arrived(sequence: 3, cue: .text(start: 44, end: 46)))
        log.subtitle(.info, .heartbeat(
            drawing: true, clock: 45, delay: 0.2, textCount: 1, imageCount: 0,
            windowStart: 44, windowEnd: 46, nearest: .text(start: 44, end: 46), showing: [.text]))
        log.flush()
        await clock.untilSleeping()
        clock.advance(by: 1)
        #expect(try await delivered { !CaptureProtocol.posted.isEmpty })

        let local = ring.snapshot().map(\.message).joined(separator: "\n")
        let remote = CaptureProtocol.posted.joined(separator: "\n")
        for output in [local, remote] {
            #expect(output.contains("kind=text") && output.contains("showing=text"))
            #expect(!output.contains(dialogue))
            #expect(!output.contains("PRIVATE-REMOTE-DIALOGUE"))
            #expect(!output.contains("nearest</i>"))
        }
    }

    @Test("generic and forged subtitle strings are refused at the remote sink boundary")
    func test_subtitleClassificationCannotBeBypassed() async throws {
        CaptureProtocol.reset()
        let clock = TestTimeSource()
        let sink = try makeSink(clock)
        let log = DenLog(sinks: [sink], minLevel: .debug, time: clock)
        let payload = "PRIVATE-BYPASS-DIALOGUE from addon track"

        log.info(.subtitle, payload)
        let hostile = LogEvent(time: clock.now, level: .warning, category: .subtitle, message: payload)
        #expect(hostile.classification == .general)
        sink.write(hostile)
        log.subtitle(.info, .sidecarRecovery(.reloadSameFile))
        log.flush()
        await clock.untilSleeping()
        clock.advance(by: 1)
        #expect(try await delivered { !CaptureProtocol.posted.isEmpty })

        let remote = CaptureProtocol.posted.joined(separator: "\n")
        #expect(remote.contains("subtitle sidecar recovery: reload-same-file"))
        #expect(!remote.contains(payload))
        #expect(!remote.contains("PRIVATE-BYPASS-DIALOGUE"))
    }

    @Test("a refused subtitle error batch is retried without acquiring cue content")
    func test_subtitleErrorRetryRemainsContentFree() async throws {
        RefusingProtocol.reset(status: 503)
        let clock = TestTimeSource()
        let sink = try makeSink(clock, session: RefusingProtocol.session())
        let ring = RingBufferSink(capacity: 10)
        let log = DenLog(sinks: [ring, sink], minLevel: .debug, time: clock)
        let dialogue = "PRIVATE-RETRY-DIALOGUE nearest shown"

        log.subtitle(.warning, .miss(
            silentFor: 25, clock: 45, cueCount: 1, windowStart: 44, windowEnd: 46,
            previous: .init(start: 40, end: 42), next: .init(start: 48, end: 50), zeroLengthCount: 0))
        log.flush()
        await clock.untilSleeping()
        #expect(RefusingProtocol.posts == 1)
        #expect(!RefusingProtocol.lastBody.contains(dialogue))
        #expect(!RefusingProtocol.lastBody.contains("PRIVATE-RETRY-DIALOGUE"))

        RefusingProtocol.answer(with: 204)
        clock.advance(by: 2)
        #expect(try await delivered { RefusingProtocol.posts == 2 })
        let retried = RefusingProtocol.lastBody
        #expect(retried.contains("expected but not presented"))
        #expect(!retried.contains(dialogue))
        #expect(!ring.snapshot().map(\.message).joined().contains(dialogue))
    }

    @Test("skip diagnostics reach the collector without media identity, timings, confidence, or match text")
    func test_skipDiagnosticsAreBounded() async throws {
        CaptureProtocol.reset()
        let clock = TestTimeSource()
        let sink = try makeSink(clock)
        let log = DenLog(sinks: [sink], minLevel: .debug, time: clock)
        let segments = SkipSegments([
            .intro: SkipSegment(kind: .intro, start: 12.345, end: 98.765, confidence: 0.812345,
                                match: "exact\nupstream free text"),
            .outro: SkipSegment(kind: .outro, start: 900.123, end: 987.654, confidence: 0.75,
                                match: "Synthetic Identity Title"),
        ])

        log.warning(.player, SkipSegmentDiagnostics.lookupResult(segments))
        log.flush()
        #expect(try await delivered { !CaptureProtocol.posted.isEmpty })

        let body = CaptureProtocol.posted.joined(separator: "\n")
        #expect(body.contains("count=2 kinds=intro,outro alignment=mixed"))
        for value in ["tt0903747", "Synthetic Identity Title", "S7E13", "12.345", "987.654", "0.812345",
                      "exact\nupstream free text"] {
            #expect(!body.contains(value), "\(value) reached RemoteLogSink")
        }
    }

    /// The collector refuses a POST without its LOG_TOKEN, so a build that has one must send it.
    @Test("a configured token rides every batch as a bearer token; none is sent without one")
    func test_token() async throws {
        CaptureProtocol.reset()
        let sink = try makeSink(TestTimeSource(), token: "t0k")
        sink.write(LogEvent(time: Date(timeIntervalSince1970: 0), level: .warning, category: .player, message: "a"))
        #expect(try await delivered { !CaptureProtocol.postedAuthorizations.isEmpty })
        #expect(CaptureProtocol.postedAuthorizations == ["Bearer t0k"])

        CaptureProtocol.reset()
        let open = try makeSink(TestTimeSource())
        open.write(LogEvent(time: Date(timeIntervalSince1970: 0), level: .warning, category: .player, message: "b"))
        #expect(try await delivered { !CaptureProtocol.postedAuthorizations.isEmpty })
        #expect(CaptureProtocol.postedAuthorizations == [nil])
    }

    @Test("backoff doubles from 2 s to a 5-minute cap, jittered in its upper half, never under Retry-After")
    func test_backoffSchedule() {
        #expect(RemoteLogSink.backoff(failures: 1, retryAfter: nil, jitterSample: 1) == 2)
        #expect(RemoteLogSink.backoff(failures: 1, retryAfter: nil, jitterSample: 0) == 1)
        #expect(RemoteLogSink.backoff(failures: 4, retryAfter: nil, jitterSample: 1) == 16)
        #expect(RemoteLogSink.backoff(failures: 20, retryAfter: nil, jitterSample: 1) == 300)
        #expect(RemoteLogSink.backoff(failures: 1, retryAfter: 90, jitterSample: 1) == 90)
    }

    /// Every warning used to post at once, refused or not, and every second's tick posted again.
    @Test("a refusing collector isn't asked again inside its backoff, and gets the kept batch once it answers")
    func test_backsOffThenRecovers() async throws {
        RefusingProtocol.reset(status: 503)
        // The full 2 s first step (jitter 1); the static schedule test pins the 1 s lower jitter bound separately.
        let clock = TestTimeSource()
        let sink = try makeSink(clock, session: RefusingProtocol.session())
        let warning = { (message: String) in
            LogEvent(time: Date(timeIntervalSince1970: 0), level: .warning, category: .player, message: message)
        }
        sink.write(warning("first"))
        await clock.untilSleeping()   // refused, and the kept batch re-armed for after the backoff
        #expect(RefusingProtocol.posts == 1)
        for i in 0..<5 {
            sink.write(warning("again\(i)"))
            clock.advance(by: 0.25)
        }
        #expect(!sink.isPosting && RefusingProtocol.posts == 1, "warnings inside the backoff wait for it")

        RefusingProtocol.answer(with: 204)
        clock.advance(by: 0.75)   // 2 s after the refusal: the backoff is over
        #expect(try await delivered { RefusingProtocol.posts == 2 })
        #expect(RefusingProtocol.lastBody.contains("first"), "the refused batch was kept, not dropped")
        #expect(RefusingProtocol.lastBody.contains("again4"))
    }

    /// The sink used to wake every second for the life of the app, queue empty or not.
    @Test("a flush is armed only while lines wait")
    func test_timerOnlyWhileLinesWait() async throws {
        CaptureProtocol.reset()
        let sink = try makeSink(TestTimeSource())   // never advanced, so its line never posts into another test
        #expect(!sink.isFlushArmed, "a sink with nothing queued has no timer")
        sink.write(event("batched"))
        #expect(sink.isFlushArmed, "a queued line is flushed on the next tick")

        let urgent = try makeSink(TestTimeSource())
        urgent.write(LogEvent(time: Date(timeIntervalSince1970: 0), level: .warning, category: .player, message: "w"))
        #expect(!urgent.isFlushArmed, "a warning is posted at once, leaving nothing for a timer")
        // Let that post land here, not in the capture of whichever test runs next.
        while !CaptureProtocol.posted.joined().contains("w") { await Task.yield() }
    }

    @Test("nothing is posted when nothing was logged")
    func test_silentWhenIdle() async throws {
        CaptureProtocol.reset()
        let clock = TestTimeSource()
        let sink = try makeSink(clock)
        #expect(!sink.isFlushArmed)
        clock.advance(by: 60)
        #expect(clock.sleeping == 0 && !sink.isPosting && CaptureProtocol.posted.isEmpty,
                "an idle sink must not poll the collector")
    }
}
