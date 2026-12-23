import Foundation
import Testing
@testable import DenKit

@Suite("AddonClient title maturity")
struct AddonClientMaturityTests {
    private let base = URL(string: "https://atlas.example")!

    @Test("original authority labels and cut context decode from the title route")
    func titleMaturity() async throws {
        let body = Data(#"""
        {
          "minimumAge": 13,
          "eligible": false,
          "maturityRatings": [
            {"authority":"KAVI","authorityId":"kavi","rating":"K-12","normalizedAge":12,
             "assessed":"2025-03-02","runtimeMinutes":101,"format":"theatrical"},
            {"authority":"MCC Québec","authorityId":"mcc-quebec","rating":"13+","normalizedAge":13}
          ]
        }
        """#.utf8)
        let mock = MockHTTPClient().on("/index/title/movie/42.json", .ok(body))

        let answer = try await AddonClient(httpClient: mock, baseURL: base)
            .titleMaturity(MediaIdentifier(42, .movie))

        #expect(answer.minimumAge == 13)
        #expect(answer.eligible == false)
        #expect(answer.ratings == [
            AtlasMaturityRating(authority: "KAVI", authorityID: "kavi", rating: "K-12", normalizedAge: 12,
                                assessed: "2025-03-02", runtimeMinutes: 101, format: "theatrical"),
            AtlasMaturityRating(authority: "MCC Québec", authorityID: "mcc-quebec", rating: "13+",
                                normalizedAge: 13),
        ])
        #expect(mock.lastRequest?.url?.path == "/index/title/movie/42.json")
    }

    @Test("an older title response and malformed observations degrade to empty presentation")
    func tolerantResponse() async throws {
        let old = MockHTTPClient().on("/index/title/series/7.json", .json(#"{"id":7,"type":"series"}"#))
        let oldAnswer = try await AddonClient(httpClient: old, baseURL: base)
            .titleMaturity(MediaIdentifier(7, .tv))
        #expect(oldAnswer == AtlasTitleMaturity(minimumAge: nil, ratings: []))

        let malformed = MockHTTPClient().on("/index/title/movie/8.json", .json(#"""
        {"minimumAge":7,"maturityRatings":[
          {"authority":"KAVI","authorityId":"kavi","rating":"K-7","normalizedAge":7},
          {"authority":"","authorityId":"broken","rating":"12"},
          {"authority":"NFI","rating":"12"}
        ]}
        """#))
        let answer = try await AddonClient(httpClient: malformed, baseURL: base)
            .titleMaturity(MediaIdentifier(8, .movie))
        #expect(answer.ratings.map(\.rating) == ["K-7"])
    }
}
