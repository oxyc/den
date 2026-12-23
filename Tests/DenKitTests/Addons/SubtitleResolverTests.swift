import Foundation
import Testing
@testable import DenKit

@Suite("SubtitleResolver + selection")
struct SubtitleResolverTests {
    struct FakeIDSource: ExternalIDSource {
        let imdb: IMDbID?
        func externalIDs(_ id: MediaIdentifier) async throws -> ExternalIDs { ExternalIDs(imdb: imdb) }
    }

    private func addon(stub fixture: String) throws -> AddonClient {
        let mock = MockHTTPClient().on("/subtitles/", .ok(try Fixtures.data(fixture)))
        return AddonClient(httpClient: mock, baseURL: URL(string: "https://os.example")!)
    }

    @Test("gathers subtitles from all addons")
    func test_resolve() async throws {
        let resolver = SubtitleResolver(
            addons: [try addon(stub: "stremio/subtitles.json"), try addon(stub: "stremio/subtitles.json")],
            idResolver: IDResolver(source: FakeIDSource(imdb: IMDbID("tt0137523"))))
        let subs = await resolver.resolve(MediaIdentifier(550, .movie))
        #expect(subs.count == 2)   // 2 subs × 2 addons, but the same two files — each listed once
    }

    @Test("noIMDb → no subtitles")
    func test_noIMDb() async throws {
        let resolver = SubtitleResolver(
            addons: [try addon(stub: "stremio/subtitles.json")],
            idResolver: IDResolver(source: FakeIDSource(imdb: nil)))
        #expect(await resolver.resolve(MediaIdentifier(550, .movie)).isEmpty)
    }

    @Test("a failing addon contributes nothing")
    func test_resilient() async throws {
        let failing = AddonClient(httpClient: MockHTTPClient().on("/subtitles/", .status(500)),
                                  baseURL: URL(string: "https://bad.example")!)
        let resolver = SubtitleResolver(
            addons: [try addon(stub: "stremio/subtitles.json"), failing],
            idResolver: IDResolver(source: FakeIDSource(imdb: IMDbID("tt0137523"))))
        #expect(await resolver.resolve(MediaIdentifier(550, .movie)).count == 2)
    }

    @Test("a series episode resolves subtitles — the case that silently returned none")
    func test_resolve_episode() async throws {
        let resolver = SubtitleResolver(
            addons: [try addon(stub: "stremio/subtitles.json")],
            idResolver: IDResolver(source: FakeIDSource(imdb: IMDbID("tt1846197"))))
        let subs = await resolver.resolve(MediaIdentifier(283_297, .tv), season: 1, episode: 4)
        #expect(subs.count == 2)
    }

    @Test("a series without an episode can't be addressed at all")
    func test_resolve_seriesWithoutEpisode() async throws {
        // The addon protocol asks for `tt…:S:E`, so there is nothing to look up. This returned empty
        // silently, and because the app never passed season/episode, EVERY episode took this path.
        let resolver = SubtitleResolver(
            addons: [try addon(stub: "stremio/subtitles.json")],
            idResolver: IDResolver(source: FakeIDSource(imdb: IMDbID("tt1846197"))))
        #expect(await resolver.resolve(MediaIdentifier(283_297, .tv)).isEmpty)
    }

    @Test("results keep the addons' installed order and list each file once")
    func test_resolve_orderedAndDeduplicated() async throws {
        let first = AddonClient(httpClient: MockHTTPClient().on("/subtitles/", .ok(Data(
            #"{"subtitles":[{"id":"a","url":"https://x/a.srt","lang":"eng"}]}"#.utf8))),
            baseURL: URL(string: "https://first.example")!)
        let second = AddonClient(httpClient: MockHTTPClient().on("/subtitles/", .ok(Data(
            #"{"subtitles":[{"id":"b","url":"https://x/b.srt","lang":"eng"},{"id":"a2","url":"https://x/a.srt","lang":"eng"}]}"#.utf8))),
            baseURL: URL(string: "https://second.example")!)
        let resolver = SubtitleResolver(addons: [first, second],
                                        idResolver: IDResolver(source: FakeIDSource(imdb: IMDbID("tt0137523"))))
        let subs = await resolver.resolve(MediaIdentifier(550, .movie))
        #expect(subs.map(\.url.lastPathComponent) == ["a.srt", "b.srt"])
    }
}
