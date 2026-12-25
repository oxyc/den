import Foundation
import Synchronization
import Testing
@testable import DenKit

/// A sink that records what it received — lets us assert the redacted output.
final class CapturingSink: LogSink, @unchecked Sendable {
    private let events = Mutex<[LogEvent]>([])
    func write(_ event: LogEvent) { events.withLock { $0.append(event) } }
    var all: [LogEvent] { events.withLock { $0 } }
    var messages: [String] { events.withLock { $0.map(\.message) } }
}

@Suite("DenLog redaction")
struct RedactorTests {
    let redactor = Redactor()

    @Test("redacts api_key in a TMDB URL to host only")
    func test_redact_tmdbURL() {
        let out = redactor.redact("GET https://api.themoviedb.org/3/movie/550?api_key=DEADBEEFSECRET&page=1 ok")
        #expect(!out.contains("DEADBEEFSECRET"))
        #expect(out.contains("api.themoviedb.org"))
        #expect(!out.contains("/movie/550"))   // path stripped too
    }

    @Test("redacts a debrid/stream URL entirely (path carries the RD key)")
    func test_redact_streamURL() {
        let out = redactor.redact("stream https://torrentio.example/abc123RDKEY/stream/tt0137523.json")
        #expect(!out.contains("abc123RDKEY"))
        #expect(out.contains("torrentio.example"))
    }

    @Test("redacts bearer tokens")
    func test_redact_bearer() {
        let out = redactor.redact("Authorization: Bearer eyJabc.def-ghi_123")
        #expect(!out.contains("eyJabc.def-ghi_123"))
        #expect(out.contains("Bearer <redacted>"))
    }

    @Test("redacts standalone key=value secrets", arguments: [
        "token=supersecret", "apikey: myOMDbKey", "refresh_token=RT-9999", "password=hunter2",
    ])
    func test_redact_keyValues(input: String) {
        let out = redactor.redact("auth \(input) done")
        #expect(!out.contains("supersecret"))
        #expect(!out.contains("myOMDbKey"))
        #expect(!out.contains("RT-9999"))
        #expect(!out.contains("hunter2"))
        #expect(out.contains("<redacted>"))
    }

    @Test("leaves a clean message untouched")
    func test_redact_clean() {
        let msg = "ranker picked source #3 (4K HDR, cached) for tmdb 550"
        #expect(redactor.redact(msg) == msg)
    }

