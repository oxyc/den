import DenKit
import Foundation
import Testing
@testable import Den

@Suite("Shared poster metadata")
struct SharedPosterMetadataTests {
    @Test("Atlas keeps its JustWatch IMDb rating ahead of shared fallback metadata")
    func atlasRatingRemainsLocal() async {
        let http = MetadataHTTP()
        let cache = TitleMetadataCacheClient(httpClient: http, baseURL: URL(string: "https://edge.test")!)
        let item = AddonCatalogItem(moviedbID: 550, imdbID: "tt0137523", type: .movie,
                                    name: "Fight Club", posterURL: nil, year: 1999,
                                    imdbRating: 7.4, popularity: 1)
        let atlas = AddonManifest(id: "com.den.atlas", name: "Atlas", version: "1", resources: ["catalog"], types: [])
        let mapped = await AddonCatalogItem.mediaItems([item], from: atlas, metadataCache: cache)
        #expect(mapped.first?.voteAverage == 7.4)
        #expect(mapped.first?.ratingSource == .imdb)
        #expect(mapped.first?.voteCount == 100)
        #expect(mapped.first?.posterPath == "/shared.jpg")
    }

    // The companion test here asserted that a card baked from the synced POSTER SIDECAR was filled in from
    // the shared metadata cache without a TMDB detail request. There is no sidecar any more (#113 §2.1):
    // the lanes that needed one — browse rows, semantic search — get the card in atlas's own response, and
    // what still arrives as bare ids hydrates through TMDB like any other id.
    //
    // The shared-lookup behaviour it was really guarding is still guarded, by the test above: an addon
    // catalog item is filled from one `/metadata/title/query` and keeps its own rating where it has one.
    // What is gone is a code path, not a rule.
}

private actor MetadataHTTP: HTTPClient {
    private(set) var paths: [String] = []

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        paths.append(url.path)
        let observedAt = UInt64(Date().timeIntervalSince1970 * 1_000)
        let body = #"""
        {"entries":[
          {"type":"movie","id":550,"source":"tmdb","fields":{
            "rating":{"value":8.4,"observedAt":\#(observedAt)},"voteCount":{"value":100,"observedAt":\#(observedAt)},
            "posterPath":{"value":"/shared.jpg","observedAt":\#(observedAt)}}},
          {"type":"movie","id":551,"source":"tmdb","fields":{
            "rating":{"value":7.1,"observedAt":\#(observedAt)},"voteCount":{"value":50,"observedAt":\#(observedAt)},
            "posterPath":{"value":"/unused.jpg","observedAt":\#(observedAt)}}}
        ]}
        """#
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                 headerFields: ["Content-Type": "application/json"])!)
    }
}
