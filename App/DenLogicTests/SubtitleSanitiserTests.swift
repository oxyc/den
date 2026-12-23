import AetherEngine
import DenKit
import Foundation
import MediaAccessibility
import Testing
import UIKit
@testable import Den

/// `plainText` is the only place a text cue can disappear without trace: it strips ASS override blocks
/// and HTML tags, so a cue made ONLY of markup reduces to nothing and is rendered as an empty line.
/// Reported from a real session as "it flows well, then suddenly drops a sentence".
@MainActor
@Suite("Subtitle sanitising")
struct SubtitleSanitiserTests {
    @Test("ordinary styled dialogue keeps its words")
    func test_keepsDialogue() {
        #expect(PlayerHostController.plainText(#"{\an8}Hello there"#) == "Hello there")
        #expect(PlayerHostController.plainText("<i>Hello</i> there") == "Hello there")
        #expect(PlayerHostController.plainText(#"First\Nsecond"#) == "First\nsecond")
        #expect(PlayerHostController.plainText("  padded  ") == "padded")
    }

    /// These carry no words — a positioned sign, a vector drawing — so an empty result is CORRECT. What
    /// was wrong was that it happened silently; it is now logged.
    ///
    /// The drawing case was a bug found writing this test: stripping the braces alone left the drawing's
    /// coordinates behind, so Den would have rendered "m 0 0 l 100 0 100 100 0 100" as dialogue.
    @Test("a cue that is only markup reduces to nothing")
    func test_markupOnlyBecomesEmpty() {
        #expect(PlayerHostController.plainText(#"{\pos(192,230)}"#).isEmpty)
        #expect(PlayerHostController.plainText(#"{\p1}m 0 0 l 100 0 100 100 0 100{\p0}"#).isEmpty)
        #expect(PlayerHostController.plainText("<b></b>").isEmpty)
        #expect(PlayerHostController.plainText(#"\N"#).isEmpty)
    }

    /// An unclosed brace must not swallow the rest of the line — that would drop real dialogue, which is
    /// the failure mode worth guarding against.
    @Test("malformed markup does not eat the words after it")
    func test_unclosedMarkupKeepsText() {
        #expect(PlayerHostController.plainText("Hello {world") == "Hello {world")
        #expect(PlayerHostController.plainText("Hello <world") == "Hello <world")
    }

    /// Dialogue around a drawing survives it — the drawing goes, the words stay.
    @Test("a drawing embedded in a line takes only itself")
    func test_drawingAmongWords() {
        #expect(PlayerHostController.plainText(#"Before {\p1}m 0 0 l 9 9{\p0} after"# ) == "Before  after")
    }

    @Test("an already-empty cue is empty, and neither case crashes")
    func test_degenerate() {
        #expect(PlayerHostController.plainText("").isEmpty)
        #expect(PlayerHostController.plainText("   ").isEmpty)
    }

    @Test("rich-text italics reach the drawn attributed caption")
    func test_italicsSurvive() {
        let style = CaptionAppearance.Style(font: .systemFont(ofSize: 44), foreground: .white,
                                            background: nil, edge: .none, window: nil)
        let runs = [
            SubtitleTextRun(text: "Hello ", color: nil),
            SubtitleTextRun(text: "there", color: nil, isItalic: true),
        ]
        let rendered = CaptionAppearance.attributedText(runs, style: style)
        let plainFont = rendered.attribute(.font, at: 0, effectiveRange: nil) as? UIFont
        let italicFont = rendered.attribute(.font, at: 6, effectiveRange: nil) as? UIFont
        #expect(plainFont?.fontDescriptor.symbolicTraits.contains(.traitItalic) == false)
        #expect(italicFont?.fontDescriptor.symbolicTraits.contains(.traitItalic) == true)
    }

    /// The real tvOS producer feeds one event to OSLog and the diagnostics ring (and, when configured, the
    /// remote sink). Exercise text plus rich-text arrival and the nearest/shown heartbeat with unmistakable
    /// payloads; the observable event must retain only kind, sequence and timing.
    @Test("production subtitle diagnostics never retain cue bodies")
    func test_diagnosticsAreContentFree() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        DenLog.shared.flush()
        DenLog.sharedRingBuffer.clear()
        let plain = "PRIVATE-TV-DIALOGUE nearest and shown"
        let rich = "PRIVATE-TV-RICH-TEXT"
        host.applySubtitleCues([
            SubtitleCue(id: 41, startTime: 10, endTime: 12, body: .text(plain)),
            SubtitleCue(id: 42, startTime: 10.5, endTime: 13,
                        body: .richText([SubtitleTextRun(text: rich, color: nil, isItalic: true)])),
        ])
        host.refreshSubtitle(at: 11)
        DenLog.shared.flush()

        let output = DenLog.sharedRingBuffer.snapshot()
            .filter { $0.category == .subtitle }
            .map(\.message)
            .joined(separator: "\n")
        #expect(output.contains("cue #1 10.000–12.000 kind=text"))
        #expect(output.contains("nearest=10.5–13.0 text showing=text"))
        for payload in [plain, rich, "PRIVATE-TV-DIALOGUE", "PRIVATE-TV-RICH-TEXT", "nearest and shown"] {
            #expect(!output.contains(payload), "subtitle content reached the shared diagnostics event")
        }
    }

    @Test("a real stream replacement gets a fresh content-free diagnostic generation")
    func test_streamReplacementIsContentFree() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        DenLog.shared.flush()
        DenLog.sharedRingBuffer.clear()
        let identicalBody = "PRIVATE-IDENTICAL-TRACK-BODY"
        host.applySubtitleCues([
            SubtitleCue(id: 7, startTime: 10, endTime: 12, body: .text(identicalBody)),
        ])
        host.setStreams([.init(id: 1, label: "PRIVATE-SOURCE-LABEL")], current: 1)
        host.applySubtitleCues([
            SubtitleCue(id: 7, startTime: 10, endTime: 12, body: .text(identicalBody)),
        ])
        DenLog.shared.flush()

        let output = DenLog.sharedRingBuffer.snapshot().filter { $0.category == .subtitle }.map(\.message)
        #expect(output.filter { $0.contains("cue #1 10.000–12.000 kind=text") }.count == 2)
        #expect(!output.joined().contains(identicalBody))
    }

    @Test("source-provided track names cannot enter the typed diagnostic")
    func test_trackNameIsOmitted() {
        let track = TrackInfo(
            id: 9, name: "PRIVATE-TRACK-NAME arbitrary subtitle payload", codec: "SUBRIP<script>",
            language: "EN<script>", channels: 0, bitrate: 0, isDefault: true, isForced: false,
            isHearingImpaired: true, isCommentary: false)
        DenLog.shared.flush()
        DenLog.sharedRingBuffer.clear()
        DenLog.shared.subtitle(.info, .trackListed(PlayerHostController.diagnosticTrack(track)))
        DenLog.shared.flush()

        let output = DenLog.sharedRingBuffer.snapshot().map(\.message).joined(separator: "\n")
        #expect(!output.contains("PRIVATE-TRACK-NAME"))
        #expect(!output.contains("arbitrary subtitle payload"))
        #expect(!output.contains("<script>"))
        #expect(output.contains("id=9") && output.contains("sdh") && output.contains("default"))
    }
}
