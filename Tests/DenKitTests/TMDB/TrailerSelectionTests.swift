import Foundation
import Testing
@testable import DenKit

/// Picking WHICH YouTube video to play. The downloader can only serve what the source has, so this choice
/// caps the trailer's quality before den-reel is even asked.
@Suite("Trailer selection")
struct TrailerSelectionTests {
    private func decode(_ json: String) throws -> TMDBWire.VideosResponse {
        try JSONDecoder.tmdb.decode(TMDBWire.VideosResponse.self, from: Data(json.utf8))
    }

    /// The regression: first-match order meant a 480p upload could beat a 1080p one for the same film.
    @Test("the highest-resolution official trailer wins, not the first listed")
    func test_prefersHighestResolution() throws {
        let response = try decode("""
        {"results":[
          {"key":"low","site":"YouTube","type":"Trailer","official":true,"size":480},
          {"key":"high","site":"YouTube","type":"Trailer","official":true,"size":1080}
        ]}
        """)
        #expect(response.bestYouTubeTrailerKey == "high")
    }

    @Test("a full trailer beats a sharper teaser")
    func test_kindBeatsResolution() throws {
        let response = try decode("""
        {"results":[
          {"key":"teaser","site":"YouTube","type":"Teaser","official":true,"size":1080},
          {"key":"trailer","site":"YouTube","type":"Trailer","official":true,"size":480}
        ]}
        """)
        #expect(response.bestYouTubeTrailerKey == "trailer")
    }

    @Test("official beats a fan upload at the same resolution")
    func test_officialWins() throws {
        let response = try decode("""
        {"results":[
          {"key":"fan","site":"YouTube","type":"Trailer","official":false,"size":1080},
          {"key":"official","site":"YouTube","type":"Trailer","official":true,"size":1080}
        ]}
        """)
        #expect(response.bestYouTubeTrailerKey == "official")
    }

    /// Above 1080p YouTube only serves VP9/AV1, which den-reel refuses (no hardware decode on the device),
    /// so a 2160 entry is worth no more than a 1080 one — and must not outrank a newer 1080p re-cut.
    @Test("4K is not preferred over 1080p, since it can't be served")
    func test_resolutionCappedAt1080() throws {
        let response = try decode("""
        {"results":[
          {"key":"uhd","site":"YouTube","type":"Trailer","official":true,"size":2160,
           "published_at":"2020-01-01T00:00:00.000Z"},
          {"key":"newer","site":"YouTube","type":"Trailer","official":true,"size":1080,
           "published_at":"2024-01-01T00:00:00.000Z"}
        ]}
        """)
        #expect(response.bestYouTubeTrailerKey == "newer")
    }

    @Test("a teaser is used when no trailer exists")
    func test_fallsBackToTeaser() throws {
        let response = try decode("""
        {"results":[
          {"key":"clip","site":"YouTube","type":"Clip","official":true,"size":1080},
          {"key":"teaser","site":"YouTube","type":"Teaser","official":true,"size":480}
        ]}
        """)
        #expect(response.bestYouTubeTrailerKey == "teaser")
    }

    @Test("non-YouTube sources are ignored, and no video yields nil")
    func test_ignoresOtherSites() throws {
        #expect(try decode("""
        {"results":[{"key":"v","site":"Vimeo","type":"Trailer","official":true,"size":1080}]}
        """).bestYouTubeTrailerKey == nil)
        #expect(try decode(#"{"results":[]}"#).bestYouTubeTrailerKey == nil)
    }

    /// Older TMDB entries carry no size/published_at; they must still be selectable.
    @Test("entries missing size still rank")
    func test_missingSizeIsUsable() throws {
        let response = try decode("""
        {"results":[{"key":"old","site":"YouTube","type":"Trailer","official":true}]}
        """)
        #expect(response.bestYouTubeTrailerKey == "old")
    }
}
