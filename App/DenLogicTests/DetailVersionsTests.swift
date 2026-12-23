import DenKit
import Foundation
import Testing
@testable import Den

/// A title's other versions (oxyc/den-atlas#112): remakes and other adaptations of the same source, as "Other
/// versions" below the franchise and above More Like This — in atlas's order, never repeating a franchise member,
/// and absent when atlas names none or does not know the route.
@MainActor
@Suite("Detail other versions")
struct DetailVersionsTests {
    private final class AtlasHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: AtlasIndex
        init(_ value: AtlasIndex) { stored = value }
        var value: AtlasIndex {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// A cancellation-insensitive versions endpoint with an exact scripted response order.
    private final class RecoveringVersionsServer: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var statuses: [Int]
        private let successBody: String
        private let heldAttempt: Int?
        private var count = 0
        private var gate: CheckedContinuation<Void, Never>?

        init(_ statuses: [Int], body: String, heldAttempt: Int? = nil) {
            self.statuses = statuses
            successBody = body
            self.heldAttempt = heldAttempt
        }

        var versionRequests: Int { lock.withLock { count } }
        var isHeld: Bool { lock.withLock { gate != nil } }

        func release() {
            lock.withLock { () -> CheckedContinuation<Void, Never>? in
                defer { gate = nil }
                return gate
            }?.resume()
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await boundedData(for: request, maxBytes: .max)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            guard url.path == "/index/versions/movie/1.json" else {
                return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil,
                                                          headerFields: nil)!)
            }
            let answer = lock.withLock { () -> (attempt: Int, status: Int) in
                count += 1
                return (count, statuses.isEmpty ? 200 : statuses.removeFirst())
            }
            if answer.attempt == heldAttempt {
                await withCheckedContinuation { continuation in
                    lock.withLock { gate = continuation }
                }
            }
            let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil,
                                           headerFields: nil)!
            return (Data((answer.status == 200 ? successBody : "{}").utf8), response)
        }

        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }
    /// atlas answering the versions route for film 1, and its curated franchise when asked to. Every other route
    /// 404s, as an atlas from before 0.76.0 answers the versions route.
    private final class VersionsServer: HTTPClient, @unchecked Sendable {
        let versions: String?
        let knowsFranchise: Bool
        private let lock = NSLock()
        private var requestCount = 0
        init(versions: String?, knowsFranchise: Bool = false) {
            self.versions = versions
            self.knowsFranchise = knowsFranchise
        }
        var versionRequests: Int { lock.withLock { requestCount } }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await boundedData(for: request, maxBytes: .max)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            var body: String?
            if url.path == "/index/versions/movie/1.json" {
                lock.withLock { requestCount += 1 }
                body = versions
            } else if knowsFranchise, url.path == "/index/franchise/movie/1.json" {
                body = #"{"franchise":{"id":"fixture:alpha","name":"Alpha franchise"},"members":["#
                    + #"{"type":"movie","id":1,"title":"T1","posterPath":"/1.jpg"},"#
                    + #"{"type":"series","id":7,"title":"T7","posterPath":"/7.jpg"}],"total":2}"#
            }
            let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil,
                                           headerFields: nil)!
            return (Data((body ?? "{}").utf8), response)
        }

        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }

    /// A remake without artwork, a same-source series in a franchise of its own, film 3 (a member of TMDB
    /// collection 99, which atlas does not know as a franchise), series 7 (atlas's curated franchise member), and
    /// the title itself.
    private static let versions = #"{"seed":{"type":"movie","id":1},"total":5,"versions":["#
        + #"{"type":"movie","id":8,"title":"Remade","posterPath":null,"year":1983,"kind":"remake"},"#
        + #"{"type":"series","id":9,"title":"Same Book","posterPath":"/9.jpg","year":1999,"kind":"source","#
        + #""group":{"id":"Q9","name":"Same Book","label":"Same Book (Sweden)","era":null}},"#
        + #"{"type":"movie","id":3,"title":"Sequel","posterPath":"/3.jpg","kind":"source"},"#
        + #"{"type":"series","id":7,"title":"Franchise Show","posterPath":"/7.jpg","kind":"remake"},"#
        + #"{"type":"movie","id":1,"title":"Itself","posterPath":"/1.jpg","kind":"source"}]}"#

    /// Film 1 belongs to TMDB collection 99, whose other member is film 3; every id hydrates to a poster.
    private struct CollectionDiscovery: Discovery {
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
            let detail = MediaDetail(identifier: id, title: "Seed", overview: "", tagline: nil,
                                     posterPath: "/p.jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil,
                                     genres: [], runtime: 100, status: nil, homepage: nil, seasons: [],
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
        let discovery = CollectionDiscovery()
        let atlas = server.map {
            AtlasIndex(httpClient: $0, baseURL: URL(string: "https://atlas.example")!,
                       artwork: { await discovery.withArtwork($0) })
        }
        return DetailModel(id: MediaIdentifier(1, .movie), discovery: discovery,
                           index: { IndexAccess(atlas: atlas) },
                           serverNeighbours: { _, _ in [MediaIdentifier(5, .movie), MediaIdentifier(6, .movie)] })
    }

    private func versionsRow(_ model: DetailModel) -> MediaRow? {
        model.relatedRows.first { $0.id == DetailModel.versionsRowID }
    }

    private func atlas(_ server: any HTTPClient, discovery: CollectionDiscovery = CollectionDiscovery()) -> AtlasIndex {
        AtlasIndex(httpClient: server, baseURL: URL(string: "https://atlas.example")!,
                   artwork: { await discovery.withArtwork($0) })
    }

    private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<200 where !condition() { await Task.yield() }
        if !condition() { Issue.record("condition did not settle", sourceLocation: sourceLocation) }
    }

    @Test("Other versions sits below the TMDB collection and above More Like This, in atlas's order, without its members")
    func belowTheCollection() async throws {
        let server = VersionsServer(versions: Self.versions)
        let model = model(server)
        await model.load()

        let row = try #require(versionsRow(model))
        #expect(row.heading == .fixed("shelf.other_versions", "Other Versions"))
        // Film 3 is the collection's, which has its own row; the title is not its own version.
        #expect(row.items.map(\.identifier) == [MediaIdentifier(8, .movie), MediaIdentifier(9, .tv),
                                                MediaIdentifier(7, .tv)])
        #expect(row.items.allSatisfy { $0.posterPath != nil }, "a card without art is hydrated")
        #expect(model.remakes == [MediaIdentifier(8, .movie), MediaIdentifier(7, .tv)])
        #expect(model.versionLabels == [MediaIdentifier(9, .tv): "Same Book (Sweden)"])

        let rows = model.relatedRows.map(\.id)
        #expect(Array(rows.prefix(3)) == ["collection-99", DetailModel.versionsRowID, "more-like-this"], "\(rows)")
        #expect(server.versionRequests == 1, "a healthy detail performs one bounded versions lookup")
    }

    @Test("with atlas's curated franchise, none of its members is also a version")
    func belowTheCuratedFranchise() async throws {
        let model = model(VersionsServer(versions: Self.versions, knowsFranchise: true))
        await model.load()

        let franchise = try #require(model.relatedRows.first { $0.id == "franchise-fixture:alpha" })
        let row = try #require(versionsRow(model))
        #expect(row.items.map(\.identifier) == [MediaIdentifier(8, .movie), MediaIdentifier(9, .tv),
                                                MediaIdentifier(3, .movie)])
        #expect(Set(row.items.map(\.identifier)).isDisjoint(with: franchise.items.map(\.identifier)))
        let rows = model.relatedRows.map(\.id)
        #expect(Array(rows.prefix(3)) == [franchise.id, DetailModel.versionsRowID, "more-like-this"], "\(rows)")
    }

    @Test("no versions, an atlas from before the route, or no atlas: no row")
    func noVersions() async {
        let empty = model(VersionsServer(versions: #"{"seed":{"type":"movie","id":1},"total":0,"versions":[]}"#))
        await empty.load()
        #expect(versionsRow(empty) == nil)

        let old = model(VersionsServer(versions: nil))
        await old.load()
        #expect(versionsRow(old) == nil)
        #expect(old.relatedRows.contains { $0.id == "more-like-this" }, "the rest of the page is unchanged")

        let none = model(nil)
        await none.load()
        #expect(versionsRow(none) == nil)
    }

    @Test("a transient failure retries only Other Versions and publishes once")
    func retryRecovery() async throws {
        let server = RecoveringVersionsServer([503, 200], body: Self.versions)
        let model = model(server)
        await model.load()
        #expect(model.versionsLookupFailed && !model.versionsLookupBusy)
        #expect(versionsRow(model) == nil)

        async let first: Void = model.retryVersions()
        async let duplicate: Void = model.retryVersions()
        _ = await (first, duplicate)

        #expect(server.versionRequests == 2, "repeated Retry coalesces to one exact versions request")
        #expect(!model.versionsLookupFailed && !model.versionsLookupBusy)
        #expect(try #require(versionsRow(model)).items.count == 3)
        #expect(model.relatedRows.filter { $0.id == DetailModel.versionsRowID }.count == 1)
    }

    @Test("a failed refresh retains the authoritative versions row until recovery")
    func retainedRow() async throws {
        let server = RecoveringVersionsServer([200, 503, 200], body: Self.versions)
        let model = model(server)
        await model.load()
        let before = try #require(versionsRow(model))
        let bundle = try #require(model.state.loadedValue)

        await model.loadVersions(bundle)
        #expect(model.versionsLookupFailed)
        #expect(versionsRow(model) == before)
        await model.retryVersions()

        #expect(!model.versionsLookupFailed)
        #expect(versionsRow(model) == before)
        #expect(server.versionRequests == 3)
    }

    @Test("a cancelled recovery cannot publish a cancellation-insensitive late answer")
    func retryCancellation() async {
        let server = RecoveringVersionsServer([503, 200], body: Self.versions, heldAttempt: 2)
        let model = model(server)
        await model.load()
        let retry = Task { await model.retryVersions() }
        await waitUntil { server.isHeld }
        retry.cancel()
        server.release()
        await retry.value

        #expect(model.versionsLookupFailed && !model.versionsLookupBusy)
        #expect(versionsRow(model) == nil)
    }

    @Test("a late answer from a replaced Atlas cannot publish under the replacement authority")
    func atlasReplacement() async throws {
        let discovery = CollectionDiscovery()
        let oldServer = RecoveringVersionsServer([503, 200], body: Self.versions, heldAttempt: 2)
        let replacementServer = RecoveringVersionsServer([200], body: Self.versions)
        let holder = AtlasHolder(atlas(oldServer, discovery: discovery))
        let model = DetailModel(id: MediaIdentifier(1, .movie), discovery: discovery,
                                index: { IndexAccess(atlas: holder.value) },
                                serverNeighbours: { _, _ in [] })
        await model.load()
        let retry = Task { await model.retryVersions() }
        await waitUntil { oldServer.isHeld }
        holder.value = atlas(replacementServer, discovery: discovery)
        oldServer.release()
        await retry.value

        #expect(model.versionsLookupFailed)
        #expect(versionsRow(model) == nil)
        await model.retryVersions()
        #expect(try #require(versionsRow(model)).items.count == 3)
        #expect(replacementServer.versionRequests == 1)
    }

    @Test("a remake says so under its title, a franchise's member names it; a same-source version shows the year alone")
    func caption() {
        let dated = MediaItem(identifier: MediaIdentifier(8, .movie), title: "Remade", overview: "", posterPath: nil,
                              backdropPath: nil, voteAverage: 0, releaseDate: Date.gregorianYearStart(1983))
        let undated = MediaItem(identifier: MediaIdentifier(9, .movie), title: "Remade", overview: "", posterPath: nil,
                                backdropPath: nil, voteAverage: 0, releaseDate: nil)
        let en = Locale(identifier: "en")
        #expect(DetailModel.versionCaption(dated, remake: true, locale: en)
                == PosterCaption(text: "1983 · Remake", spoken: "remake"))
        #expect(DetailModel.versionCaption(undated, remake: true, locale: en)
                == PosterCaption(text: "Remake", spoken: "remake"))
        #expect(DetailModel.versionCaption(dated, remake: false, locale: en) == nil)
        #expect(DetailModel.versionCaption(dated, remake: true, label: "Wallander (Sweden)", locale: en)
                == PosterCaption(text: "1983 · Wallander (Sweden)", spoken: "wallander (sweden)"))
        #expect(DetailModel.versionCaption(dated, remake: true, locale: Locale(identifier: "es"))
                == PosterCaption(text: "1983 · Nueva versión", spoken: "nueva versión"))
        #expect(DetailModel.versionCaption(undated, remake: true, locale: Locale(identifier: "sv"))
                == PosterCaption(text: "Nyinspelning", spoken: "nyinspelning"))
        // A franchise label is addon copy: it is never translated.
        #expect(DetailModel.versionCaption(dated, remake: true, label: "Wallander (Sweden)",
                                           locale: Locale(identifier: "sv"))
                == PosterCaption(text: "1983 · Wallander (Sweden)", spoken: "wallander (sweden)"))
    }
}
