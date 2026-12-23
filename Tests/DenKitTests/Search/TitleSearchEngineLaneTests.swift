import Foundation
import Testing
@testable import DenKit

/// How the shared search engine routes and fuses: atlas's reading sends a query to the facet lane or the general
/// lanes, the general lanes are fused and their titles' details land after the first paint, a repeat query is
/// answered from the session cache, and a search nobody reads any more cancels what it asked for.
@MainActor
@Suite("Title search engine lanes")
struct TitleSearchEngineLaneTests {
    private func ids(_ items: [SearchItem]) -> [Int] {
        items.compactMap { $0.mediaIdentifier?.id.rawValue }
    }

    private func all(_ stream: AsyncThrowingStream<SearchSnapshot, any Error>) async throws -> [SearchSnapshot] {
        var snapshots: [SearchSnapshot] = []
        for try await snapshot in stream { snapshots.append(snapshot) }
        return snapshots
    }

    private func engine(_ tmdb: StubTMDB) -> TitleSearchEngine {
        var engine = TitleSearchEngine(client: TMDBClient(httpClient: tmdb, apiKey: "k"))
        engine.landingCoalesce = .zero
        return engine
    }

    // MARK: - Facet lane

    @Test("a country and decade atlas reads uncontested take the facet lane, less the hits it said contradict them")
    func facetLane() async throws {
        let tmdb = StubTMDB()
        var engine = engine(tmdb)
        let reading = AtlasQueryAnswer.Reading(country: "KR", decade: 1980, leftover: "horror")
        engine.atlasQuery = { _ in AtlasQueryAnswer(cards: [], reading: reading, contradicted: [MediaIdentifier(702, .movie)]) }
        engine.facetFilter = { _ in [MediaIdentifier(701, .movie), MediaIdentifier(702, .movie), MediaIdentifier(703, .movie)] }

        let snapshots = try await all(engine.snapshots("80s korean horror"))
        #expect(snapshots.count == 1 && snapshots[0].settled, "the facet lane answers once, settled")
        #expect(ids(snapshots[0].items) == [701, 703])
        #expect(snapshots[0].items.allSatisfy { if case .media(let item) = $0 { item.posterPath != nil } else { false } },
                "the facet titles arrive hydrated")
    }

    @Test("a facet query naming a person leads with that person's titles of the facet's type")
    func facetPerson() async throws {
        let tmdb = StubTMDB()
        tmdb.multi["Brad Pitt"] = StubTMDB.person(287, "Brad Pitt")
        var engine = engine(tmdb)
        let reading = AtlasQueryAnswer.Reading(country: "US", mediaType: .movie, person: "Brad Pitt")
        engine.atlasQuery = { _ in AtlasQueryAnswer(cards: [], reading: reading) }
        engine.facetFilter = { _ in [] }

        let snapshots = try await all(engine.snapshots("american movies brad pitt"))
        #expect(ids(snapshots.last?.items ?? []) == [550], "his films, not his series")
    }

    @Test("a facet that matched nothing hands the words it left over to general search")
    func facetFallsThrough() async throws {
        let tmdb = StubTMDB()
        tmdb.multi["tilda swinton"] = StubTMDB.movie(900, "Orlando")
        var engine = engine(tmdb)
        let reading = AtlasQueryAnswer.Reading(decade: 1990, leftover: "tilda swinton")
        engine.atlasQuery = { _ in AtlasQueryAnswer(cards: [], reading: reading) }
        engine.facetFilter = { _ in [] }

        let snapshots = try await all(engine.snapshots("90s tilda swinton"))
        #expect(snapshots.last?.settled == true)
        #expect(ids(snapshots.last?.items ?? []) == [900])
        #expect(tmdb.queries.contains("tilda swinton"), "TMDB was asked for the leftover words")
    }

    @Test("a facet reading a title of that name contests goes to general search, and the facet filter is not asked")
    func contestedFacetIsGeneral() async throws {
        let tmdb = StubTMDB()
        tmdb.multi["the french connection"] = StubTMDB.movie(1051, "The French Connection")
        var engine = engine(tmdb)
        let reading = AtlasQueryAnswer.Reading(country: "FR", contested: true)
        let facetAsks = Counter()
        engine.atlasQuery = { _ in AtlasQueryAnswer(cards: [], reading: reading) }
        engine.facetFilter = { _ in facetAsks.increment(); return [] }

        let snapshots = try await all(engine.snapshots("the french connection"))
        #expect(ids(snapshots.last?.items ?? []) == [1051])
        #expect(facetAsks.value == 0)
    }

    // MARK: - General lanes

    @Test("atlas's cards show by name first, land their posters, and settle")
    func atlasCardsLandTheirDetails() async throws {
        let tmdb = StubTMDB()
        tmdb.hold([9001, 9002, 9003])
        var engine = engine(tmdb)
        engine.atlasQuery = { _ in
            AtlasQueryAnswer(cards: [StubTMDB.card(9001, "Zeta Prime"), StubTMDB.card(9003, "Zeta Dreads"),
                                     StubTMDB.card(9002, "Zeta Prime Returns")], reading: nil)
        }
        var snapshots = engine.snapshots("zeta").makeAsyncIterator()

        var shown = try #require(try await snapshots.next())
        while shown.items.count < 3, let next = try await snapshots.next() { shown = next }
        #expect(!shown.settled)
        #expect(ids(shown.items) == [9001, 9003, 9002], "atlas's order, before any details land")
        #expect(shown.items.allSatisfy { if case .media(let item) = $0 { item.posterPath == nil } else { false } })

        tmdb.release()
        var last = shown
        while let next = try await snapshots.next() { last = next }
        #expect(last.settled)
        #expect(ids(last.items) == [9001, 9003, 9002])
        #expect(last.items.allSatisfy { if case .media(let item) = $0 { item.posterPath != nil } else { false } })
        #expect(tmdb.detailAppends.count == 3)
        #expect(tmdb.detailAppends.allSatisfy { $0 == nil },
                "a card is the plain detail request, with no certifications or watch providers appended")
    }

    @Test("a title typed by name leads, with the titles like it spliced right after it")
    func exactTitleAnchorsSimilar() async throws {
        let tmdb = StubTMDB()
        tmdb.multi["zeta prime"] = StubTMDB.movie(9003, "Zeta Dreads") + "," + StubTMDB.movie(9001, "Zeta Prime")
        var engine = engine(tmdb)
        engine.similarTitles = { _ in [MediaIdentifier(9100, .movie)] }

        let snapshots = try await all(engine.snapshots("zeta prime"))
        #expect(snapshots.last?.settled == true)
        #expect(Array(ids(snapshots.last?.items ?? []).prefix(2)) == [9001, 9100])
    }

    @Test("addon catalogs and the semantic lane add their titles after TMDB's")
    func addonAndSemanticTail() async throws {
        let tmdb = StubTMDB()
        tmdb.multi["heist"] = StubTMDB.movie(500, "Heist Night")
        var engine = engine(tmdb)
        engine.addonSearch = { _ in [StubTMDB.card(600, "Addon Heist")] }
        engine.semanticSearch = { _ in [MediaIdentifier(800, .movie)] }

        let snapshots = try await all(engine.snapshots("heist"))
        #expect(ids(snapshots.last?.items ?? []) == [500, 600, 800])
    }

    @Test("a slow atlas does not hold the first paint: its late reading routes nothing, its cards join the tail",
          .timeLimit(.minutes(1)))
    func slowAtlasDoesNotHoldFirstPaint() async throws {
        let tmdb = StubTMDB()
        tmdb.multi["korean heist"] = StubTMDB.movie(500, "Seoul Night Raid")
        var engine = engine(tmdb)
        engine.atlasRoutingWait = .milliseconds(50)
        let (answers, answering) = AsyncStream<AtlasQueryAnswer>.makeStream()
        engine.atlasQuery = { _ in
            for await answer in answers { return answer }
            return nil
        }
        let facetAsks = Counter()
        engine.facetFilter = { _ in facetAsks.increment(); return [MediaIdentifier(701, .movie)] }
        var snapshots = engine.snapshots("korean heist").makeAsyncIterator()

        // atlas has not answered at all: the TMDB lane paints on its own.
        let first = try #require(try await snapshots.next())
        #expect(!first.settled)
        #expect(ids(first.items) == [500])

        answering.yield(AtlasQueryAnswer(cards: [StubTMDB.card(800, "Semantic Heist")], reading: .init(country: "KR")))
        answering.finish()
        var last = first
        while let next = try await snapshots.next() { last = next }
        #expect(last.settled)
        #expect(ids(last.items) == [500, 800])
        #expect(facetAsks.value == 0, "a reading past the wait no longer routes the search")
    }

    @Test("with TMDB down the other lanes still answer, and a search with nothing at all fails")
    func tmdbDown() async throws {
        let tmdb = StubTMDB()
        tmdb.multiFails = true
        var engine = engine(tmdb)
        engine.semanticSearch = { _ in [MediaIdentifier(800, .movie)] }
        let snapshots = try await all(engine.snapshots("heist"))
        #expect(ids(snapshots.last?.items ?? []) == [800])
        #expect(snapshots.last?.settled == true)

        let empty = self.engine(tmdb)
        await #expect(throws: (any Error).self) { _ = try await all(empty.snapshots("heist")) }
    }

    // MARK: - Session cache and cancellation

    @Test("a repeat query is answered settled from the session cache, asking nothing")
    func repeatQueryFromCache() async throws {
        let tmdb = StubTMDB()
        tmdb.multi["heist"] = StubTMDB.movie(500, "Heist Night")
        let engine = engine(tmdb)
        _ = try await all(engine.snapshots("heist"))
        let asked = tmdb.requests

        let again = try await all(engine.snapshots("heist"))
        #expect(again.count == 1 && again[0].settled)
        #expect(ids(again[0].items) == [500])
        #expect(tmdb.requests == asked)
    }

    @Test("ending a search nobody reads cancels the detail requests it was waiting on")
    func endingCancelsDetails() async throws {
        let tmdb = StubTMDB()
        tmdb.hold([9001, 9002, 9003])
        var engine = engine(tmdb)
        engine.atlasQuery = { _ in
            AtlasQueryAnswer(cards: [StubTMDB.card(9001, "Zeta Prime"), StubTMDB.card(9003, "Zeta Dreads"),
                                     StubTMDB.card(9002, "Zeta Prime Returns")], reading: nil)
        }
        let snapshots = engine.snapshots("zeta")
        let reader = Task {
            for try await _ in snapshots {}
        }
        await tmdb.untilHeld(3)
        reader.cancel()
        await tmdb.untilCancelled(3)
        #expect(tmdb.detailsAnswered == 0)
        _ = await reader.result
    }

    // MARK: - Restricted profiles

    @Test("a restricted search is atlas's title matches then its semantic or facet hits, and never asks TMDB search")
    func eligibleStream() async throws {
        let tmdb = StubTMDB()
        var engine = engine(tmdb)
        engine.atlasTitleSearch = { _ in [MediaIdentifier(501, .movie)] }
        engine.atlasQuery = { query in
            query.contains("korean")
                ? AtlasQueryAnswer(cards: [], reading: .init(country: "KR"))
                : AtlasQueryAnswer(cards: [StubTMDB.card(502, "Semantic")], reading: nil)
        }
        engine.facetFilter = { _ in [MediaIdentifier(503, .movie), MediaIdentifier(501, .movie)] }

        var general: [SearchItem] = []
        for try await batch in engine.eligibleStream("quiet thriller") { general = batch }
        #expect(ids(general) == [501, 502])

        var facet: [SearchItem] = []
        for try await batch in engine.eligibleStream("korean thriller") { facet = batch }
        #expect(ids(facet) == [501, 503], "deduplicated, title matches first")

        var short: [SearchItem] = []
        for try await batch in engine.eligibleStream("a") { short = batch }
        #expect(short.isEmpty)
        #expect(tmdb.queries.isEmpty, "TMDB's search carries no maturity evidence")
    }

    @Test("restricted search distinguishes empty, outage, missing Atlas, and cancellation without TMDB fallback")
    func eligibleFailureContract() async throws {
        let tmdb = StubTMDB()
        var empty = engine(tmdb)
        empty.atlasTitleSearch = { _ in [] }
        empty.atlasQuery = { _ in AtlasQueryAnswer(cards: [], reading: nil) }
        empty.facetFilter = { _ in [] }
        var emptyBatches = 0
        for try await batch in empty.eligibleStream("quiet") {
            emptyBatches += 1
            #expect(batch.isEmpty)
        }
        #expect(emptyBatches == 1, "an authoritative empty answer is still a completed answer")

        var failed = empty
        failed.atlasTitleSearch = { _ in throw AtlasPresentationError.unavailable }
        await #expect(throws: AtlasPresentationError.unavailable) {
            for try await _ in failed.eligibleStream("quiet") {}
        }

        await #expect(throws: AtlasPresentationError.unavailable) {
            for try await _ in self.engine(tmdb).eligibleStream("quiet") {}
        }

        var cancelled = empty
        cancelled.atlasQuery = { _ in throw CancellationError() }
        var cancellationPublished = false
        for try await _ in cancelled.eligibleStream("quiet") { cancellationPublished = true }
        #expect(!cancellationPublished, "navigation/profile cancellation is silent, not an empty page or failure")
        #expect(tmdb.queries.isEmpty, "no restricted failure may expose TMDB search")
    }

}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

