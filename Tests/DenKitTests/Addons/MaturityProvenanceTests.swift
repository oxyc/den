import Foundation
import Testing
@testable import DenKit

@Suite("Maturity provenance")
struct MaturityProvenanceTests {
    private let base = URL(string: "https://atlas.example")!

    @Test("runtime provider observations decode with their jurisdiction and never replace the public labels")
    func runtimeObservationsDecode() async throws {
        let body = Data(#"""
        {
          "minimumAge": 21,
          "publicMinimumAge": 16,
          "maturityRatings": [
            {"authority":"KAVI","authorityId":"kavi","rating":"K-16","normalizedAge":16}
          ],
          "runtimeMaturityRatings": [
            {"authority":"IMDA","authorityId":"imda","jurisdiction":"sg","rating":"R21","normalizedAge":21,
             "warnings":["Nudity"],"sourceUrl":"https://example.invalid/x","fetchedAt":1700000000},
            {"authority":"","authorityId":"broken","jurisdiction":"sg","rating":"M18","normalizedAge":18}
          ]
        }
        """#.utf8)
        let mock = MockHTTPClient().on("/index/title/movie/42.json", .ok(body))

        let answer = try await AddonClient(httpClient: mock, baseURL: base)
            .titleMaturity(MediaIdentifier(42, .movie))

        #expect(answer.ratings.map(\.rating) == ["K-16"])
        #expect(answer.runtimeRatings == [
            AtlasMaturityRating(authority: "IMDA", authorityID: "imda", rating: "R21", normalizedAge: 21,
                                jurisdiction: "sg"),
        ])
    }

    @Test("public labels lead, runtime labels follow, an identical observation is shown once")
    func presentedOrderAndDedupe() {
        let kavi = AtlasMaturityRating(authority: "KAVI", authorityID: "kavi", rating: "K-16")
        let publicImda = AtlasMaturityRating(authority: "IMDA", authorityID: "imda", rating: "M18")
        let liveImda = AtlasMaturityRating(authority: "IMDA", authorityID: "imda", rating: "R21",
                                           jurisdiction: "SG")
        let liveKavi = AtlasMaturityRating(authority: "KAVI", authorityID: "kavi", rating: "K-16",
                                           normalizedAge: 16, jurisdiction: "FI")
        let answer = AtlasTitleMaturity(minimumAge: 21, ratings: [kavi, publicImda],
                                        runtimeRatings: [liveKavi, liveImda])

        #expect(MaturityProvenance.presented(answer) == [kavi, publicImda, liveImda])
        #expect(MaturityProvenance.presented(AtlasTitleMaturity(minimumAge: nil, ratings: [])).isEmpty)
    }

    @Test("the line names authority, label, jurisdiction and cut, and never the normalized age")
    func line() {
        let ratings = [
            AtlasMaturityRating(authority: "KAVI", authorityID: "kavi", rating: "K-12", normalizedAge: 12,
                                runtimeMinutes: 101, format: "theatrical"),
            AtlasMaturityRating(authority: "IMDA", authorityID: "imda", rating: "R21", normalizedAge: 21,
                                jurisdiction: "sg"),
        ]
        let text = MaturityProvenance.line(ratings, minutes: { "\($0) min" })
        #expect(text == "KAVI K-12 (theatrical, 101 min)  ·  IMDA R21 (SG)")
        #expect(!text.contains("Age") && !text.contains("12)") && !text.contains("normalized"))
        #expect(MaturityProvenance.line(ratings, minutes: { "\($0) 分" }).contains("101 分"))
    }

    @Test("a failed title route is typed, an old Atlas is quiet absence")
    func typedOutcome() async throws {
        let failing = MockHTTPClient().on("/index/title/movie/1.json", .status(503))
        let atlas = AtlasIndex(httpClient: failing, baseURL: base)
        await #expect(throws: Error.self) { try await atlas.maturityLookup(for: MediaIdentifier(1, .movie)) }

        let old = AtlasIndex(httpClient: MockHTTPClient().on("/index/title/movie/2.json", .status(404)),
                             baseURL: base)
        #expect(try await old.maturityLookup(for: MediaIdentifier(2, .movie)) == .unsupported)

        let ok = AtlasIndex(httpClient: MockHTTPClient().on("/index/title/movie/3.json",
                                                          .json(#"{"minimumAge":7,"maturityRatings":[]}"#)),
                            baseURL: base)
        #expect(try await ok.maturityLookup(for: MediaIdentifier(3, .movie))
            == .available(AtlasTitleMaturity(minimumAge: 7, ratings: [])))
    }
}
