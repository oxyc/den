import Foundation
import Testing
@testable import DenKit

@Suite("PlexClient")
struct PlexTests {
    private let server = URL(string: "https://plex.example")!
    private func client(_ mock: MockHTTPClient) -> PlexClient {
        PlexClient(httpClient: mock, serverURL: server, token: "plextoken")
    }

    @Test("search decodes metadata + part key")
    func test_search() async throws {
        let mock = MockHTTPClient().on("/search", .ok(try Fixtures.data("plex/search.json")))
        let items = try await client(mock).search(term: "fight")
        #expect(items.count == 1)
        #expect(items[0].title == "Fight Club")
        #expect(items[0].container == .mkv)
        #expect(items[0].partKey == "/library/parts/9/file.mkv")
        let url = try #require(mock.lastRequest?.url?.absoluteString)
        #expect(url.contains("query=fight"))
        #expect(url.contains("X-Plex-Token=plextoken"))
    }

    @Test("year filter narrows results")
    func test_searchYearFilter() async throws {
        let mock = MockHTTPClient().on("/search", .ok(try Fixtures.data("plex/search.json")))
        #expect(try await client(mock).search(term: "fight", year: 1999).count == 1)
        #expect(try await client(mock).search(term: "fight", year: 2020).isEmpty)
    }

    @Test("candidate carries the token + routes mkv to the universal engine")
    func test_candidate() async throws {
        let mock = MockHTTPClient().on("/search", .ok(try Fixtures.data("plex/search.json")))
        let item = try await client(mock).search(term: "fight")[0]
        let candidate = client(mock).candidate(for: item)
        #expect(candidate.origin == .plex)
        #expect(candidate.url.absoluteString.contains("X-Plex-Token=plextoken"))
        #expect(candidate.engine == .universal)
    }

    @Test("401 → unauthorized")
    func test_unauthorized() async throws {
        let mock = MockHTTPClient().on("/search", .status(401))
        await #expect(throws: PlexError.unauthorized) {
            _ = try await client(mock).search(term: "x")
        }
    }
}

@Suite("Device profile (V2-02)")
struct DeviceProfileTests {
    @Test("AVPlayer profile direct-plays MP4/HEVC but not MKV")
    func test_avProfile() {
        let profile = DeviceProfileBuilder.profile(for: .avPlayer)
        #expect(profile.canDirectPlay(container: .mp4, codec: .hevc))
        #expect(profile.canDirectPlay(container: .mkv, codec: .h264) == false)
    }

    @Test("universal-engine profile direct-plays MKV but never AV1 (no A15 HW)")
    func test_universalProfile() {
        let profile = DeviceProfileBuilder.profile(for: .universal)
        #expect(profile.canDirectPlay(container: .mkv, codec: .hevc))
        #expect(profile.canDirectPlay(container: .mkv, codec: .av1) == false)
    }

    @Test("combined profile spans both engines")
    func test_combined() {
        let combined = DeviceProfileBuilder.combined
        #expect(combined.directPlayContainers.contains(.mkv))
        #expect(combined.directPlayContainers.contains(.hls))
    }
}

@Suite("SourceResolver (M2-07)")
struct SourceResolverTests {
    struct StubSource: LibrarySource {
        let candidates: [StreamCandidate]
        func matches(name: String, year: Int?) async -> [StreamCandidate] { candidates }
    }
    struct FailingSource: LibrarySource {
        func matches(name: String, year: Int?) async -> [StreamCandidate] { [] }
    }

    private func candidate(_ id: String, origin: StreamCandidate.Origin, container: MediaContainer) -> StreamCandidate {
        StreamCandidate(id: id, origin: origin, url: URL(string: "https://x/\(id)")!,
                        title: id, container: container)
    }

    @Test("gathers candidates from all sources")
    func test_gathers() async {
        let jelly = StubSource(candidates: [candidate("j1", origin: .jellyfin, container: .mkv)])
        let plex = StubSource(candidates: [candidate("p1", origin: .plex, container: .mp4)])
        let resolver = SourceResolver(sources: [jelly, plex])
        let result = await resolver.resolve(name: "Fight Club", year: 1999)
        #expect(result.count == 2)
        #expect(Set(result.map(\.id)) == ["j1", "p1"])
    }

    @Test("ranks local + AVPlayer-eligible (mp4) ahead of the universal engine (mkv)")
    func test_ranking() async {
        let mkv = candidate("mkv", origin: .jellyfin, container: .mkv)   // universal engine
        let mp4 = candidate("mp4", origin: .jellyfin, container: .mp4)   // AVPlayer
        let resolver = SourceResolver(sources: [StubSource(candidates: [mkv, mp4])])
        let result = await resolver.resolve(name: "x")
        #expect(result.first?.id == "mp4")   // AVPlayer-eligible first
    }

    @Test("a failing source contributes nothing, not a failure")
    func test_resilientToFailure() async {
        let good = StubSource(candidates: [candidate("g", origin: .jellyfin, container: .mp4)])
        let resolver = SourceResolver(sources: [good, FailingSource()])
        let result = await resolver.resolve(name: "x")
        #expect(result.map(\.id) == ["g"])
    }
}
