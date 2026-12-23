import Foundation
import Testing
@testable import DenKit

@Suite("Addon meta + TrailerResolver (T3)")
struct TrailerResolverTests {
    struct FakeIDSource: ExternalIDSource {
        let imdb: IMDbID?
        func externalIDs(_ id: MediaIdentifier) async throws -> ExternalIDs { ExternalIDs(imdb: imdb) }
    }

    private func addon(_ mock: MockHTTPClient) -> AddonClient {
        AddonClient(httpClient: mock, baseURL: URL(string: "https://addon.example")!)
    }
    private func resolver(_ addons: [AddonClient], imdb: IMDbID? = IMDbID("tt0137523")) -> TrailerResolver {
        TrailerResolver(addons: addons, idResolver: IDResolver(source: FakeIDSource(imdb: imdb)))
    }

    @Test("meta parses both shapes")
    func test_metaParse() async throws {
        let direct = addon(MockHTTPClient().on("/meta/", .ok(try Fixtures.data("stremio/meta_direct.json"))))
        let m1 = try await direct.meta(type: .movie, id: "tt0137523")
        #expect(m1.directTrailerURLs.map(\.absoluteString) == ["https://cdn.example/fight-club.mp4"])
        #expect(m1.youtubeIDs.isEmpty)

        let yt = addon(MockHTTPClient().on("/meta/", .ok(try Fixtures.data("stremio/meta_yt.json"))))
        let m2 = try await yt.meta(type: .movie, id: "tt0137523")
        #expect(m2.youtubeIDs == ["ytTRAILERkey"])
        #expect(m2.directTrailerURLs.isEmpty)
    }

