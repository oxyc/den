import DenKit
import Foundation
import Testing
@testable import Den

/// M4-06 — proves Home renders the "You Might Also Like" row from library seeds (it was absent
/// despite the reco logic existing), and is gracefully absent with no seeds.
@MainActor
@Suite("HomeModel reco (M4-06)")
struct HomeRecoTests {
    private final class AtlasServer: HTTPClient, @unchecked Sendable {
        let response: MockResponse
        enum MockResponse { case body(String), unavailable, cancelled }
        init(_ response: MockResponse) { self.response = response }
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let status: Int
            let body: String
            switch response {
            case .body(let value): (status, body) = (200, value)
            case .unavailable: (status, body) = (503, "{}")
            case .cancelled: throw CancellationError()
            }
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status,
                                                      httpVersion: nil, headerFields: nil)!)
        }
    }
    private struct FailIfCalledRecoProvider: RecoProvider {
        var tier: RecoTier { .tmdb }
        func isAvailable() async -> Bool { true }
        func recommendations(for seed: MediaIdentifier, excluding: Set<MediaIdentifier>,
                             limit: Int) async throws -> [MediaItem] {
            Issue.record("a cancelled atlas request must not start the fallback")
            return []
        }
    }
    private func seededLibrary() -> LibraryModel {
        let t = Date(timeIntervalSince1970: 1000)
        let record = LibraryRecord(id: MediaIdentifier(1, .movie), status: .watchlist,
                                   addedAt: t, title: "Seed", posterPath: "/p.jpg", at: t)
        return LibraryModel(store: InMemoryLibraryStore([record]))
    }
    private func rows(_ model: HomeModel) -> [MediaRow] {
        if case .loaded(let rows) = model.state { return rows } else { return [] }
    }

    private func atlas(_ response: AtlasServer.MockResponse) -> AtlasIndex {
        AtlasIndex(httpClient: AtlasServer(response), baseURL: URL(string: "https://atlas.example")!)
    }

    @Test("Home uses atlas's pooled fan picks for library seeds")
    func test_home_atlasRow() async {
        let pooled = #"{"perSeed":[],"pooled":[],"pooledMixed":[{"type":"movie","id":2}]}"#
        let model = HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(),
                              library: seededLibrary(), reco: RecoPipeline([MockRecoProvider()]),
                              index: { IndexAccess(atlas: atlas(.body(pooled))) })
        await model.load()
        let ymal = rows(model).first { $0.id == "you-might-also-like" }
        #expect(ymal?.items.map(\.identifier) == [MediaIdentifier(2, .movie)])
    }

    @Test("an empty atlas answer hides the row instead of falling back")
    func test_home_atlasEmpty() async {
        let model = HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(),
                              library: seededLibrary(), reco: RecoPipeline([MockRecoProvider()]),
                              index: { IndexAccess(atlas: atlas(.body(
                                #"{"perSeed":[],"pooled":[],"pooledMixed":[]}"#))) })
        await model.load()
        #expect(!rows(model).contains { $0.id == "you-might-also-like" })
    }

    @Test("an unreachable atlas keeps the RecoPipeline fallback")
    func test_home_atlasFallback() async {
        let model = HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(),
                              library: seededLibrary(), reco: RecoPipeline([MockRecoProvider()]),
                              index: { IndexAccess(atlas: atlas(.unavailable)) })
        await model.load()
        let ymal = rows(model).first { $0.id == "you-might-also-like" }
        #expect(ymal?.items.isEmpty == false)
        #expect(ymal?.items.allSatisfy { $0.identifier.id.rawValue >= 7000 } == true)
    }

    @Test("a cancelled atlas request does not start the fallback")
    func test_home_atlasCancellation() async {
        let result = await HomePersonalRows.youMightAlsoLike(
            library: [MediaIdentifier(1, .movie)], atlas: atlas(.cancelled), hydrate: { _ in [] },
            fallback: RecoPipeline([FailIfCalledRecoProvider()]))
        #expect(result.isEmpty)
    }

    @Test("no library seeds → no reco row, but the main rows still load (AC2)")
    func test_home_recoRowAbsentGracefully() async {
        let model = HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(),
                              library: LibraryModel(store: InMemoryLibraryStore()),
                              reco: RecoPipeline([MockRecoProvider()]))
        await model.load()
        #expect(!rows(model).contains { $0.id == "you-might-also-like" })
        #expect(!rows(model).isEmpty)
    }

    @Test("Visitor local activity never becomes an atlas or reco seed")
    func visitorUsesGenericDiscovery() async {
        let pooled = #"{"perSeed":[],"pooled":[],"pooledMixed":[{"type":"movie","id":2}]}"#
        let model = HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(),
                              library: seededLibrary(), reco: RecoPipeline([MockRecoProvider()]),
                              index: { IndexAccess(atlas: atlas(.body(pooled))) },
                              personalizationRecords: { [] })

        await model.load()

        #expect(!rows(model).contains { $0.id == "you-might-also-like" || $0.id.hasPrefix("byw-")
            || $0.id.hasPrefix("wl-") || $0.id.hasPrefix("person-") })
    }
}
