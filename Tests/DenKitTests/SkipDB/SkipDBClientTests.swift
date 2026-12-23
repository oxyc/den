import Foundation
import Testing
@testable import DenKit

/// `SkipDBClient` over the `MockHTTPClient` seam — decode + ms→seconds conversion, the request
/// params, `out-of-range` filtering, and the playhead lookup. Deterministic, no network.
@Suite("SkipDBClient")
struct SkipDBClientTests {
    private func imdb(_ raw: String = "tt0903747") -> IMDbID { IMDbID(raw)! }
    /// den-edge's origin, which is the only place these segments are asked for — never skipdb.tv, so the TV,
    /// the web app and every other device read one kept answer.
    private let edge = URL(string: "https://edge.example")!

    private let episodeBody = Data("""
    {
      "imdb_id": "tt0903747", "season": 1, "episode": 1,
      "segments": {
        "intro": { "start_ms": 61000, "end_ms": 91000, "match": "exact", "confidence": 0.93 },
        "recap": null,
        "outro": { "start_ms": 2760000, "end_ms": 2820000, "match": "shifted" },
        "preview": { "start_ms": 2700000, "end_ms": 2760000, "match": "out-of-range" }
      }
    }
    """.utf8)

    @Test("decodes intro + outro in seconds, drops the out-of-range preview")
    func test_skipdb_decodesAndConverts() async throws {
        let mock = MockHTTPClient().on("/skipdb/", .ok(episodeBody))
        let segs = await SkipDBClient(httpClient: mock, baseURL: edge).segments(imdbID: imdb(), season: 1, episode: 1, durationSeconds: 2820)
        #expect(segs.byKind[.intro]?.start == 61)
        #expect(segs.byKind[.intro]?.end == 91)
        #expect(segs.byKind[.intro]?.confidence == 0.93)
        #expect(segs.byKind[.outro]?.start == 2760)
        #expect(segs.byKind[.preview] == nil)   // out-of-range filtered
        #expect(segs.byKind[.recap] == nil)     // null in payload
    }

    /// den-edge keys what it keeps on the PATH, so the title and the episode have to be path segments: the
    /// same episode asked for by this TV and by a browser must land on one kept entry, or neither warms the
    /// other and sharing the route buys nothing.
    @Test("asks den-edge by path, with the runtime as the only query")
    func test_skipdb_requestParams() async throws {
        let mock = MockHTTPClient().on("/skipdb/", .ok(episodeBody))
        _ = await SkipDBClient(httpClient: mock, baseURL: edge).segments(imdbID: imdb(), season: 1, episode: 1, durationSeconds: 2820)
        #expect(mock.lastRequest?.url?.absoluteString == "https://edge.example/skipdb/tt0903747/1/1?duration=2820")

        // A film names no episode, and with no runtime there is no query at all.
        let film = MockHTTPClient().on("/skipdb/", .ok(episodeBody))
        _ = await SkipDBClient(httpClient: film, baseURL: edge).segments(imdbID: imdb("tt0111161"))
        #expect(film.lastRequest?.url?.absoluteString == "https://edge.example/skipdb/tt0111161")
    }

    @Test("active(at:) returns the segment under the playhead, else nil")
    func test_skipdb_activeAtPlayhead() async throws {
        let mock = MockHTTPClient().on("/skipdb/", .ok(episodeBody))
        let segs = await SkipDBClient(httpClient: mock, baseURL: edge).segments(imdbID: imdb())
        #expect(segs.active(at: 75, duration: 2820)?.kind == .intro)     // inside the intro
        #expect(segs.active(at: 2790, duration: 2820)?.kind == .outro)   // inside the credits
        #expect(segs.active(at: 500, duration: 2820) == nil)             // between segments
    }

    @Test("a non-200 response is an empty result, not an error")
    func test_skipdb_missIsEmpty() async throws {
        let mock = MockHTTPClient().on("/skipdb/", MockHTTPClient.Stub(status: 404, body: Data(), error: nil))
        let segs = await SkipDBClient(httpClient: mock, baseURL: edge).segments(imdbID: imdb())
        #expect(segs.isEmpty)
    }

    /// A release's runtime is usually NOT the encode SkipDB's community timed, and it answers
    /// `out-of-range` then — times it deliberately leaves unadjusted, which the client drops. That used to
    /// mean no Skip button at all, with nothing logged to say segments existed. Asked again with no
    /// runtime, SkipDB answers the reference times as `agnostic` instead.
    @Test("an out-of-range answer is asked again without the runtime")
    func test_skipdb_retriesWithoutDuration() async throws {
        let outOfRange = Data("""
        {"imdb_id": "tt0111161", "segments": {
          "intro": null, "recap": null,
          "outro": { "start_ms": 8331300, "end_ms": 8552600, "match": "out-of-range", "confidence": 0.6 },
          "preview": null }}
        """.utf8)
        let agnostic = Data("""
        {"imdb_id": "tt0111161", "segments": {
          "intro": null, "recap": null,
          "outro": { "start_ms": 8331300, "end_ms": 8552600, "match": "agnostic", "confidence": 0.75 },
          "preview": null }}
        """.utf8)
        let mock = MockHTTPClient().onSequence("/skipdb/", [.ok(outOfRange), .ok(agnostic)])
        let segs = await SkipDBClient(httpClient: mock, baseURL: edge).segments(imdbID: imdb("tt0111161"),
                                                                durationSeconds: 8520)
        #expect(segs.byKind[.outro]?.start == 8331.3)
        #expect(segs.byKind[.outro]?.confidence == 0.75)
        #expect(mock.requestCount == 2)
        #expect(mock.requestedURLs[0].contains("duration=8520"))
        #expect(!mock.requestedURLs[1].contains("duration="), "the second ask names no runtime")
    }