    /// The redactor before the trigger prefilter: every pattern on every line. The prefilter may only skip work,
    /// never change an answer, so its output is the oracle.
    private static func unfiltered(_ message: String) -> String {
        var out = message
        out = out.replacing(/https?:\/\/[^\s"'<>]+/) { match in
            let string = String(match.output)
            return "\(URL(string: string)?.scheme ?? "https")://\(URL(string: string)?.host ?? "host")/…"
        }
        out = out.replacing(/[Bb]earer\s+[A-Za-z0-9._\-]+/, with: "Bearer <redacted>")
        let keyValue = /(?i)\b(api_key|apikey|access_token|refresh_token|token|password|secret|key)\s*[=:]\s*[^&\s"']+/
        out = out.replacing(keyValue) { match in "\(match.output.1)=<redacted>" }
        return out
    }

    static let corpus: [String] = [
        "GET https://api.themoviedb.org/3/movie/550?api_key=DEADBEEFSECRET&page=1 ok",
        "stream http://torrentio.example/abc123RDKEY/stream/tt0137523.json",
        "Authorization: Bearer eyJabc.def-ghi_123", "authorization: bearer lower.case-token",
        "BEARER UPPER.case", "TOKEN=UPPERSECRET", "Api_Key: MixedCase", "PASSWORD = spaced",
        "x Secret:colon y", "access_token=AT&refresh_token=RT", "monkey=banana", "keyboard: fine",
        "key=value", "tokens: 3", "the key is lost", "token without a value", "a=b c:d",
        "ranker picked source #3 (4K HDR, cached) for tmdb 550", "", "=", ":", "http", "HTTPS://UPPER.example/path",
        "\u{212A}EY=kelvinsign", "naïve token=accented", "\u{017F}ecret=longs", "emoji 🎬 Bearer abc.def",
        "café https://x.tld/p?q=1", "mixed\tpassword:\ttabbed", "\"token\":\"json-value\"",
    ]

    @Test("the trigger prefilter gives the same answer as running every pattern", arguments: corpus)
    func test_redact_matchesUnfiltered(input: String) {
        #expect(redactor.redact(input) == Self.unfiltered(input))
    }

    @Test("a non-ASCII spelling the case-insensitive pattern folds is still redacted")
    func test_redact_unicodeFold() {
        #expect(!redactor.redact("\u{212A}EY=kelvinsign").contains("kelvinsign"))
    }

    /// Typical device-log lines, most with nothing to redact. Timings are printed (`BENCH`), not asserted; what is
    /// asserted is that the prefiltered answer is the unfiltered one for every line. Set `DEN_BENCH=1` for the full
    /// 2,000 × 5 timing run; ordinary CI runs a compact 100 × 1 pass covering the same line classes.
    @Test("benchmark: redacting a realistic mix of log lines")
    func benchmark_redact() {
        let bench = ProcessInfo.processInfo.environment["DEN_BENCH"] == "1"
        let lines = (0..<(bench ? 2_000 : 100)).map { i -> String in
            switch i % 10 {
            case 0: "addon GET https://scout.example/cfg/stream/movie/tt\(i).json 200 rid=\(i)"
            case 1: "sync pushed \(i) rows token=SEK\(i)"
            default: "ui: tab Home appeared, rows=\(i % 17) focus=poster \(i) cached=true"
            }
        }
        let iterations = bench ? 5 : 1
        func time(_ redact: (String) -> String) -> (Duration, [String]) {
            var best = Duration.seconds(1_000)
            var out: [String] = []
            for _ in 0..<iterations {
                let start = ContinuousClock.now
                out = lines.map(redact)
                best = min(best, start.duration(to: .now))
            }
            return (best, out)
        }
        let (before, expected) = time(Self.unfiltered)
        let (after, actual) = time(redactor.redact)
        #expect(actual == expected)
        print("BENCH redactor (\(lines.count) lines, 80% clean): unfiltered \(before), prefiltered \(after)")
    }
}

@Suite("DenLog facade")
struct DenLogTests {
    @Test("generic logging cannot mint or bypass subtitle-classified events")
    func test_genericSubtitleCategoryIsRejected() {
        let capture = CapturingSink()
        let ring = RingBufferSink(capacity: 20)
        let log = DenLog(sinks: [capture, ring], minLevel: .debug, time: TestTimeSource())
        let payload = "PRIVATE-GENERIC-SUBTITLE-DIALOGUE"

        log.log(.info, .subtitle, payload)
        log.debug(.subtitle, payload)
        log.info(.subtitle, payload)
        log.notice(.subtitle, payload)
        log.warning(.subtitle, payload)
        log.error(.subtitle, payload)
        log.flush()
        #expect(capture.all.isEmpty)
        #expect(ring.snapshot().isEmpty)

        // A caller outside DenLog.swift can construct only a general event: there is no initializer that accepts
        // `.subtitleMetadata`. Both built-in local sinks independently refuse that hostile subtitle category.
        let hostile = LogEvent(time: .distantPast, level: .warning, category: .subtitle, message: payload)
        #expect(hostile.classification == .general)
        #expect(!OSLogSink.accepts(hostile))
        ring.write(hostile)
        #expect(ring.snapshot().isEmpty)

        log.subtitle(.warning, .sidecarRecovery(.reloadSameFile))
        #expect(capture.all.count == 1)
        #expect(capture.all.first?.classification == .subtitleMetadata)
        #expect(!capture.messages.joined().contains(payload))
    }

    @Test("routes redacted events to all sinks above the level threshold")
    func test_log_routesAndFilters() {
        let capture = CapturingSink()
        let log = DenLog(sinks: [capture], minLevel: .info, time: TestTimeSource())

        log.debug(.tmdb, "noisy")                          // below threshold → dropped
        log.info(.tmdb, "load https://x.tld/a?api_key=SEK")
        log.error(.player, "playback failed")
        log.flush()

        #expect(capture.all.count == 2)
        #expect(capture.messages.contains { $0.contains("x.tld") && !$0.contains("SEK") })
        #expect(capture.all.last?.level == .error)
        #expect(capture.all.last?.category == .player)
    }

    @Test("ring buffer retains only the last N events")
    func test_ringBuffer_capacity() {
        let ring = RingBufferSink(capacity: 3)
        let log = DenLog(sinks: [ring], minLevel: .debug, time: TestTimeSource())
        for i in 1...10 { log.info(.app, "event \(i)") }
        log.flush()
        let snap = ring.snapshot()
        #expect(snap.count == 3)
        #expect(snap.map(\.message) == ["event 8", "event 9", "event 10"])
    }

    @Test("event timestamps come from the injected clock")
    func test_log_usesInjectedClock() {
        let clock = TestTimeSource(Date(timeIntervalSince1970: 5000))
        let capture = CapturingSink()
        let log = DenLog(sinks: [capture], minLevel: .info, time: clock)
        log.info(.app, "hi")
        log.flush()
        #expect(capture.all.first?.time == Date(timeIntervalSince1970: 5000))
    }

    final class ThreadSink: LogSink, @unchecked Sendable {
        private let seen = Mutex<[(message: String, sinkThread: Thread)]>([])
        func write(_ event: LogEvent) { seen.withLock { $0.append((event.message, Thread.current)) } }
        var all: [(message: String, sinkThread: Thread)] { seen.withLock { $0 } }
    }

    @Test("a debug line is redacted off the calling thread, and the sink only ever sees the redacted line")
    func test_log_redactsOffTheCallingThread() {
        let sink = ThreadSink()
        let log = DenLog(sinks: [sink], minLevel: .debug, time: TestTimeSource())
        log.debug(.http, "fetch https://x.tld/path?api_key=SEKRET failed, Bearer abc.def")
        log.flush()

        let line = sink.all.first
        #expect(line?.sinkThread != Thread.current, "the caller's thread must not do the redaction work")
        #expect(line?.message.contains("SEKRET") == false)
        #expect(line?.message.contains("abc.def") == false)
        #expect(line?.message.contains("x.tld") == true)
    }

    @Test("an error is written, redacted and in order, before log returns")
    func test_log_writesErrorsBeforeReturning() {
        let sink = ThreadSink()
        let log = DenLog(sinks: [sink], minLevel: .debug, time: TestTimeSource())
        log.debug(.app, "before")
        log.error(.http, "fetch https://x.tld/path?api_key=SEKRET failed")

        let lines = sink.all
        #expect(lines.count == 2, "both lines are written before error() returns")
        #expect(lines.first?.message == "before")
        #expect(lines.last?.message.contains("SEKRET") == false)
    }

    @Test("lines from several sinks arrive redacted and in the order they were logged")
    func test_log_keepsOrderAcrossSinks() {
        let first = CapturingSink()
        let second = CapturingSink()
        let log = DenLog(sinks: [first, second], minLevel: .debug, time: TestTimeSource())
        for i in 0..<200 { log.debug(.app, "line \(i) token=SEKRET\(i)") }
        log.flush()

        let expected = (0..<200).map { "line \($0) token=<redacted>" }
        #expect(first.messages == expected)
        #expect(second.messages == expected)
    }
}
