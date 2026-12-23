import DenKit
import Foundation
import Testing
@testable import Den

/// The title→studio boundary itself: the first attempt can fail, and the recovery can ignore task cancellation
/// until the test releases it. That reproduces the late-answer shape the view task must fence.
private final class TitleStudioRecoveryServer: HTTPClient, @unchecked Sendable {
    enum FinalAnswer: Equatable { case studios, empty, failure }
    private let lock = NSLock()
    private let failFirst: Bool
    private let holdRecovery: Bool
    private let holdInitial: Bool
    private let finalAnswer: FinalAnswer
    private let failFirstFilter: Bool
    private var studioCount = 0
    private var filterCount = 0
    private var recoveryGate: CheckedContinuation<Void, Never>?

    init(failFirst: Bool = true, holdRecovery: Bool = true, holdInitial: Bool = false,
         finalAnswer: FinalAnswer = .studios, failFirstFilter: Bool = false) {
        self.failFirst = failFirst
        self.holdRecovery = holdRecovery
        self.holdInitial = holdInitial
        self.finalAnswer = finalAnswer
        self.failFirstFilter = failFirstFilter
    }

    var studioRequests: Int { lock.withLock { studioCount } }
    var filterRequests: Int { lock.withLock { filterCount } }
    var recoveryIsHeld: Bool { lock.withLock { recoveryGate != nil } }

