import Foundation
import Testing
@testable import DenKit

@Suite("AddonResolver (M3-04)")
struct AddonResolverTests {
    struct FakeIDSource: ExternalIDSource {
        let imdb: IMDbID?
        func externalIDs(_ id: MediaIdentifier) async throws -> ExternalIDs { ExternalIDs(imdb: imdb) }
    }

    private func addon(stub fixture: String) throws -> AddonClient {
        let mock = MockHTTPClient().on("/stream/", .ok(try Fixtures.data(fixture)))
        return AddonClient(httpClient: mock, baseURL: URL(string: "https://addon.example")!)
    }

    @Test("gathers + ranks streams from all addons, de-duping identical URLs (VX-05)")
    func test_resolve() async throws {
        let idResolver = IDResolver(source: FakeIDSource(imdb: IMDbID("tt0137523")))
        let resolver = AddonResolver(
            addons: [try addon(stub: "stremio/stream_movie.json"), try addon(stub: "stremio/stream_movie.json")],
            idResolver: idResolver)
        let ranked = await resolver.resolve(MediaIdentifier(550, .movie))
        // Both addons return the same 2 http streams (same URLs) → deduped to 2 (was 4 pre-VX-05).
        #expect(ranked.count == 2)
    }

    @Test("Hearth playback source provenance travels only from an authority-marked client")
    func hearthSourceProvenance() async {
        let body = Data(#"""
        {"denSourcePresentation":{"version":1,"minimumClientVersion":1,"interfaceLocale":"en-US"},
         "streams":[{"url":"https://media.example/video.mkv","name":"4K HDR",
         "denSource":{"contentRef":"cref-1","sourceOptionId":"opt-1","readiness":"ready","actions":["play"]}}]}
        """#.utf8)
        let mock = MockHTTPClient().on("/stream/", .ok(body))
        let manifest = URL(string: "https://hearth.example/den/cfg/manifest.json")!
        let trusted = AddonClient(
            httpClient: mock, baseURL: manifest.deletingLastPathComponent(),
            hearthManifestURL: manifest, sourcePresentationLocale: "en-US"
        )
        let untrusted = AddonClient(
            httpClient: mock, baseURL: manifest.deletingLastPathComponent(),
            sourcePresentationLocale: "en-US"
        )
        let id = MediaIdentifier(550, .movie)
        let ids = IDResolver(source: FakeIDSource(imdb: IMDbID("tt0137523")))
        #expect(await AddonResolver(addons: [trusted], idResolver: ids)
            .resolve(id).first?.hearthPlaybackSource?.sourceOptionID == "opt-1")
        #expect(await AddonResolver(addons: [untrusted], idResolver: ids)
            .resolve(id).first?.hearthPlaybackSource == nil)
    }

    @Test("dedupedByURL keeps the best-ranked instance + preserves order")
    func test_dedupedByURL() {
        func rs(_ id: String, _ urlStr: String) -> RankedStream {
            RankedStream(stream: AddonStream(id: id, url: URL(string: urlStr)!, title: id, behaviorHints: .none),
                         metadata: StreamMetadata())
        }
        // Ranking runs first, so the first occurrence of a URL is the best-ranked one.
        let out = AddonResolver.dedupedByURL([
            rs("best-a", "https://x/a"), rs("b", "https://x/b"), rs("dupe-a", "https://x/a"),
        ])
        #expect(out.map(\.id) == ["best-a", "b"])
    }

    @Test("noIMDb → no streams (discovery-only)")
    func test_noIMDb() async throws {
        let resolver = AddonResolver(
            addons: [try addon(stub: "stremio/stream_movie.json")],
            idResolver: IDResolver(source: FakeIDSource(imdb: nil)))
        let ranked = await resolver.resolve(MediaIdentifier(550, .movie))
        #expect(ranked.isEmpty)
    }

    @Test("series without season/episode → empty")
    func test_seriesNeedsEpisode() async throws {
        let resolver = AddonResolver(
            addons: [try addon(stub: "stremio/stream_movie.json")],
            idResolver: IDResolver(source: FakeIDSource(imdb: IMDbID("tt0944947"))))
        let ranked = await resolver.resolve(MediaIdentifier(1399, .tv))   // no season/episode
        #expect(ranked.isEmpty)
    }

    @Test("resolveOutcome distinguishes streams / confirmed-empty / undetermined")
    func test_resolveOutcome() async throws {
        let imdb = FakeIDSource(imdb: IMDbID("tt0137523"))
        // streams present
        let withStreams = AddonResolver(addons: [try addon(stub: "stremio/stream_movie.json")],
                                        idResolver: IDResolver(source: imdb))
        if case .streams(let s, _) = await withStreams.resolveOutcome(MediaIdentifier(550, .movie)) {
            #expect(!s.isEmpty)
        } else {
            Issue.record("expected .streams")
        }
        // an addon answered with zero streams → confirmed empty
        let empty = AddonClient(httpClient: MockHTTPClient().on("/stream/", .ok(Data(#"{"streams":[]}"#.utf8))),
                                baseURL: URL(string: "https://addon.example")!)
        #expect(await AddonResolver(addons: [empty], idResolver: IDResolver(source: imdb))
            .resolveOutcome(MediaIdentifier(550, .movie)) == .confirmedEmpty)
        let cinemaOnly = AddonClient(
            httpClient: MockHTTPClient().on("/stream/", .ok(Data(
                #"{"streams":[],"den":{"v":1,"answerKind":"empty","unavailabilityReason":"only_cinema_recordings"}}"#.utf8
            ))),
            baseURL: URL(string: "https://addon.example")!
        )
        #expect(await AddonResolver(addons: [cinemaOnly], idResolver: IDResolver(source: imdb))
            .resolveOutcome(MediaIdentifier(550, .movie)) == .onlyCinemaRecordings)
        // every addon failed → undetermined (must NOT be treated as "no streams")
        let failing = AddonClient(httpClient: MockHTTPClient().on("/stream/", .status(500)),
                                  baseURL: URL(string: "https://bad.example")!)
        #expect(await AddonResolver(addons: [failing], idResolver: IDResolver(source: imdb))
            .resolveOutcome(MediaIdentifier(550, .movie)) == .undetermined)
        // TMDB has no imdb_id → .noIMDb (a data gap, distinct from a transient .undetermined)
        #expect(await AddonResolver(addons: [empty], idResolver: IDResolver(source: FakeIDSource(imdb: nil)))
            .resolveOutcome(MediaIdentifier(550, .movie)) == .noIMDb)
    }

    @Test("a failing addon contributes nothing, not a failure")
    func test_resilient() async throws {
        let failing = AddonClient(httpClient: MockHTTPClient().on("/stream/", .status(500)),
                                  baseURL: URL(string: "https://bad.example")!)
        let resolver = AddonResolver(
            addons: [try addon(stub: "stremio/stream_movie.json"), failing],
            idResolver: IDResolver(source: FakeIDSource(imdb: IMDbID("tt0137523"))))
        let ranked = await resolver.resolve(MediaIdentifier(550, .movie))
        #expect(ranked.count == 2)   // only the good addon's streams
    }
}
