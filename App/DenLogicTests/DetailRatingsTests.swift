import DenKit
import Foundation
import Testing
@testable import Den

/// M1-03 — proves the detail shows the IMDb (OMDb) rating, falling back to the TMDB vote when
/// there's none. The badge used to always show `detail.voteAverage` (TMDB).
@MainActor
@Suite("DetailModel ratings (M1-03)")
struct DetailRatingsTests {
    private let id = MediaIdentifier(1, .movie)

    @Test("IMDb rating resolves + is exposed for the badge (AC1)")
    func test_detail_showsImdbRating() async {
        let model = DetailModel(id: id, discovery: MockDiscovery(), ratings: MockRatings())
        await model.load()
        #expect(model.imdbRating == 8.8)   // MockRatings → IMDb 8.8, not the TMDB vote
    }

    @Test("no OMDb rating → nil → the badge falls back to TMDB (AC2)")
    func test_detail_ratingFallback() async {
        let model = DetailModel(id: id, discovery: MockDiscovery(), ratings: NoRatings())
        await model.load()
        #expect(model.imdbRating == nil)
    }

    @Test("Atlas authority labels enrich Detail without replacing them with normalized ages")
    func test_detail_maturityRatings() async {
        let server = MaturityServer()
        let atlas = AtlasIndex(httpClient: server, baseURL: URL(string: "https://atlas.example")!)
        let model = DetailModel(id: id, discovery: MockDiscovery(), index: { IndexAccess(atlas: atlas) })

        await model.load()

        #expect(model.maturityRatings.map(\.rating) == ["K-12", "13+"])
        let line = AppLocalization.maturityLine(model.maturityRatings, locale: Locale(identifier: "en"))
        #expect(line == "KAVI K-12 (theatrical, 101 min)  ·  MCC Québec 13+")
        #expect(!line.contains("Age 13"))
        #expect(server.asked.contains("/index/title/movie/1.json"))
    }

    private final class MaturityServer: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        var asked: [String] { lock.withLock { paths } }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await boundedData(for: request, maxBytes: .max)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            lock.withLock { paths.append(url.path) }
            let title = #"""
            {"minimumAge":13,"maturityRatings":[
              {"authority":"KAVI","authorityId":"kavi","rating":"K-12","normalizedAge":12,
               "runtimeMinutes":101,"format":"theatrical"},
              {"authority":"MCC Québec","authorityId":"mcc-quebec","rating":"13+","normalizedAge":13}
            ]}
            """#
            let found = url.path == "/index/title/movie/1.json"
            let response = HTTPURLResponse(url: url, statusCode: found ? 200 : 404, httpVersion: nil,
                                           headerFields: nil)!
            return (Data((found ? title : "{}").utf8), response)
        }

        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }
}
