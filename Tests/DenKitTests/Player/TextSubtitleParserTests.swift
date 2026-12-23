import Foundation
import Testing
@testable import DenKit

@Suite("Text subtitle parser")
struct TextSubtitleParserTests {
    @Test("SRT and WebVTT timings become sanitized cues")
    func parsesTextFormats() throws {
        let data = Data("""
        WEBVTT

        00:00:01.250 --> 00:00:03.000 align:middle
        <i>Hello &amp; welcome</i>

        2
        00:04,000 --> 00:06,500
        Next line
        """.utf8)
        let cues = TextSubtitleParser.parse(data)
        #expect(cues.count == 2)
        #expect(cues[0] == TextSubtitleCue(start: 1.25, end: 3, text: "Hello & welcome"))
        #expect(cues[1].contains(5))
        #expect(!cues[1].contains(7))
    }

    @Test("malformed and empty cues fail closed")
    func dropsMalformedCues() {
        let data = Data("00:99:00 --> 00:00:01\nBad\n\n00:00:02 --> 00:00:01\nBackwards".utf8)
        #expect(TextSubtitleParser.parse(data).isEmpty)
    }
}
