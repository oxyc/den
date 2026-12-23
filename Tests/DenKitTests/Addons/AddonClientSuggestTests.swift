import Foundation
import Testing
@testable import DenKit

@Suite("AddonClient suggestions")
struct AddonClientSuggestTests {
    private let base = URL(string: "https://atlas.example")!

    @Test("the title row decodes mixed cards and advances by typed ids")
    func titlePage() async throws {
        let body = """
        {"titles":[
          {"type":"series","id":1438,"title":"The Wire","posterPath":"/wire.jpg","year":2002},
          {"type":"movie","id":339403,"title":"Baby Driver","posterPath":null,"year":2017}
        ],"mixed":[
          {"type":"series","id":1438},{"type":"short","id":9},{"type":"movie","id":339403}
        ],"total":72}
        """
        let mock = MockHTTPClient().on("/index/suggest/movie/1.json", .json(body))
        let page = try await AddonClient(httpClient: mock, baseURL: base)
            .suggestions(for: MediaIdentifier(1, .movie), skip: 20, limit: 3)

        #expect(page.titles.map(\.identifier) == [MediaIdentifier(1438, .tv), MediaIdentifier(339403, .movie)])
        #expect(page.titles.map(\.year) == [2002, 2017])
        #expect(page.nextSkip == 23, "the unknown typed id still consumes a server result")
        #expect(page.total == 72)
        let url = try #require(mock.lastRequest?.url)
        #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [
            URLQueryItem(name: "skip", value: "20"), URLQueryItem(name: "limit", value: "3"),
        ])
        #expect(mock.lastRequest?.value(forHTTPHeaderField: "Accept") == "application/json")
    }

    @Test("an empty title answer is empty, not a fallback signal")
    func emptyTitlePage() async throws {
        let mock = MockHTTPClient().on("/index/suggest/series/2.json",
                                      .json(#"{"titles":[],"mixed":[],"total":0}"#))
        let page = try await AddonClient(httpClient: mock, baseURL: base)
            .suggestions(for: MediaIdentifier(2, .tv))
        #expect(page.titles.isEmpty && page.nextSkip == 0 && page.total == 0)
    }

    @Test("Home posts library seeds and exclusions and reads the mixed pool")
    func pooled() async throws {
        let body = #"{"perSeed":[],"pooled":[],"pooledMixed":[{"type":"series","id":1438},{"type":"movie","id":3}]}"#
        let mock = MockHTTPClient().on("/index/suggest.json", .json(body))
        let client = AddonClient(httpClient: mock, baseURL: base)
        let result = try await client.pooledSuggestions(
            seeds: [MediaIdentifier(1, .movie), MediaIdentifier(2, .tv)],
            excluding: [MediaIdentifier(9, .movie)], limit: 24)

        #expect(result == [MediaIdentifier(1438, .tv), MediaIdentifier(3, .movie)])
        #expect(mock.lastRequest?.httpMethod == "POST")
        #expect(mock.lastRequest?.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(mock.lastRequest?.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let data = try #require(mock.lastRequest?.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["limit"] as? Int == 24)
        #expect(refs(json["seeds"]) == ["movie:1", "series:2"])
        #expect(refs(json["exclude"]) == ["movie:9"])
    }

    @Test("pooled requests enforce atlas's public caps before network I/O")
    func pooledCaps() async {
        let mock = MockHTTPClient()
        let client = AddonClient(httpClient: mock, baseURL: base)
        do {
            _ = try await client.pooledSuggestions(
                seeds: (0...AddonClient.maxSuggestionSeeds).map { MediaIdentifier($0, .movie) })
            Issue.record("expected the oversized seed set to be refused")
        } catch {
            #expect(mock.requestCount == 0)
        }
    }

    private func refs(_ value: Any?) -> [String] {
        (value as? [[String: Any]] ?? []).compactMap { ref in
            guard let type = ref["type"] as? String, let id = ref["id"] as? Int else { return nil }
            return "\(type):\(id)"
        }
    }
}
