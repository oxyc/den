import Foundation
import Testing
@testable import DenKit

@Suite("Shared billboard")
struct RecommendTests {
    private let base = URL(string: "https://atlas.example/cfg")!
    private let day = ISO8601DateFormatter().date(from: "2026-09-13T12:00:00Z")!
    private func item(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)", overview: "", posterPath: "/p.jpg",
                  backdropPath: nil, voteAverage: 7.1, releaseDate: nil, genreIDs: [], originalLanguage: "en",
                  popularity: 1)
    }

    @Test("library records have the same affinity weights as Den Web")
    func test_weights() {
        #expect(BillboardTaste.weight(status: .watched, reaction: nil) == 1)
        #expect(BillboardTaste.weight(status: .watchlist, reaction: nil) == 0.6)
        #expect(BillboardTaste.weight(status: .watched, reaction: .love) == 2)
        #expect(BillboardTaste.weight(status: .watched, reaction: .dislike) == -1.5)
    }

    @Test("billboard GETs the shared UTC-day URL")
    func test_billboard() async throws {
        let answer = #"""
        {"slides":[{"type":"series","id":7,"why":{"score":0.9,"fit":0.8,"similar":0.7,"profile":0.4,
        "people":0.2,"confidence":0.9,"fresh":0.1,"arrived":0,"quality":0.6,"buzz":0.3,
        "reason":"similar"}},{"type":"person","id":1},{"type":"movie","id":9,"why":{"score":"bad"}},
        {"type":"movie","id":10}],"unjudged":[{"type":"movie","id":4}]}
        """#
        let mock = MockHTTPClient().on("/recommend/home.json", .ok(Data(answer.utf8)))
        let got = try await AddonClient(httpClient: mock, baseURL: base).billboard(.home, day: day)
        #expect(got.slides == [MediaIdentifier(7, .tv), MediaIdentifier(9, .movie), MediaIdentifier(10, .movie)])
        #expect(got.reasons[MediaIdentifier(7, .tv)]?.explanation == "Similar to what you watch")
        #expect(got.reasons[MediaIdentifier(9, .movie)] == nil)
        #expect(got.unjudged == [MediaIdentifier(4, .movie)])
        #expect(mock.lastRequest?.httpMethod == "GET")
        #expect(mock.lastRequest?.url?.absoluteString == "https://atlas.example/cfg/recommend/home.json?day=2026-09-13")
        #expect(mock.lastRequest?.httpBody == nil)
    }

    @Test("the only-new-titles billboard asks atlas's fresh pool")
    func test_freshBillboard() async throws {
        let mock = MockHTTPClient().on("/recommend/movies.json", .json(#"{"slides":[]}"#))
        _ = try await AddonClient(httpClient: mock, baseURL: base).billboard(.movies, fresh: true, day: day)
        #expect(mock.lastRequest?.url?.absoluteString
            == "https://atlas.example/cfg/recommend/movies.json?day=2026-09-13&fresh=1")
    }

    @Test("a library's billboard POSTs fresh, the surface and only the last six months of the library")
    func test_recommendBody() async throws {
        let now = day
        let daysAgo = { (days: Double) in now.addingTimeInterval(-days * 86_400) }
        let records = [
            LibraryRecord(id: MediaIdentifier(1, .movie), status: .watched, addedAt: daysAgo(10), title: "Recent",
                          at: daysAgo(10)),
            LibraryRecord(id: MediaIdentifier(2, .tv), status: .watchlist, addedAt: daysAgo(170), at: daysAgo(170)),
            LibraryRecord(id: MediaIdentifier(3, .movie), status: .watched, addedAt: daysAgo(400), at: daysAgo(400)),
        ]
        let trending = [item(9)]
        let finland = try #require(ServicePick(serviceID: 8, country: "FI"))
        let request = RecommendRequest(
            surface: .series, now: now, fresh: true, services: [finland],
            records: records, hide: .init(minYear: 2000, genres: [16], languages: ["ja"], anime: true),
            lists: [.init(items: trending, ranked: true)])
        let mock = MockHTTPClient().on("/recommend", .json(#"{"slides":[{"type":"series","id":4}]}"#))
        let answer = try await AddonClient(httpClient: mock, baseURL: base).recommend(request)
        #expect(answer.slides == [MediaIdentifier(4, .tv)])

        let sent = try #require(mock.lastRequest)
        #expect(sent.httpMethod == "POST")
        #expect(sent.url?.absoluteString == "https://atlas.example/cfg/recommend")
        let data = try #require(sent.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["surface"] as? String == "series")
        #expect(body["fresh"] as? Bool == true)
        #expect(body["now"] as? String == "2026-09-13T12:00:00Z")
        let library = try #require(body["library"] as? [[String: Any]])
        #expect(library.map { $0["id"] as? Int } == [1, 2], "the 400-day-old title is outside the window")
        #expect(library.map { $0["type"] as? String } == ["movie", "series"])
        #expect(library.first?["weight"] as? Double == 1)
        let owned = try #require(body["owned"] as? [[String: Any]])
        #expect(Set(owned.compactMap { $0["id"] as? Int }) == [1, 2, 3], "everything held is still never shown")
        let candidates = try #require(body["candidates"] as? [[String: Any]])
        #expect(candidates.first?["id"] as? Int == 9)
        #expect(candidates.first?["rank"] as? Int == 0)
        #expect((body["services"] as? [[String: Any]])?.first?["country"] as? String == "FI")
        #expect((body["hide"] as? [String: Any])?["minYear"] as? Int == 2000)
    }

    @Test("a library with nothing in the last six months is sent whole, and fresh off is left out")
    func test_recommendBodyFallsBackToWholeLibrary() throws {
        let old = day.addingTimeInterval(-400 * 86_400)
        let request = RecommendRequest(
            surface: .home, now: day, fresh: false, services: [ServicePick](),
            records: [LibraryRecord(id: MediaIdentifier(3, .movie), status: .watched, addedAt: old, at: old)],
            hide: .init(minYear: nil, genres: [], languages: [], anime: false), lists: [])
        #expect(request.library.map(\.id) == [3])
        let data = try JSONEncoder().encode(request)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["fresh"] == nil)
        #expect(body["surface"] as? String == "home")
    }

    @Test("a personal ranking replaces only the slides after the one on screen")
    func test_swapAfter() {
        let shown = [item(1), item(2), item(3), item(4)]
        let next = [item(7), item(2), item(8)]
        let swapped = BillboardTaste.swapAfter(shown, visible: MediaIdentifier(2, .movie), next: next)
        #expect(swapped.map(\.tmdbID.rawValue) == [1, 2, 7, 8], "the one on screen keeps its place, never repeated")
        #expect(BillboardTaste.swapAfter(shown, visible: nil, next: next).map(\.tmdbID.rawValue) == [7, 2, 8])
    }

    @Test("a kept personal ranking opens the billboard only while under a day old")
    func test_isFresh() {
        #expect(BillboardTaste.isFresh(day, now: day.addingTimeInterval(3600)))
        #expect(!BillboardTaste.isFresh(day, now: day.addingTimeInterval(86_400)))
        #expect(!BillboardTaste.isFresh(day, now: day.addingTimeInterval(-60)), "a ranking from the future is not kept")
    }

    @Test("an older series' new season says so")
    func test_newSeason() {
        let why = RecommendWhy(score: 1, fit: 1, profile: 0, people: 0, confidence: 1, fresh: 1,
                               arrived: 0, quality: 1, buzz: 0, reason: "new_season")
        #expect(why.explanation == "New season")
    }

    @Test("a service billboard uses atlas's service scope")
    func test_serviceScope() async throws {
        let mock = MockHTTPClient().on("/recommend/service/8.json", .json(#"{"slides":[]}"#))
        _ = try await AddonClient(httpClient: mock, baseURL: base).billboard(.home, serviceID: 8, day: day)
        #expect(mock.lastRequest?.url?.path == "/cfg/recommend/service/8.json")
    }

    @Test("billboard refuses a plain-http public address")
    func test_insecure() async {
        let mock = MockHTTPClient()
        await #expect(throws: AddonError.insecureScheme) {
            _ = try await AddonClient(httpClient: mock, baseURL: URL(string: "http://atlas.example")!).billboard(.home)
        }
        #expect(mock.requestCount == 0)
    }

    @Test("a billboard explanation stays silent on unknown codes")
    func test_explanation() {
        let why = RecommendWhy(score: 1, fit: 1, profile: 1, people: 0, confidence: 1, fresh: 0,
                               arrived: 0, quality: 1, buzz: 0, reason: "future-code")
        #expect(why.explanation == nil)
    }

    @Test("a descriptor says whether atlas answers index queries")
    func test_descriptorQueries() throws {
        let blob = #"{"url":"https://a.example/l","sha256":"abcdef0123456789","bytes":1}"#
        let json = #"{"datasetVersion":"v","taxonomyVersion":"t","embeddingModel":"m","dims":2,"count":1,"labels":\#(blob),"vectors":\#(blob),"queries":true}"#
        #expect(try JSONDecoder().decode(DatasetDescriptor.self, from: Data(json.utf8)).providesQueries)
    }
}