    func releaseRecovery() {
        lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { recoveryGate = nil }
            return recoveryGate
        }?.resume()
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await boundedData(for: request, maxBytes: .max)
    }

    func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        if url.path == "/index/filter/all/titles.json" {
            let attempt = lock.withLock { filterCount += 1; return filterCount }
            if failFirstFilter, attempt == 1 { return response(url, status: 503, body: "{}") }
            return response(
                url, status: 200,
                body: #"{"titles":[{"type":"movie","id":1,"title":"Seed","posterPath":"/1.jpg"},"#
                    + #"{"type":"movie","id":2,"title":"Neighbour","posterPath":"/2.jpg"}],"#
                    + #""total":2,"order":"mock","ignored":[]}"#
            )
        }
        guard url.path == "/index/studios/movie/1.json" else {
            return response(url, status: 404, body: "{}")
        }
        let attempt = lock.withLock { studioCount += 1; return studioCount }
        if failFirst, attempt == 1 { return response(url, status: 503, body: "{}") }
        if (holdInitial && attempt == 1) || (holdRecovery && attempt == 2) {
            // Deliberately no cancellation handler: release can return a stale success after its task retired.
            await withCheckedContinuation { continuation in
                lock.withLock { recoveryGate = continuation }
            }
        }
        switch finalAnswer {
        case .studios:
            return response(url, status: 200,
                            body: #"{"studios":[{"id":"Q182950","name":"Studio Ghibli"}]}"#)
        case .empty:
            return response(url, status: 200, body: #"{"studios":[]}"#)
        case .failure:
            return response(url, status: 503, body: "{}")
        }
    }

    private func response(_ url: URL, status: Int, body: String) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

/// A title's iconic studios: atlas names them for the header, and the first one's titles become
/// "More from <studio>" below More Like This — without the title itself, and without the franchise, which has a
/// row of its own. An atlas that doesn't know the routes changes nothing on the page.
@MainActor
@Suite("Detail iconic studios")
struct DetailStudioTests {
    private final class AtlasBox: @unchecked Sendable {
        var value: AtlasIndex?
        init(_ value: AtlasIndex?) { self.value = value }
    }
    /// atlas with Studio Ghibli's routes: the title's studio, and one page of the studio's films and series.
    /// Every other route 404s, as an atlas from before the studio routes answers them.
    private final class StudioServer: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [String] = []
        var asked: [String] { lock.withLock { urls } }
        let knowsStudios: Bool
        let knowsFranchise: Bool
        init(knowsStudios: Bool = true, knowsFranchise: Bool = false) {
            self.knowsStudios = knowsStudios
            self.knowsFranchise = knowsFranchise
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await boundedData(for: request, maxBytes: .max)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            lock.withLock { urls.append(url.absoluteString) }
            let card = { (type: String, id: Int, poster: String) in
                #"{"type":"\#(type)","id":\#(id),"title":"T\#(id)","posterPath":\#(poster)}"#
            }
            var body: String?
            if knowsStudios, url.path == "/index/studios/movie/1.json" {
                body = #"{"studios":[{"id":"Q182950","name":"Studio Ghibli"}]}"#
            } else if knowsFranchise, url.path == "/index/franchise/movie/1.json" {
                body = #"{"franchise":{"id":"fixture:alpha","name":"Alpha franchise"},"members":["#
                    + card("movie", 1, #""/1.jpg""#) + "," + card("series", 7, "null")
                    + #"],"total":2}"#
            } else if knowsStudios, url.path == "/index/filter/all/titles.json" {
                // The title itself, a film and a series of the studio's, a franchise sibling, and a card the
                // published store sent without artwork. The second page is the end.
                let page = url.query?.contains("skip=") == true ? [] : [
                    card("movie", 1, #""/1.jpg""#), card("movie", 2, #""/2.jpg""#), card("series", 7, #""/7.jpg""#),
                    card("movie", 3, #""/3.jpg""#), card("movie", 4, "null"),
                ]
                body = #"{"titles":[\#(page.joined(separator: ","))],"total":5,"order":"o","ignored":[]}"#
            }
            let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil,
                                           headerFields: nil)!
            return (Data((body ?? "{}").utf8), response)
        }

        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }

    /// The detail shelf's studio endpoint with a controlled page-two outage and duplicate-bearing recovery.
    private final class RecoveringStudioServer: HTTPClient, @unchecked Sendable {
        enum Reply { case page([Int]), status(Int) }
        private let lock = NSLock()
        private var replies: [Reply] = [.page([1, 2]), .status(503), .page([2, 4])]
        private var urls: [String] = []
        var asked: [String] { lock.withLock { urls } }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await boundedData(for: request, maxBytes: .max)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            let reply: Reply? = lock.withLock {
                urls.append(url.absoluteString)
                guard url.path == "/index/filter/all/titles.json" else { return nil }
                return replies.isEmpty ? .page([]) : replies.removeFirst()
            }
            let status: Int
            let body: String
            if url.path == "/index/studios/movie/1.json" {
                status = 200
                body = #"{"studios":[{"id":"Q182950","name":"Studio Ghibli"}]}"#
            } else if let reply {
                switch reply {
                case .status(let value):
                    status = value
                    body = "{}"
                case .page(let ids):
                    status = 200
                    let cards = ids.map {
                        #"{"type":"movie","id":\#($0),"title":"T\#($0)","posterPath":"/\#($0).jpg"}"#
                    }
                    body = #"{"titles":[\#(cards.joined(separator: ","))],"total":3,"order":"stable","ignored":[]}"#
                }
            } else {
                status = 404
                body = "{}"
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    @Test("atlas's mixed curated franchise replaces the narrower TMDB collection")
    func atlasFranchiseFirst() async throws {
        let server = StudioServer(knowsFranchise: true)
        let model = model(server)
        await model.load()

        let row = try #require(model.relatedRows.first { $0.id == "franchise-fixture:alpha" })
        #expect(row.title == "Alpha franchise")
        #expect(row.items.map(\.identifier) == [MediaIdentifier(7, .tv)])
        #expect(row.items[0].posterPath != nil, "atlas cards without art are hydrated")
        #expect(!model.relatedRows.contains { $0.id == "collection-99" },
                "TMDB is fallback only when atlas has no curated primary")
        #expect(server.asked.contains("https://atlas.example/index/franchise/movie/1.json"))
    }

    /// Film 1 belongs to collection 99, whose other member is film 3; every id hydrates to a poster.
    private struct FranchiseDiscovery: Discovery {
        func mediaItem(for id: MediaIdentifier) async -> MediaItem? {
            MediaItem(identifier: id, title: "Hydrated \(id.id.rawValue)", overview: "", posterPath: "/h.jpg",
                      backdropPath: nil, voteAverage: 7, releaseDate: nil)
        }
        func collection(id: Int) async throws -> (name: String, items: [MediaItem]) {
            ("Collection", [MediaIdentifier(1, .movie), MediaIdentifier(3, .movie)].map {
                MediaItem(identifier: $0, title: "C\($0.id.rawValue)", overview: "", posterPath: "/c.jpg",
                          backdropPath: nil, voteAverage: 7, releaseDate: nil)
            })
        }
        func homeRows() async throws -> [MediaRow] { [] }
        func homeRecipeRows() async -> [MediaRow] { [] }
        func movies(_ c: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func series(_ c: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { [] }
        func discover(_ q: DiscoverQuery, page: Int) async throws -> [MediaItem] { [] }
        func recommendations(_ i: MediaIdentifier, page: Int) async throws -> [MediaItem] { [] }
        func search(_ q: String) async throws -> [SearchItem] { [] }
        func detail(_ id: MediaIdentifier) async throws -> DetailBundle {
            let detail = MediaDetail(identifier: id, title: "Spirited Away", overview: "", tagline: nil,
                                     posterPath: "/p.jpg", backdropPath: nil, voteAverage: 8.5, releaseDate: nil,
                                     genres: [], runtime: 125, status: nil, homepage: nil, seasons: [],
                                     collectionID: 99)
            return DetailBundle(detail: detail, credits: try await MockDiscovery().detail(id).credits,
                                related: [], imdb: nil, trailerKey: nil)
        }
        func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
            throw URLError(.fileDoesNotExist)
        }
        func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { [] }
    }

    private func model(_ server: (any HTTPClient)?) -> DetailModel {
        let discovery = FranchiseDiscovery()
        let atlas = server.map { atlas($0, discovery: discovery) }
        return DetailModel(id: MediaIdentifier(1, .movie), discovery: discovery,
                           index: { IndexAccess(atlas: atlas) },
                           serverNeighbours: { _, _ in [MediaIdentifier(5, .movie), MediaIdentifier(6, .movie)] })
    }

    private func atlas(_ server: any HTTPClient, discovery: FranchiseDiscovery = FranchiseDiscovery()) -> AtlasIndex {
        AtlasIndex(httpClient: server, baseURL: URL(string: "https://atlas.example")!,
                   artwork: { await discovery.withArtwork($0) })
    }

    private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<200 where !condition() { await Task.yield() }
        if !condition() { Issue.record("condition did not settle", sourceLocation: sourceLocation) }
    }

    @Test("the header gets atlas's studio, and More from it follows More Like This without the title or its franchise")
    func studioRow() async throws {
        let server = StudioServer()
        let model = model(server)
        await model.load()

        #expect(model.studios == [AtlasStudio(id: "Q182950", name: "Studio Ghibli")])
        let rows = model.relatedRows.map(\.id)
        let studio = try #require(model.relatedRows.first { $0.id == DetailModel.studioRowID })
        #expect(studio.title == "More from Studio Ghibli")
        #expect(studio.items.map(\.identifier) == [MediaIdentifier(2, .movie), MediaIdentifier(7, .tv),
                                                   MediaIdentifier(4, .movie)])
        // The card atlas sent without a poster is hydrated: discovery hides a title that has none.
        #expect(studio.items.allSatisfy { $0.posterPath != nil })
        // Below More Like This and the franchise, whichever of those two landed first.
        let at = try #require(rows.firstIndex(of: DetailModel.studioRowID))
        #expect(rows.firstIndex(of: "more-like-this").map { $0 < at } == true, "\(rows)")
        #expect(rows.firstIndex(of: "collection-99").map { $0 < at } == true, "\(rows)")
        #expect(server.asked.contains("https://atlas.example/index/filter/all/titles.json?sel=studio:Q182950"))

        // Scrolled to its end, the row asks for the next page and stops there.
        #expect(try await model.nextStudioPage(admit: { $0 }).isEmpty)
    }

    @Test("a failed studio continuation retries the same page and deduplicates its recovery")
    func studioContinuationRecovery() async throws {
        let server = RecoveringStudioServer()
        let model = model(server)
        await model.load()
        let initial = try #require(model.relatedRows.first { $0.id == DetailModel.studioRowID })
        #expect(initial.items.map(\.identifier) == [MediaIdentifier(2, .movie)])

        do {
            _ = try await model.nextStudioPage(admit: { $0 })
            Issue.record("the controlled studio continuation unexpectedly succeeded")
        } catch {
            // PosterRow receives this error and retains page two as its Retry target.
        }

        let recovered = try await model.nextStudioPage(admit: { $0 })
        #expect(recovered.map(\.identifier) == [MediaIdentifier(4, .movie)],
                "the retry omits the title already shown on page one")
        let filterRequests = server.asked.filter { $0.contains("/index/filter/all/titles.json") }
        #expect(filterRequests.map { $0.contains("skip=24") ? 24 : 0 } == [0, 24, 24],
                "the failed page does not advance the studio cursor")
    }

    @Test("an atlas without the studio routes, or no atlas, leaves the page as it was")
    func noStudioRoutes() async {
        let old = model(StudioServer(knowsStudios: false))
        await old.load()
        #expect(old.studios.isEmpty)
        #expect(!old.relatedRows.contains { $0.id == DetailModel.studioRowID })

        let none = model(nil)
        await none.load()
        #expect(none.studios.isEmpty)
        #expect(!none.relatedRows.contains { $0.id == DetailModel.studioRowID })
    }

    @Test("unsupported, authoritative empty and transient failure remain distinct at the real Atlas boundary")
    func studioLookupOutcomes() async throws {
        let unsupported = atlas(StudioServer(knowsStudios: false))
        #expect(try await unsupported.studioLookup(for: MediaIdentifier(1, .movie)) == .unsupported)

        let emptyServer = TitleStudioRecoveryServer(failFirst: false, holdRecovery: false, finalAnswer: .empty)
        let empty = atlas(emptyServer)
        #expect(try await empty.studioLookup(for: MediaIdentifier(1, .movie)) == .available([]))

        let failed = model(TitleStudioRecoveryServer(holdRecovery: false))
        await failed.load()
        #expect(failed.studioLookupFailed)
        #expect(failed.studios.isEmpty)
        #expect(!failed.relatedRows.contains { $0.id == DetailModel.studioRowID })
    }

    @Test("a held optional studio lookup does not gate the title's first useful detail")
    func heldStudioLookupKeepsDetailUsable() async {
        let server = TitleStudioRecoveryServer(
            failFirst: false, holdRecovery: false, holdInitial: true, finalAnswer: .empty
        )
        let model = model(server)
        let load = Task { await model.load() }
        await waitUntil { server.recoveryIsHeld }
        if case .loaded = model.state {
            // The primary detail committed before this optional lane settles.
        } else {
            Issue.record("the optional studio request gated the primary detail")
        }
        #expect(server.studioRequests == 1)
        server.releaseRecovery()
        await load.value
    }

    @Test("Retry coalesces, preserves the notice while held, and publishes one studio row without reloading detail")
    func titleStudioRetryRecovery() async throws {
        let server = TitleStudioRecoveryServer()
        let model = model(server)
        await model.load()
        #expect(model.studioLookupFailed && !model.studioLookupBusy)
        #expect(server.studioRequests == 1)

        let first = Task { await model.retryStudios() }
        await waitUntil { server.recoveryIsHeld }
        #expect(model.studioLookupFailed && model.studioLookupBusy,
                "the prior notice remains visible throughout the held retry")
        let duplicate = Task { await model.retryStudios() }
        await Task.yield()
        #expect(server.studioRequests == 2, "duplicate activation does not start another lookup")
        server.releaseRecovery()
        await first.value
        await duplicate.value

        #expect(!model.studioLookupFailed && !model.studioLookupBusy)
        #expect(model.studios == [AtlasStudio(id: "Q182950", name: "Studio Ghibli")])
        #expect(model.relatedRows.filter { $0.id == DetailModel.studioRowID }.count == 1)
        #expect(server.filterRequests == 1)
    }

    @Test("a first shelf-page failure retries only that page and preserves the loaded studio link")
    func firstStudioPageRetryRecovery() async {
        let server = TitleStudioRecoveryServer(failFirst: false, holdRecovery: false, failFirstFilter: true)
        let model = model(server)
        await model.load()
        #expect(model.studios == [AtlasStudio(id: "Q182950", name: "Studio Ghibli")])
        #expect(model.studioLookupFailed)
        #expect(server.studioRequests == 1 && server.filterRequests == 1)

        await model.retryStudios()

        #expect(!model.studioLookupFailed)
        #expect(server.studioRequests == 1, "a successful lookup is not repeated for its page failure")
        #expect(server.filterRequests == 2, "Retry asks the same unadvanced first page")
        #expect(model.relatedRows.filter { $0.id == DetailModel.studioRowID }.count == 1)
    }

    @Test("a cancellation-insensitive recovery cannot publish after its Detail authority retires")
    func titleStudioRetryCancellation() async {
        let server = TitleStudioRecoveryServer(finalAnswer: .failure)
        let model = model(server)
        await model.load()
        let retry = Task { await model.retryStudios() }
        await waitUntil { server.recoveryIsHeld }
        retry.cancel()
        server.releaseRecovery()
        await retry.value

        #expect(model.studioLookupFailed && !model.studioLookupBusy,
                "cancellation-insensitive late error does not replace the existing failure state")
        #expect(model.studios.isEmpty)
        #expect(!model.relatedRows.contains { $0.id == DetailModel.studioRowID })
    }

    @Test("a cancellation-insensitive initial error cannot invent a failure after Detail retires")
    func titleStudioInitialErrorCancellation() async {
        let server = TitleStudioRecoveryServer(
            failFirst: false, holdRecovery: false, holdInitial: true, finalAnswer: .failure
        )
        let model = model(server)
        let load = Task { await model.load() }
        await waitUntil { server.recoveryIsHeld }
        load.cancel()
        server.releaseRecovery()
        await load.value

        #expect(!model.studioLookupFailed)
        #expect(model.studios.isEmpty)
        #expect(!model.relatedRows.contains { $0.id == DetailModel.studioRowID })
    }

    @Test("a late answer from a replaced Atlas cannot publish under the replacement authority")
    func titleStudioAtlasReplacement() async {
        let discovery = FranchiseDiscovery()
        let oldServer = TitleStudioRecoveryServer()
        let oldAtlas = atlas(oldServer, discovery: discovery)
        let replacementServer = TitleStudioRecoveryServer(failFirst: false, holdRecovery: false)
        let box = AtlasBox(oldAtlas)
        let model = DetailModel(
            id: MediaIdentifier(1, .movie), discovery: discovery,
            index: { IndexAccess(atlas: box.value) }, serverNeighbours: { _, _ in [] }
        )
        await model.load()
        let retry = Task { await model.retryStudios() }
        await waitUntil { oldServer.recoveryIsHeld }
        box.value = atlas(replacementServer, discovery: discovery)
        oldServer.releaseRecovery()
        await retry.value

        #expect(model.studios.isEmpty)
        #expect(!model.relatedRows.contains { $0.id == DetailModel.studioRowID })
        #expect(model.studioLookupFailed, "the old failure remains recoverable instead of becoming false success")
        await model.retryStudios()
        #expect(model.studios == [AtlasStudio(id: "Q182950", name: "Studio Ghibli")])
        #expect(replacementServer.studioRequests == 1)
    }
}
