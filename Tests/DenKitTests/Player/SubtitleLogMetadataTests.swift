import Foundation
import Testing
@testable import DenKit

@Suite("Subtitle log privacy")
struct SubtitleLogMetadataTests {
    private let dialogue = "PRIVATE-DIALOGUE the nearest line must never leave the player"
    private let richText = #"<i>PRIVATE-RICH-TEXT</i> {\an8}secret"#

    private func output(_ events: [SubtitleDiagnosticEvent]) -> String {
        let ring = RingBufferSink(capacity: 50)
        let log = DenLog(sinks: [ring], minLevel: .debug, time: TestTimeSource())
        events.forEach { log.subtitle(.debug, $0) }
        log.flush()
        return ring.snapshot().map(\.message).joined(separator: "\n")
    }

    @Test("the typed boundary has no cue-body input and emits metadata only")
    func textMetadataOnly() {
        let diagnostics = output([
            .sanitised(start: 12.25, result: .changed),
            .sanitised(start: 13.5, result: .empty),
            .arrived(sequence: 7, cue: .text(start: 12.25, end: 14.75)),
            .heartbeat(drawing: true, clock: 13, delay: -0.5, textCount: 2, imageCount: 0,
                       windowStart: 12.25, windowEnd: 18,
                       nearest: .text(start: 12.25, end: 14.75), showing: [.text]),
        ])

        for payload in [dialogue, richText, "PRIVATE-DIALOGUE", "PRIVATE-RICH-TEXT", "nearest line"] {
            #expect(!diagnostics.contains(payload), "cue payload reached diagnostics: \(payload)")
        }
        #expect(diagnostics.contains("cue #7 12.250–14.750 kind=text"))
        #expect(diagnostics.contains("nearest=12.2–14.8 text showing=text"))
        #expect(diagnostics.contains("result=changed") && diagnostics.contains("result=empty"))
    }

    @Test("bitmap diagnostics retain dimensions, timing and drawn state")
    func bitmapMetadataRemainsUseful() {
        let cue = SubtitleDiagnosticEvent.Cue(start: 20, end: 23.5, kind: .bitmap(width: 720, height: 96))
        let diagnostics = output([
            .arrived(sequence: 8, cue: cue),
            .heartbeat(drawing: true, clock: 21, delay: 0, textCount: 0, imageCount: 3,
                       windowStart: 20, windowEnd: 29, nearest: cue,
                       showing: [.bitmap(width: 720, height: 96)]),
            .placement(width: 720, height: 96, position: [0.1, 0.8, 0.5, 0.1], display: [1920, 1080],
                       picture: [0, 135, 1920, 810], frame: [192, 783, 960, 81]),
        ])

        #expect(diagnostics.contains("cue #8 20.000–23.500 kind=bitmap 720x96"))
        #expect(diagnostics.contains("drawing clock=21.0"))
        #expect(diagnostics.contains("cues=0(3 img) window=20.0–29.0"))
        #expect(diagnostics.contains("nearest=20.0–23.5 bitmap 720x96"))
        #expect(diagnostics.contains("showing=bitmap 720x96"))
        #expect(diagnostics.contains("cue placement: bitmap 720×96"))
    }

    @Test("the LogEvent handed to OSLog-facing sinks contains no dialogue")
    func sharedSinkEventIsContentFree() throws {
        let sink = CapturingSink()
        let log = DenLog(sinks: [sink], minLevel: .debug, time: TestTimeSource())
        log.subtitle(.debug, .sanitised(start: 1, result: .changed))
        log.subtitle(.info, .arrived(sequence: 1, cue: .text(start: 1, end: 2)))
        log.subtitle(.info, .heartbeat(drawing: true, clock: 1.5, delay: 0, textCount: 1, imageCount: 0,
                                       windowStart: 1, windowEnd: 2, nearest: .text(start: 1, end: 2),
                                       showing: [.text]))
        log.flush()

        let events = sink.all
        #expect(events.allSatisfy {
            $0.category == .subtitle && $0.classification == .subtitleMetadata
        })
        let encoded = events.map(\.message).joined(separator: "\n")
        #expect(encoded.contains("kind=text"))
        #expect(encoded.contains("showing=text"))
        for payload in [dialogue, richText, "PRIVATE-DIALOGUE", "PRIVATE-RICH-TEXT"] {
            #expect(!encoded.contains(payload), "cue payload reached the shared sink event")
        }
    }

    @Test("unknown cues and real misses remain bounded content-free diagnostics")
    func unknownAndMiss() {
        let diagnostics = output([
            .arrived(sequence: .max, cue: .init(start: .infinity, end: -.infinity, kind: .unknown)),
            .miss(silentFor: .infinity, clock: .nan, cueCount: .max, windowStart: -.infinity,
                  windowEnd: .infinity, previous: .init(start: 1, end: 2), next: nil,
                  zeroLengthCount: .max),
        ])
        #expect(diagnostics.contains("kind=unknown"))
        #expect(diagnostics.contains("cue #1000000 0.000–0.000"))
        #expect(diagnostics.contains("expected but not presented for 0s"))
        #expect(diagnostics.count < 400)
    }

    @Test("source track names are omitted and tokens are normalized and bounded")
    func trackMetadataIsBounded() {
        let track = SubtitleDiagnosticEvent.Track(
            id: .max, language: "EN<script>PRIVATE", codec: "HEVC\nPRIVATE-CODEC-OVERFLOW",
            isForced: true, isHearingImpaired: true, isCommentary: true, isDefault: true)
        let diagnostics = output([.trackListed(track), .trackSelected(track), .trackAutoPicked(track)])
        #expect(!diagnostics.contains("PRIVATE"))
        #expect(!diagnostics.contains("<script>"))
        #expect(diagnostics.contains("id=1000000"))
        #expect(track.language.count <= 8 && track.codec.count <= 16)
        #expect(diagnostics.count < 350)
    }

    @Test("sidecar and resync outcomes accept only closed bounded facts")
    func recoveryMetadataIsClosed() {
        let diagnostics = output([
            .cueInventory(textCount: .max, imageCount: .max),
            .trackEnumerationRetry(after: .infinity),
            .sidecarRecovery(.reloadSameFile), .sidecarRecovery(.strictFallback),
            .sidecarRecovery(.sparseFallback), .sidecarRecovery(.embeddedFallback),
            .sidecarRecovery(.turnedOff), .sessionReplaced,
            .resyncSucceeded(viaSparse: true, audioStreamIndex: .max),
            .resyncFailed(.serviceRefused, audioStreamIndex: .min),
            .lookupFailed(.addonFailed),
            .lookupCompleted(subtitleCount: .max, addonCount: .max, hashMatchCount: .max, hadVideoHash: true),
        ])
        #expect(diagnostics.contains("1000000 text, 1000000 image"))
        #expect(diagnostics.contains("reload-same-file") && diagnostics.contains("embedded-fallback"))
        #expect(diagnostics.contains("outcome=synced mode=sparse audio=1000000"))
        #expect(diagnostics.contains("outcome=failed reason=service-refused audio=-1"))
        #expect(diagnostics.contains("subtitle lookup: outcome=failed reason=addon-failed"))
        #expect(diagnostics.contains("subtitles=1000000 addons=1000000 hash=1000000"))
        #expect(diagnostics.count < 1_000)
    }
}
