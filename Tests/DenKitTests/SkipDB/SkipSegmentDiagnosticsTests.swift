import Foundation
import Testing
@testable import DenKit

@Suite("Skip segment diagnostic privacy")
struct SkipSegmentDiagnosticsTests {
    private let forbidden = [
        "tt0903747", "Synthetic Identity Title", "S7E13", "12.345", "987.654", "0.812345",
        "exact\nupstream free text",
    ]

    private var segments: SkipSegments {
        SkipSegments([
            .intro: SkipSegment(kind: .intro, start: 12.345, end: 98.765, confidence: 0.812345,
                                match: "exact\nupstream free text"),
            .outro: SkipSegment(kind: .outro, start: 900.123, end: 987.654, confidence: 0.75,
                                match: "Synthetic Identity Title"),
        ])
    }

    @Test("formatter emits only bounded operation, enum, and count fields")
    func formatterIsBounded() {
        let request = SkipSegmentDiagnostics.lookupRequest(alignment: .aligned)
        let result = SkipSegmentDiagnostics.lookupResult(segments)
        let scan = SkipSegmentDiagnostics.segmentScan(operation: .scanAhead, status: .busy)

        #expect(request == "skip lookup: request alignment=aligned")
        #expect(result == "skip lookup: result count=2 kinds=intro,outro alignment=mixed")
        #expect(scan == "segment scan: operation=scan_ahead status=busy")
        for value in forbidden {
            #expect(![request, result, scan].joined(separator: "\n").contains(value))
        }
    }

    @Test("capturing sink and diagnostics bundle retain allowed fields without media detail")
    func localSinksAndBundleAreBounded() {
        // These are the synthetic wire/UI coordinates whose presence in this production path must never imply
        // their presence in diagnostics. Only the bounded formatter output is handed to DenLog.
        let syntheticIdentity = "tt0903747"
        let syntheticTitle = "Synthetic Identity Title"
        let syntheticEpisode = "S7E13"
        _ = (syntheticIdentity, syntheticTitle, syntheticEpisode)

        let capture = CapturingSink()
        let ring = RingBufferSink(capacity: 10)
        let log = DenLog(sinks: [capture, ring], minLevel: .debug, time: TestTimeSource())
        log.info(.player, SkipSegmentDiagnostics.lookupRequest(alignment: .aligned))
        log.info(.player, SkipSegmentDiagnostics.lookupResult(segments))
        log.warning(.player, SkipSegmentDiagnostics.skipAction(
            kind: .intro, outcome: .seekUndone, attempt: 2, limit: 3
        ))
        log.flush()

        let bundle = DiagnosticsBundle.build(
            appVersion: "test", denKitVersion: "test", engine: "test",
            events: ring.snapshot()
        )
        let local = capture.messages.joined(separator: "\n") + "\n" + bundle
        #expect(local.contains("count=2 kinds=intro,outro alignment=mixed"))
        #expect(local.contains("outcome=seek_undone attempt=2 limit=3"))
        for value in forbidden { #expect(!local.contains(value), "\(value) reached local diagnostics") }
    }
}