    /// A title SkipDB holds nothing for must not be asked twice every time it plays — the retry is for an
    /// answer that HELD segments and lost them to the filter, not for a miss.
    @Test("a title with no segments at all is asked for once")
    func test_skipdb_noSegmentsIsNotRetried() async throws {
        let empty = Data("""
        {"imdb_id": "tt0903747", "segments": { "intro": null, "recap": null, "outro": null, "preview": null }}
        """.utf8)
        let mock = MockHTTPClient().on("/skipdb/", .ok(empty))
        let segs = await SkipDBClient(httpClient: mock, baseURL: edge).segments(imdbID: imdb(), durationSeconds: 2820)
        #expect(segs.isEmpty)
        #expect(mock.requestCount == 1)
    }

    /// Auto-skip acts only on times SkipDB aligned to THIS encode: exact, or shifted to fit. A reference
    /// -encode segment still offers its button, because being unsure is a reason not to act rather than a
    /// reason to withhold the offer.
    @Test("only times aligned to this encode may auto-skip")
    func test_skipdb_autoSkipNeedsAlignedTimes() {
        let exact = SkipSegment(kind: .outro, start: 100, end: 200, confidence: 0.9)
        let shifted = SkipSegment(kind: .outro, start: 100, end: 200, confidence: 0.82)
        let agnostic = SkipSegment(kind: .outro, start: 100, end: 200, confidence: 0.75)
        #expect(exact.canAutoSkip)
        #expect(shifted.canAutoSkip)
        #expect(!agnostic.canAutoSkip)
        #expect(SkipSegments([.outro: agnostic]).active(at: 150, duration: 200)?.kind == .outro,
                "still offered under the playhead, whatever its confidence")
    }

    @Test("an outro needs a known duration and must begin in the back half")
    func test_skipdb_outroNeedsPlausibleDuration() {
        let early = SkipSegment(kind: .outro, start: 100, end: 200, confidence: 0.9, match: "exact")
        let late = SkipSegment(kind: .outro, start: 1_250, end: 1_320, confidence: 0.75, match: "agnostic")

        #expect(SkipSegments([.outro: early]).active(at: 150, duration: 1_320) == nil,
                "even a high-confidence provider answer cannot call ordinary early content credits")
        #expect(SkipSegments([.outro: late]).active(at: 1_260, duration: 0) == nil,
                "without a duration an outro has no safe end-of-title anchor")
        #expect(SkipSegments([.outro: late]).active(at: 1_260, duration: 1_320) == late,
                "a low-confidence but plausible outro remains available as a manual action")
    }

    @Test("unknown duration preserves early non-outro controls")
    func test_skipdb_unknownDurationKeepsIntroAndRecap() {
        let intro = SkipSegment(kind: .intro, start: 10, end: 40)
        let recap = SkipSegment(kind: .recap, start: 45, end: 80)
        let segments = SkipSegments([.intro: intro, .recap: recap])
        #expect(segments.active(at: 20, duration: 0) == intro)
        #expect(segments.active(at: 50, duration: 0) == recap)
    }

    /// A re-ask adds missing kinds, preserves a better known answer, and upgrades an early agnostic answer.
    @Test("a later answer adds kinds and upgrades only to higher-confidence times")
    func test_skipdb_addingPrefersConfidence() {
        let intro = SkipSegment(kind: .intro, start: 10, end: 70, confidence: 0.9)
        let otherIntro = SkipSegment(kind: .intro, start: 0, end: 90, confidence: 0.75, match: "agnostic")
        let outro = SkipSegment(kind: .outro, start: 2700, end: 2800, match: "detected")
        let known = SkipSegments([.intro: intro])
        #expect(!known.hasIntroAndOutro)
        let merged = known.adding(SkipSegments([.intro: otherIntro, .outro: outro]))
        #expect(merged.byKind[.intro] == intro)
        #expect(merged.byKind[.outro] == outro)
        #expect(merged.hasIntroAndOutro)
        #expect(known.adding(.none) == known)
        let upgraded = SkipSegments([.intro: otherIntro]).adding(SkipSegments([.intro: intro]))
        #expect(upgraded.byKind[.intro] == intro)
    }

    @Test("the match name reaches the segment")
    func test_skipdb_matchIsKept() async throws {
        let body = Data("""
        {"segments": {"intro": {"start_ms": 1000, "end_ms": 61000, "match": "detected", "confidence": 0.9}}}
        """.utf8)
        let mock = MockHTTPClient().on("/skipdb/", .ok(body))
        let segs = await SkipDBClient(httpClient: mock, baseURL: edge).segments(imdbID: imdb())
        #expect(segs.byKind[.intro]?.match == "detected")
    }
}
