import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("HomeModel — load states")
struct HomeModelTests {
    private func prefs() -> UserPreferences {
        UserPreferences(defaults: UserDefaults(suiteName: "home-\(UUID().uuidString)")!)
    }

    @Test("empty discovery → .empty")
    func test_empty() async {
        let model = HomeModel(discovery: EmptyDiscovery(), preferences: prefs())
        await model.load()
        guard case .empty = model.state else { Issue.record("expected .empty, got \(model.state)"); return }
    }

    @Test("failing discovery → .failed")
    func test_failed() async {
        let model = HomeModel(discovery: FailingDiscovery(), preferences: prefs())
        await model.load()
        guard case .failed = model.state else { Issue.record("expected .failed, got \(model.state)"); return }
    }

    @Test("normal discovery → .loaded with rows")
    func test_loaded() async {
        let model = HomeModel(discovery: MockDiscovery(), preferences: prefs())
        await model.load()
        guard case .loaded(let rows) = model.state, !rows.isEmpty else { Issue.record("expected rows"); return }
    }
}

@MainActor
@Suite("DetailModel — related rows exclude self")
struct DetailModelTests {
    @Test("More Like This never lists the title itself")
    func test_relatedExcludesSelf() async {
        let id = MediaIdentifier(1, .movie)
        let model = DetailModel(id: id, discovery: MockDiscovery())
        await model.load()
        #expect(!model.relatedRows.flatMap(\.items).contains { $0.identifier == id })
    }

    /// atlas answering `/index/query` with one card — the lane a title too new for the corpus falls to.
    /// `answering` false is an atlas that knows nothing about it, which must leave the row as TMDB's.
    private final class QueryServer: HTTPClient, @unchecked Sendable {
        let answering: Bool
        init(answering: Bool) { self.answering = answering }
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await boundedData(for: request, maxBytes: .max)
        }
        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            let hits = answering
                ? #"{"type":"movie","id":502,"title":"T502","posterPath":"/p.jpg","year":2001}"#
                : ""
            let body = #"{"hits":[\#(hits)]}"#
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }

    private func access(answering: Bool) -> IndexAccess {
        IndexAccess(atlas: AtlasIndex(httpClient: QueryServer(answering: answering),
                                      baseURL: URL(string: "https://atlas.example")!))
    }

    // A title outside atlas's corpus (Greetings from the North, TMDB 347106) has no neighbours, so its row is
    // TMDB's recommendations — as on Den Web and iPhone/iPad. A synopsis search would answer (`QueryServer`
    // does), but no other client asks one, and it gave the TV a row of its own for the same title.
    @Test("a title atlas does not know is TMDB's recommendations, as on every client — not a synopsis search")
    func test_unindexedTitleIsTMDBRecommendations() async throws {
        let model = DetailModel(id: MediaIdentifier(999, .movie), discovery: MockDiscovery(),
                                index: { self.access(answering: true) })
        await model.load()
        let row = try #require(model.relatedRows.first { $0.id == "more-like-this" })
        #expect(row.items.first?.identifier == MediaIdentifier(1, .movie), "TMDB's first recommendation leads")
        #expect(!row.items.contains { $0.identifier == MediaIdentifier(502, .movie) },
                "the synopsis search's hit is not in the row")
    }

    /// The other half of the rule: a title atlas DOES know is its own neighbours, best match first.
    /// That shelf is the point of the row; TMDB drifts onto popularity, so it only ever comes after.
    @Test("a title atlas knows leads with its neighbours, without TMDB's recs")
    func test_indexedTitleLeadsWithNeighbours() async throws {
        let model = DetailModel(id: MediaIdentifier(501, .movie), discovery: MockDiscovery(),
                                serverNeighbours: { _, _ in [MediaIdentifier(502, .movie)] })
        await model.load()
        let row = try #require(model.relatedRows.first { $0.id == "more-like-this" })
        #expect(row.items.first?.identifier == MediaIdentifier(502, .movie), "atlas's neighbour leads")
        #expect(!row.items.contains { $0.identifier == MediaIdentifier(1, .movie) },
                "TMDB's recs are not in the shelf; they can only follow once atlas is exhausted")
    }

    // No dataset addon answering index queries leaves the row exactly as it was: the TMDB recs.
    @Test("no atlas leaves the TMDB recs untouched")
    func test_unindexedTitleWithoutAtlas() async throws {
        let model = DetailModel(id: MediaIdentifier(999, .movie), discovery: MockDiscovery(),
                                index: { self.access(answering: false) })
        await model.load()
        let row = try #require(model.relatedRows.first { $0.id == "more-like-this" })
        #expect(row.items.first?.identifier == MediaIdentifier(1, .movie))
    }
}