    @Test("direct-URL trailer wins → inline")
    func test_inlinePreferred() async throws {
        let http = MockHTTPClient().on("/meta/", .ok(try Fixtures.data("stremio/meta_direct.json")))
        let direct = addon(http)
        let result = await resolver([direct]).resolve(MediaIdentifier(550, .movie), tmdbTrailerKey: "tmdbKEY")
        #expect(result == .inline([URL(string: "https://cdn.example/fight-club.mp4")!]))
        #expect(http.requestedURLs == [
            "https://addon.example/prepare/movie/tmdb:550.json?v=2&surface=audible&player=native&intent=play&imdb=tt0137523",
            "https://addon.example/meta/movie/tmdb:550.json?imdb=tt0137523",
        ])
    }

    @Test("a generic addon can fall back to its legacy IMDb-only meta route")
    func legacyIMDbFallback() async throws {
        let http = MockHTTPClient()
            .on("tmdb:550", .status(404))
            .on("tt0137523", .ok(try Fixtures.data("stremio/meta_direct.json")))
        let result = await resolver([addon(http)]).resolve(MediaIdentifier(550, .movie))

        #expect(result == .inline([URL(string: "https://cdn.example/fight-club.mp4")!]))
        #expect(http.requestedURLs == [
            "https://addon.example/prepare/movie/tmdb:550.json?v=2&surface=audible&player=native&intent=play&imdb=tt0137523",
            "https://addon.example/meta/movie/tt0137523.json",
        ])
    }

    @Test("Reel v2 native HLS wins over its stale legacy play link")
    func reelV2NativeHLS() async {
        let body = #"""
        {"primaryPlan":{"sources":[
          {"delivery":{"type":"reel","capability":"m/s/opaque?s=bad"}},
          {"delivery":{"type":"reel","capability":"m/n/native?s=good"}}
        ]}}
        """#
        let http = MockHTTPClient().on("/prepare/", .json(body))
        let result = await resolver([addon(http)]).resolve(MediaIdentifier(550, .movie))

        #expect(result == .inline([URL(string: "https://addon.example/m/n/native?s=good")!]))
        #expect(http.requestedURLs.count == 1)
    }

    /// The production case (2026-11-19): the primary was an age-gated video whose master Reel refuses with a
    /// 403. Reading only the primary's plan left the player one candidate, so the title showed no trailer.
    @Test("Reel v2 alternates follow the primary as their native masters")
    func reelV2Alternates() async {
        let body = #"""
        {"v":2,"primary":{"id":"ageGated001","planUrl":"../../sources/ageGated001.json?s=a"},
         "primaryPlan":{"sources":[{"delivery":{"type":"reel","capability":"m/n/primary?s=plan"}}]},
         "meta":{"links":[
           {"planUrl":"../../sources/ageGated001.json?s=a","nativeMaster":"m/n/primary?s=link"},
           {"planUrl":"../../sources/liveSecond1.json?s=b","nativeMaster":"m/n/second?s=b"},
           {"planUrl":"../../sources/liveThird01.json?s=c","nativeMaster":"m/s/carried?s=c"},
           {"planUrl":"../../sources/liveFourth1.json?s=d","nativeMaster":"m/n/fourth?s=d"}
         ]}}
        """#
        let http = MockHTTPClient().on("/prepare/", .json(body))
        let result = await resolver([addon(http)]).resolve(MediaIdentifier(83295, .tv))

        #expect(result == .inline([
            URL(string: "https://addon.example/m/n/primary?s=plan")!,
            URL(string: "https://addon.example/m/n/second?s=b")!,
            URL(string: "https://addon.example/m/n/fourth?s=d")!,
        ]))
        #expect(http.requestedURLs.count == 1)
    }

    @Test("a refused trailer URL is skipped for the session, in order")
    func refusedTrailersAreSkipped() {
        let refused = RefusedTrailers()
        let urls = ["a", "b", "c"].map { URL(string: "https://addon.example/m/n/\($0)")! }
        refused.record(urls[0])
        #expect(refused.playable(urls) == [urls[1], urls[2]])
        refused.record(urls[2])
        #expect(refused.playable(urls) == [urls[1]])
    }

    @Test("an unavailable Reel primary is skipped and its alternates still play")
    func reelV2UnavailablePrimary() async {
        let body = #"""
        {"v":2,"primary":{"id":"deadPrimary","planUrl":"../../sources/deadPrimary.json?s=a"},"primaryPlan":null,
         "degraded":{"reason":"primary_unavailable","status":403},
         "meta":{"links":[
           {"planUrl":"../../sources/deadPrimary.json?s=a","nativeMaster":"m/n/dead?s=a"},
           {"planUrl":"../../sources/liveSecond1.json?s=b","nativeMaster":"m/n/second?s=b"}
         ]}}
        """#
        let http = MockHTTPClient().on("/prepare/", .json(body))
        let result = await resolver([addon(http)]).resolve(MediaIdentifier(550, .movie))

        #expect(result == .inline([URL(string: "https://addon.example/m/n/second?s=b")!]))
        #expect(http.requestedURLs.count == 1)
    }

    @Test("yt-only addon → Open-in-YouTube")
    func test_youtubeFromAddon() async throws {
        let yt = addon(MockHTTPClient().on("/meta/", .ok(try Fixtures.data("stremio/meta_yt.json"))))
        let result = await resolver([yt]).resolve(MediaIdentifier(550, .movie))
        #expect(result == .youtube("ytTRAILERkey"))
    }

    @Test("an inline answer falls back to the add-on's YouTube id, else the TMDB key")
    func inlineYouTubeFallback() async throws {
        let direct = addon(MockHTTPClient().on("/meta/", .ok(try Fixtures.data("stremio/meta_direct.json"))))
        let yt = addon(MockHTTPClient().on("/meta/", .ok(try Fixtures.data("stremio/meta_yt.json"))))
        let both = await resolver([direct, yt]).answer(MediaIdentifier(550, .movie), tmdbTrailerKey: "tmdbKEY")
        #expect(both.youtubeFallback == "ytTRAILERkey")

        let only = await resolver([direct]).answer(MediaIdentifier(550, .movie), tmdbTrailerKey: "tmdbKEY")
        #expect(only.youtubeFallback == "tmdbKEY")
        #expect(await resolver([direct]).answer(MediaIdentifier(550, .movie)).youtubeFallback == nil)
    }

    @Test("no addon meta → TMDB key floor")
    func test_tmdbFloor() async {
        let result = await resolver([]).resolve(MediaIdentifier(550, .movie), tmdbTrailerKey: "tmdbKEY")
        #expect(result == .youtube("tmdbKEY"))
    }

    @Test("no addons, no key → none")
    func test_none() async {
        let result = await resolver([]).resolve(MediaIdentifier(550, .movie))
        #expect(result == ResolvedTrailer.none)
    }

    /// den-reel's answer as it now reads: a link relative to the `/meta` URL asked, under an install's config.
    private static let relativeMeta = #"""
    {"meta":{"links":[{"trailers":"../../../play/vidKey12345.mp4?s=tag&i=iid&e=0"},
                      {"trailers":"https://cdn.example/absolute.mp4"}]}}
    """#

    @Test("a relative trailer link resolves against the /meta URL asked; an absolute one is kept")
    func test_relativeLink() async throws {
        let install = AddonClient(httpClient: MockHTTPClient().on("/meta/", .json(Self.relativeMeta)),
                                  baseURL: URL(string: "https://d.den.example/den/cfg")!)
        let meta = try await install.meta(type: .movie, id: "tt0137523")
        #expect(meta.directTrailerURLs.map(\.absoluteString) == [
            "https://d.den.example/den/play/vidKey12345.mp4?s=tag&i=iid&e=0",
            "https://cdn.example/absolute.mp4",
        ])
    }

    /// AVPlayer fetches the trailer itself, so the resolver places it: on the LAN entry at home, on the public
    /// relay away — the same as every request `RoutedHTTPClient` sends.
    @Test("a relative trailer link plays from the LAN at home and from the public relay away")
    func test_relativeLinkIsRouted() async throws {
        let lanEdge = URL(string: "http://192.168.1.10:8094")!
        let healthy = MockHTTPClient.Stub.json(#"{"status":"ok"}"#)
        func routes(answering hosts: [String], home: Bool) async -> OriginRoutes {
            let routes = OriginRoutes(defaults: UserDefaults(suiteName: "den.test.trailer.\(UUID().uuidString)")!)
            routes.update(table: RoutesTableTests.table)
            let probe = MockHTTPClient().setFallback(.failure(URLError(.cannotConnectToHost)))
            for host in hosts { probe.on("\(host)/health", healthy) }
            await routes.refresh(edge: lanEdge, probe: probe) { _ in home }
            return routes
        }
        func trailer(_ routes: OriginRoutes) async -> ResolvedTrailer {
            let install = AddonClient(httpClient: MockHTTPClient().on("/meta/", .json(Self.relativeMeta)),
                                      baseURL: URL(string: "https://d.den.example/den/cfg")!)
            return await TrailerResolver(addons: [install], idResolver: IDResolver(source: FakeIDSource(imdb: IMDbID("tt0137523"))),
                                         routes: routes).resolve(MediaIdentifier(550, .movie))
        }
        let atHome = await trailer(await routes(answering: ["192.168.1.10:8090/den"], home: true))
        #expect(atHome == .inline([URL(string: "http://192.168.1.10:8090/den/play/vidKey12345.mp4?s=tag&i=iid&e=0")!,
                                   URL(string: "https://cdn.example/absolute.mp4")!]))
        let away = await trailer(await routes(answering: ["d.den.example/den"], home: false))
        #expect(away == .inline([URL(string: "https://d.den.example/den/play/vidKey12345.mp4?s=tag&i=iid&e=0")!,
                                 URL(string: "https://cdn.example/absolute.mp4")!]))
    }

    @Test("an unreachable addon is not 'no trailer'")
    func unreachableAddonIsNotNone() async {
        let down = MockHTTPClient().setFallback(.failure(URLError(.cannotConnectToHost)))
        let result = await resolver([addon(down)]).resolve(MediaIdentifier(550, .movie))
        #expect(result == .unreachable)
    }

    @Test("a failing addon beside one that says it has nothing still reads as unreachable")
    func partialFailureIsUnreachable() async {
        let down = MockHTTPClient().setFallback(.failure(URLError(.timedOut)))
        let empty = MockHTTPClient().on("/meta/", .json(#"{"meta":{}}"#)).on("/prepare/", .json("{}"))
        let result = await resolver([addon(down), addon(empty)]).resolve(MediaIdentifier(550, .movie))
        #expect(result == .unreachable)
    }

    @Test("a 5xx from the addon is a failure, not 'no trailer'")
    func serverErrorIsUnreachable() async {
        let broken = MockHTTPClient().setFallback(.status(503))
        let result = await resolver([addon(broken)]).resolve(MediaIdentifier(550, .movie))
        #expect(result == .unreachable)
    }

    @Test("both routes answering 404 is a definite 'no trailer'")
    func notFoundEverywhereIsNone() async {
        let unknown = MockHTTPClient().setFallback(.status(404))
        let result = await resolver([addon(unknown)]).resolve(MediaIdentifier(550, .movie))
        #expect(result == ResolvedTrailer.none)
    }

    @Test("a failed id bridge is unreachable, an unresolvable id is none")
    func idBridgeFailureIsUnreachable() async {
        struct Throwing: ExternalIDSource {
            func externalIDs(_ id: MediaIdentifier) async throws -> ExternalIDs { throw URLError(.notConnectedToInternet) }
        }
        let failing = TrailerResolver(addons: [], idResolver: IDResolver(source: Throwing()))
        #expect(await failing.resolve(MediaIdentifier(550, .movie)) == .unreachable)
        #expect(await resolver([], imdb: nil).resolve(MediaIdentifier(550, .movie)) == ResolvedTrailer.none)
    }

    @Test("a TMDB key still wins over an unreachable addon")
    func keyBeatsUnreachable() async {
        let down = MockHTTPClient().setFallback(.failure(URLError(.cannotConnectToHost)))
        let result = await resolver([addon(down)]).resolve(MediaIdentifier(550, .movie), tmdbTrailerKey: "K")
        #expect(result == .youtube("K"))
    }

    @Test("classification: none, failed (by reason) and ready")
    func surfaceState() {
        let inline = ResolvedTrailer.inline([URL(string: "https://reel.example/a.mp4")!])
        func state(_ r: ResolvedTrailer?, delivery: Bool = false, handoff: Bool = false) -> TrailerSurfaceState {
            TrailerSurfaceState.classify(resolved: r, deliveryFailed: delivery, handoffFailed: handoff)
        }
        #expect(state(ResolvedTrailer.none) == .none)
        #expect(state(.unreachable) == .failed(.discovery))
        #expect(state(inline, delivery: true) == .failed(.delivery))
        #expect(state(.youtube("k"), handoff: true) == .failed(.handoff))
        #expect(state(inline) == .ready)
        #expect(state(.youtube("k")) == .ready)
        #expect(state(nil) == .ready, "not answered yet is not a failure")
    }

    @Test("no imdb → falls back to the TMDB key")
    func test_noIMDb() async throws {
        let direct = addon(MockHTTPClient().on("/meta/", .ok(try Fixtures.data("stremio/meta_direct.json"))))
        let result = await resolver([direct], imdb: nil).resolve(MediaIdentifier(550, .movie), tmdbTrailerKey: "tmdbKEY")
        #expect(result == .youtube("tmdbKEY"))   // can't query addon meta without imdb
    }
}
