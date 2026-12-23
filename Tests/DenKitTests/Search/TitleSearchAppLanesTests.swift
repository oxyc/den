import Foundation
import Testing
@testable import DenKit

/// `TitleSearchEngine.lanes` is the one way both Apple apps wire search, so a lane can't be missing on one of them.
@Suite("Search lanes as both apps wire them")
struct TitleSearchAppLanesTests {
    private let atlasBase = URL(string: "https://atlas.example/cfg")!

    private func searchable(_ id: String) -> Data {
        Data("""
        {"id":"\(id)","name":"\(id)","version":"1.0","resources":["catalog"],"types":["movie"],
         "catalogs":[{"type":"movie","id":"top","name":"Top","extra":[{"name":"search"}]}]}
        """.utf8)
    }

    private func metas(_ ids: [Int]) -> Data {
        let rows = ids.map { #"{"id":"m\#($0)","moviedb_id":\#($0),"type":"movie","name":"Title \#($0)","poster":"https://x/\#($0).jpg"}"# }
        return Data(#"{"metas":[\#(rows.joined(separator: ","))]}"#.utf8)
    }

    @Test("the similar-titles lane asks atlas for Den Web's tail depth")
    func similarDepth() async throws {
        let mock = MockHTTPClient().on("/index/similar/movie/550.json", .ok(Data(#"{"ids":[1,2],"total":2}"#.utf8)))
        let index = AtlasIndex(httpClient: mock, baseURL: atlasBase)
        let engine = TitleSearchEngine.lanes(
            client: TMDBClient(httpClient: mock, apiKey: "k"), atlas: { index }, catalogSearch: nil)
        let similar = try #require(engine.similarTitles)
        let ids = await similar(MediaIdentifier(550, .movie))
        #expect(ids.map(\.id.rawValue) == [1, 2])
        let url = try #require(mock.requestedURLs.last)
        #expect(url.contains("limit=\(TitleSearchEngine.similarTitlesDepth)"))
        #expect(TitleSearchEngine.similarTitlesDepth == 12)
    }

    @Test("without a dataset add-on the atlas lanes stand aside: empty, or unavailable")
    func noAtlas() async throws {
        let engine = TitleSearchEngine.lanes(
            client: TMDBClient(httpClient: MockHTTPClient(), apiKey: "k"), atlas: { nil }, catalogSearch: nil)
        let semantic = try #require(engine.semanticSearch)
        let similar = try #require(engine.similarTitles)
        #expect(await semantic("heist").isEmpty)
        #expect(await similar(MediaIdentifier(550, .movie)).isEmpty)
        await #expect(throws: AtlasPresentationError.unavailable) {
            _ = try await engine.facetFilter?("spanish series")
        }
    }

    @Test("catalog add-on search asks every searchable catalog and drops duplicates in add-on order")
    func catalogSearch() async throws {
        let mock = MockHTTPClient()
            .on("https://one.example/cfg/manifest.json", .ok(searchable("one")))
            .on("https://two.example/cfg/manifest.json", .ok(searchable("two")))
            .on("https://plain.example/cfg/manifest.json", .ok(Data("""
            {"id":"plain","name":"plain","version":"1.0","resources":["catalog"],"types":["movie"],
             "catalogs":[{"type":"movie","id":"top","name":"Top"}]}
            """.utf8)))
            .on("one.example/cfg/catalog/movie/top/search=heist.json", .ok(metas([1, 2])))
            .on("two.example/cfg/catalog/movie/top/search=heist.json", .ok(metas([2, 3])))
        let manifests = ["one", "two", "plain"].map { URL(string: "https://\($0).example/cfg/manifest.json")! }
        let found = await CatalogAddonSearch.search(
            "heist", manifests: manifests, registry: AddonRegistry(http: mock),
            clients: AddonClientFactory(http: mock), metadataCache: nil)
        #expect(found.map(\.identifier.id.rawValue) == [1, 2, 3])
        #expect(!mock.requestedURLs.contains { $0.contains("plain.example/cfg/catalog") },
                "a catalog without search is never asked")
    }
}