/// TMDB answering multi-search from a table, a person's credits from the fixture, and each title's details — which
/// it can hold until `release()`, counting the ones cancelled while held.
private final class StubTMDB: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    var multi: [String: String] = [:]
    var multiFails = false
    private var held: Set<Int> = []
    private var waiting: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var watchers: [(predicate: () -> Bool, continuation: CheckedContinuation<Void, Never>)] = []
    private var asked: [String] = []
    private var appends: [String?] = []
    private var count = 0
    private var answered = 0
    private var cancelled = 0

    var queries: [String] { lock.withLock { asked } }
    var requests: Int { lock.withLock { count } }
    var detailsAnswered: Int { lock.withLock { answered } }
    /// Each title detail request's `append_to_response`, nil where it appended nothing.
    var detailAppends: [String?] { lock.withLock { appends } }

    static func movie(_ id: Int, _ title: String) -> String {
        #"{"media_type":"movie","id":\#(id),"title":"\#(title)","poster_path":"/\#(id).jpg","genre_ids":[18],"release_date":"2001-01-01"}"#
    }

    static func person(_ id: Int, _ name: String) -> String {
        #"{"media_type":"person","id":\#(id),"name":"\#(name)","known_for_department":"Acting"}"#
    }

    static func card(_ id: Int, _ title: String) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: title, overview: "", posterPath: nil,
                  backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    func hold(_ ids: Set<Int>) { lock.withLock { held = ids } }

    func release() {
        let resumed = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
            held = []
            defer { waiting = [:] }
            return Array(waiting.values)
        }
        resumed.forEach { $0.resume() }
    }

    func untilHeld(_ n: Int) async { await until { self.waiting.count >= n } }
    func untilCancelled(_ n: Int) async { await until { self.cancelled >= n } }

    /// Returns once `predicate`, read under the lock, holds.
    private func until(_ predicate: @escaping () -> Bool) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if predicate() { lock.unlock(); continuation.resume(); return }
            watchers.append((predicate, continuation))
            lock.unlock()
        }
    }

    /// Change state under the lock, then wake every watcher whose condition now holds.
    private func change(_ update: () -> Void) {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            update()
            let met = watchers.filter { $0.predicate() }
            watchers.removeAll { $0.predicate() }
            return met.map(\.continuation)
        }
        ready.forEach { $0.resume() }
    }

    private func wait(for id: Int) async throws {
        let key = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                var resumeNow = false
                change {
                    if held.contains(id) { waiting[key] = continuation } else { resumeNow = true }
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            var continuation: CheckedContinuation<Void, any Error>?
            change {
                continuation = waiting.removeValue(forKey: key)
                if continuation != nil { cancelled += 1 }
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        lock.withLock { count += 1 }
        let ok = { (json: String) in
            (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        if url.path.contains("/search/multi") {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "query" }?.value ?? ""
            lock.withLock { asked.append(query) }
            if multiFails {
                return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!)
            }
            let results = lock.withLock { multi[query] } ?? ""
            return ok(#"{"page":1,"total_pages":1,"results":[\#(results)]}"#)
        }
        if url.path.hasSuffix("/combined_credits") {
            return (try Fixtures.data("tmdb/person_287_combined_credits.json"),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        if let id = Int(url.lastPathComponent) {
            let append = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "append_to_response" }?.value
            lock.withLock { appends.append(append) }
            try await wait(for: id)
            lock.withLock { answered += 1 }
            return ok(#"{"id":\#(id),"title":"Detail \#(id)","overview":"o","vote_average":7,"genres":[],"#
                      + #""poster_path":"/\#(id).jpg","release_date":"2001-01-01"}"#)
        }
        return ok("{}")
    }

    func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request)
    }

    func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
}
