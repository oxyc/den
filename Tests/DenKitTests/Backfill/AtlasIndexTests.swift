import Foundation
import Synchronization
import Testing
@testable import DenKit

/// `AtlasIndex` — the app's whole view of the corpus, over HTTP.
///
/// The failures worth a test are the ones that are invisible when they happen: a row that silently drops
/// half its cards, a memo that re-asks forever, a memo that remembers an OUTAGE as "the corpus has nothing",
/// and an unreachable atlas throwing where the caller expects an empty row.
@Suite("AtlasIndex")
// The HTTP contract matrix intentionally stays together so every response class is visible in one suite.
// swiftlint:disable:next type_body_length
struct AtlasIndexTests {
    private let base = URL(string: "https://atlas.example")!

    private func index(_ mock: MockHTTPClient) -> AtlasIndex {
        AtlasIndex(httpClient: mock, baseURL: base)
    }

    private static let rowBody = """
    {"titles":[
      {"type":"movie","id":339403,"title":"Baby Driver","posterPath":"/p.jpg","year":2017,
       "genreIds":[28,12],"primaryGenre":"Action","imdbId":"tt3890160","originalLanguage":"en"},
      {"type":"series","id":1438,"title":"The Wire","posterPath":null,"year":2002},
      {"type":"person","id":9,"title":"Not a title"}
    ],"total":412}
    """

    @Test("a row arrives drawable: card fields, the year read back, and the whole row's size")
    func test_row() async {
        let mock = MockHTTPClient().on("/index/row/movie.json", .json(Self.rowBody))
        let (titles, total) = await index(mock).row(.movie, constraints: [("subgenre", "Heist")])
        #expect(total == 412)
        // The `person` card is dropped rather than guessed into a media type: a row of the wrong type
        // navigates to a detail screen that 404s.
        #expect(titles.count == 2)
        let first = titles[0]
        #expect(first.title == "Baby Driver")
        #expect(first.posterPath == "/p.jpg")
        #expect(first.genreIDs == [28, 12])
        #expect(first.primaryGenre == "Action")
        #expect(first.originalLanguage == "en")
        // The card gives a YEAR; the poster badge reads a DATE back. Noon UTC, so this holds in every
        // device time zone rather than only east of Greenwich.
        #expect(first.year == 2017)
        #expect(titles[1].identifier == MediaIdentifier(id: TMDBID(1438), mediaType: .tv))
        #expect(titles[1].primaryGenre == nil)
        // The constraints and the page travel as query items, or the row is someone else's.
        let asked = mock.requestedURLs.first ?? ""
        #expect(asked.contains("subgenre=Heist"))
        #expect(asked.contains("skip=0"))
    }

    @Test("a page with a bare card goes through the artwork step; a page of posters does not")
    func test_rowArtwork() async throws {
        let calls = Mutex(0)
        let artwork: AtlasIndex.Artwork = { cards in
            calls.withLock { $0 += 1 }
            return cards.map {
                MediaItem(identifier: $0.identifier, title: $0.title, overview: "", posterPath: $0.posterPath ?? "/x.jpg",
                          backdropPath: nil, voteAverage: 0, releaseDate: nil)
            }
        }
        let mock = MockHTTPClient().on("/index/row/movie.json", .json(Self.rowBody))
            .on("/index/filter/movie/titles.json", .json(#"{"titles":[{"type":"movie","id":1,"title":"A","posterPath":"/a.jpg"}],"total":1}"#))
        let atlas = AtlasIndex(httpClient: mock, baseURL: base, artwork: artwork)
        let (titles, _) = await atlas.row(.movie, constraints: [("subgenre", "Heist")])
        #expect(titles.allSatisfy { $0.posterPath != nil })
        #expect(titles.map(\.posterPath) == ["/p.jpg", "/x.jpg"], "a poster the card had is kept")
        _ = try await atlas.filterTitles(.movie, items: [AtlasFilterItem("genre", "27")])
        #expect(calls.withLock { $0 } == 1, "a page already carrying posters is not sent to be hydrated")
    }

    @Test("an identity-only Atlas card is hydrated even when it already carries artwork")
    func test_rowIdentityOnlyCard() async {
        let body = #"{"titles":[{"type":"series","id":42245,"title":"","posterPath":"/show.jpg"}],"total":1}"#
        let mock = MockHTTPClient().on("/index/row/series.json", .json(body))
        let atlas = AtlasIndex(httpClient: mock, baseURL: base, artwork: { cards in
            cards.map {
                MediaItem(
                    identifier: $0.identifier, title: "The Morning Show", overview: "",
                    posterPath: $0.posterPath, backdropPath: nil, voteAverage: 0, releaseDate: nil
                )
            }
        })

        let (titles, _) = await atlas.row(.tv, constraints: [("mood", "Workplace")])

        #expect(titles.map(\.title) == ["The Morning Show"])
        #expect(titles.map(\.posterPath) == ["/show.jpg"])
    }

    @Test("similar neighbours preserve Atlas's mixed order and become drawable")
    func test_similarArtwork() async throws {
        let body = #"{"ids":[],"total":0,"mixed":[{"type":"series","id":1438},{"type":"movie","id":339403}],"mixedTotal":200}"#
        let mock = MockHTTPClient().on("/index/similar/movie/1.json", .json(body))
        let atlas = AtlasIndex(httpClient: mock, baseURL: base, artwork: { cards in
            cards.map { MediaItem(identifier: $0.identifier, title: "Title \($0.tmdbID.rawValue)", overview: "",
                                  posterPath: "/\($0.tmdbID.rawValue).jpg", backdropPath: nil,
                                  voteAverage: 0, releaseDate: nil) }
        })
        let page = try await atlas.similar(to: MediaIdentifier(1, .movie), limit: 24)
        #expect(page.total == 200)
        #expect(page.titles.map(\.identifier) == [MediaIdentifier(1438, .tv), MediaIdentifier(339403, .movie)])
        #expect(page.titles.map(\.posterPath) == ["/1438.jpg", "/339403.jpg"])
        #expect(mock.requestedURLs.first?.contains("limit=24") == true)
    }

    @Test("a year round-trips through the poster badge from every device time zone")
    func test_yearRoundTrip() {
        // The bug this replaced: a midnight-UTC January 1st read in the Americas is December 31st of the
        // previous year, so every poster badge there showed a year too low.
        let date = Date.gregorianYearStart(1999)
        #expect(date != nil)
        for identifier in ["Pacific/Kiritimati", "UTC", "America/Los_Angeles", "Pacific/Niue"] {
            guard let zone = TimeZone(identifier: identifier) else { continue }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            #expect(calendar.component(.year, from: date!) == 1999, "\(identifier)")
        }
    }

    @Test("an unreachable atlas is an empty row and an empty taxonomy, never a throw")
    func test_unreachable() async {
        let mock = MockHTTPClient().setFallback(.status(503))
        let atlas = index(mock)
        let (titles, total) = await atlas.row(.movie, constraints: [("mood", "Cozy")])
        #expect(titles.isEmpty)
        #expect(total == 0)
        let taxonomy = await atlas.taxonomy()
        #expect(taxonomy.subgenres.isEmpty)
        #expect(taxonomy.moods.isEmpty)
    }

    @Test("the taxonomy is asked for once per launch")
    func test_taxonomyMemo() async {
        let mock = MockHTTPClient().on("/index/taxonomy.json",
                                       .json(#"{"subgenres":["Heist"],"moods":["Cozy"],"taxonomyVersion":"t02"}"#))
        let atlas = index(mock)
        #expect(await atlas.taxonomy().subgenres == ["Heist"])
        #expect(await atlas.taxonomy().moods == ["Cozy"])
        #expect(mock.requestCount == 1)
    }

    /// The answer is POSITIONAL — the request carries the ids and the response does not repeat them — so a
    /// `null` in the middle shifts every later label onto the wrong title unless the pairing is index-wise.
    @Test("labels pair back by position, and a null is a title the corpus does not describe")
    func test_labelsPairing() async {
        let body = """
        {"labels":[
          {"primaryGenre":"Crime","animated":false,"subgenres":[["Police Procedural",0.9]],"moods":[["Dark & Gritty",0.95]]},
          null,
          {"primaryGenre":"Animation","animated":true,"subgenres":[],"moods":[]}
        ]}
        """
        let mock = MockHTTPClient().on("/index/labels.json", .json(body))
        let asked = [MediaIdentifier(id: TMDBID(1438), mediaType: .tv),
                     MediaIdentifier(id: TMDBID(2), mediaType: .movie),
                     MediaIdentifier(id: TMDBID(3), mediaType: .movie)]
        let labels = await index(mock).labels(for: asked)
        #expect(labels.count == 2)
        #expect(labels[asked[0]]?.primaryGenre == "Crime")
        #expect(labels[asked[0]]?.subgenres == [LabelConfidence(label: "Police Procedural", confidence: 0.9)])
        #expect(labels[asked[1]] == nil)
        #expect(labels[asked[2]]?.animated == true)
    }

    @Test("a title answered once is not asked again — answered or not")
    func test_labelsMemo() async {
        let mock = MockHTTPClient().on("/index/labels.json",
                                       .json(#"{"labels":[{"primaryGenre":"Crime","subgenres":[],"moods":[]},null]}"#))
        let atlas = index(mock)
        let asked = [MediaIdentifier(id: TMDBID(1438), mediaType: .tv),
                     MediaIdentifier(id: TMDBID(2), mediaType: .movie)]
        _ = await atlas.labels(for: asked)
        // Including the MISS: a library of titles the corpus has nothing for would otherwise re-POST the
        // whole list on every screen.
        _ = await atlas.labels(for: asked)
        #expect(mock.requestCount == 1)
        #expect(await atlas.snapshot().count == 1)
    }

    /// The distinction that matters: a 503 says nothing about whether the corpus describes a title, so
    /// remembering it as "no" would outlive the outage and leave the labels permanently absent.
    @Test("a failed request is not remembered as a corpus miss")
    func test_failureIsNotAMiss() async {
        let mock = MockHTTPClient()
        mock.onSequence("/index/labels.json", [
            .status(503),
            .json(#"{"labels":[{"primaryGenre":"Crime","subgenres":[],"moods":[]}]}"#),
        ])
        let atlas = index(mock)
        let asked = [MediaIdentifier(id: TMDBID(1438), mediaType: .tv)]
        #expect(await atlas.labels(for: asked).isEmpty)
        #expect(await atlas.labels(for: asked)[asked[0]]?.primaryGenre == "Crime")
    }

    /// Labels are positional, so an answer one entry short cannot be paired at all — every label after the
    /// gap would land on the wrong title. It is refused whole, and like a transport failure it is not a miss.
    @Test("a labels answer of the wrong length is refused, not paired, and not remembered as a miss")
    func test_labelsWrongLength() async {
        let mock = MockHTTPClient()
        mock.onSequence("/index/labels.json", [
            .json(#"{"labels":[{"primaryGenre":"Crime","subgenres":[],"moods":[]}]}"#),
            .json(#"{"labels":[null,{"primaryGenre":"Drama","subgenres":[],"moods":[]}]}"#),
        ])
        let atlas = index(mock)
        let asked = [MediaIdentifier(id: TMDBID(1), mediaType: .movie),
                     MediaIdentifier(id: TMDBID(2), mediaType: .movie)]
        #expect(await atlas.labels(for: asked).isEmpty)
        let retried = await atlas.labels(for: asked)
        #expect(mock.requestCount == 2)
        #expect(retried[asked[0]] == nil)
        #expect(retried[asked[1]]?.primaryGenre == "Drama")
    }

    @Test("labels go up in batches atlas accepts, and only the ids not already answered are sent")
    func test_labelsBatching() async throws {
        let count = AtlasIndex.labelBatch + 1
        let nulls = { (n: Int) in "{\"labels\":[" + Array(repeating: "null", count: n).joined(separator: ",") + "]}" }
        let mock = MockHTTPClient()
        mock.onSequence("/index/labels.json", [.json(nulls(AtlasIndex.labelBatch)), .json(nulls(1))])
        let atlas = index(mock)
        let asked = (1...count).map { MediaIdentifier(id: TMDBID($0), mediaType: .movie) }
        _ = await atlas.labels(for: asked)
        let sizes = try mock.allRequests.map { request in
            let body = try #require(request.httpBody)
            return try refs(body, "titles").count
        }
        #expect(sizes == [AtlasIndex.labelBatch, 1])
        // Every one was a miss, so asking again — plus one new title — sends only the new title.
        _ = await atlas.labels(for: asked + [MediaIdentifier(id: TMDBID(count + 1), mediaType: .tv)])
        let last = try #require(mock.lastRequest?.httpBody)
        #expect(try refs(last, "titles") == ["series:\(count + 1)"])
    }

    @Test("semantic search returns drawable cards in atlas's order and sends the text as the query")
    func test_query() async throws {
        let body = """
        {"hits":[
          {"type":"series","id":1438,"title":"The Wire","year":2002,"score":0.9},
          {"type":"collection","id":5,"title":"Not a title"},
          {"type":"movie","id":339403,"title":"Baby Driver","posterPath":"/p.jpg"}
        ]}
        """
        let mock = MockHTTPClient().on("/index/query.json", .json(body))
        let hits = await index(mock).query("heist with a getaway driver")
        #expect(hits.map(\.identifier) == [MediaIdentifier(id: TMDBID(1438), mediaType: .tv),
                                           MediaIdentifier(id: TMDBID(339403), mediaType: .movie)])
        #expect(hits[0].year == 2002)
        let url = try #require(mock.lastRequest?.url)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        #expect(items == [URLQueryItem(name: "q", value: "heist with a getaway driver")])
    }

    @Test("the query answer carries atlas's reading: facets, contest, person, and which hits contradict it")
    func test_queryAnswer() async throws {
        // Trimmed from live atlas 0.63.0: `80s korean horror` read KR + 1980, its near-misses discounted to 0.15
        // (and 0.09 when a fact is also unknown); a 0.6 is only an unknown fact, not a contradiction.
        let body = """
        {"hits":[
          {"type":"movie","id":694,"title":"The Shining","f":{"phi":0.15}},
          {"type":"series","id":70,"title":"Unknown","f":{"phi":0.09}},
          {"type":"movie","id":396535,"title":"Train to Busan","f":{"phi":0.6}},
          {"type":"movie","id":1,"title":"No signals"}
        ],
        "parse":{"country":"KR","decade":1980,"yearMin":null,"mediaType":"series","facetContested":false,
                 "leftover":"horror","genres":[27]},
        "people":[{"name":"Tilda Swinton","qid":1}]}
        """
        let mock = MockHTTPClient().on("/index/query.json", .json(body))
        let answer = try #require(await index(mock).queryAnswer("80s korean horror"))
        #expect(answer.cards.count == 4)
        #expect(answer.reading == .init(country: "KR", decade: 1980, mediaType: .tv, leftover: "horror",
                                        person: "Tilda Swinton"))
        #expect(answer.contradicted == [MediaIdentifier(694, .movie), MediaIdentifier(70, .tv)])
        // Asked deep enough to judge every title the facet lane can hold.
        #expect(mock.requestedURLs.first?.contains("limit=\(AtlasIndex.facetLaneDepth)") == true)
    }

    @Test("an answer without a reading still searches; it only cannot route")
    func test_queryAnswerWithoutParse() async throws {
        let mock = MockHTTPClient().on("/index/query.json", .json(#"{"hits":[{"type":"movie","id":2,"title":"Two"}]}"#))
        let answer = try #require(await index(mock).queryAnswer("heat"))
        #expect(answer.reading == nil && answer.cards.count == 1 && answer.contradicted.isEmpty)
        #expect(await index(MockHTTPClient().setFallback(.status(503))).queryAnswer("heat") == nil)
    }

    @Test("a blank search costs no request, and an unreachable atlas is no results rather than a throw")
    func test_queryEmptyAndUnreachable() async {
        let mock = MockHTTPClient().setFallback(.status(503))
        let atlas = index(mock)
        #expect(await atlas.query("  \n").isEmpty)
        #expect(mock.requestCount == 0)
        #expect(await atlas.query("heist").isEmpty)
        #expect(await atlas.facets("korean movies").isEmpty)
        #expect(mock.requestCount == 2)
    }

    @Test("policy-safe search keeps 404, 5xx, malformed and transport failures typed")
    func test_throwingSearchFailures() async {
        let faults: [MockHTTPClient.Stub] = [
            .status(404), .status(503), .json("not json"), .failure(URLError(.timedOut)),
        ]
        for fault in faults {
            await #expect(throws: AddonError.self) {
                _ = try await self.index(MockHTTPClient().setFallback(fault)).queryAnswerThrowing("quiet")
            }
            await #expect(throws: AddonError.self) {
                _ = try await self.index(MockHTTPClient().setFallback(fault)).facetsThrowing("quiet")
            }
            await #expect(throws: AddonError.self) {
                _ = try await self.index(MockHTTPClient().setFallback(fault)).titleSearchThrowing("quiet")
            }
        }
    }

    @Test("policy-safe search propagates cancellation instead of publishing failure or empty")
    func test_throwingSearchCancellation() async {
        let cancelled = MockHTTPClient.Stub.failure(CancellationError())
        await #expect(throws: CancellationError.self) {
            _ = try await self.index(MockHTTPClient().setFallback(cancelled)).queryAnswerThrowing("quiet")
        }
        await #expect(throws: CancellationError.self) {
            _ = try await self.index(MockHTTPClient().setFallback(cancelled)).facetsThrowing("quiet")
        }
        await #expect(throws: CancellationError.self) {
            _ = try await self.index(MockHTTPClient().setFallback(cancelled)).titleSearchThrowing("quiet")
        }
    }

    @Test("the attribute lane returns ids in rank order, mapping series to tv and dropping other types")
    func test_facets() async {
        let body = #"{"titles":[{"type":"series","id":70523},{"type":"person","id":1},{"type":"movie","id":496243},{"type":"tv","id":2}]}"#
        let mock = MockHTTPClient().on("/index/facets.json", .json(body))
        let ids = await index(mock).facets("korean thrillers")
        #expect(ids == [MediaIdentifier(id: TMDBID(70523), mediaType: .tv),
                        MediaIdentifier(id: TMDBID(496243), mediaType: .movie),
                        MediaIdentifier(id: TMDBID(2), mediaType: .tv)])
        #expect(mock.requestedURLs.first?.contains("q=korean%20thrillers") == true)
    }

    @Test("a title's studios come back in credit order under atlas's names, asked by type and id")
    func test_studios() async {
        let body = #"{"studios":[{"id":"Q182950","name":"Studio Ghibli"},{"id":"not-a-qid","name":"Bad"},{"id":"q127552","name":"Pixar"}]}"#
        let mock = MockHTTPClient().on("/index/studios/series/1438.json", .json(body))
        let studios = await index(mock).studios(for: MediaIdentifier(id: TMDBID(1438), mediaType: .tv))
        // An id `studio:` cannot select on is no link; a lower-case one is spelled as the filter spells it.
        #expect(studios == [AtlasStudio(id: "Q182950", name: "Studio Ghibli"), AtlasStudio(id: "Q127552", name: "Pixar")])
        #expect(mock.requestedURLs == ["https://atlas.example/index/studios/series/1438.json"])
    }

    @Test("an atlas without the studio routes, or one that fails, is no studios rather than a throw")
    func test_studiosMissing() async {
        let film = MediaIdentifier(id: TMDBID(129), mediaType: .movie)
        #expect(await index(MockHTTPClient().setFallback(.status(404))).studios(for: film).isEmpty)
        #expect(await index(MockHTTPClient().setFallback(.status(503))).studios(for: film).isEmpty)
        #expect(await index(MockHTTPClient().on("/index/studios/", .json(#"{"studios":[]}"#))).studios(for: film).isEmpty)
    }

    @Test("a title's other versions arrive in atlas's order, each with its kind, and cards without art are hydrated")
    func test_versions() async {
        let body = """
        {"seed":{"type":"movie","id":1},"total":5,"versions":[
          {"type":"movie","id":30,"title":"Remade","posterPath":null,"year":2010,"kind":"remake"},
          {"type":"series","id":20,"title":"Same Book","posterPath":"/b.jpg","year":1999,"kind":"source"},
          {"type":"movie","id":40,"kind":"remake"},
          {"type":"movie","id":50,"title":"Future Kind","posterPath":"/f.jpg","kind":"sequel-of-sorts"},
          {"type":"movie","id":60,"title":"No Kind","posterPath":"/n.jpg"}
        ]}
        """
        let mock = MockHTTPClient().on("/index/versions/movie/1.json", .json(body))
        let atlas = AtlasIndex(httpClient: mock, baseURL: base, artwork: { cards in
            cards.map { $0.posterPath != nil ? $0 : MediaItem(identifier: $0.identifier, title: $0.title, overview: "",
                                                             posterPath: "/hydrated.jpg", backdropPath: nil,
                                                             voteAverage: 7, releaseDate: $0.releaseDate) }
        })
        let versions = await atlas.versions(for: MediaIdentifier(id: TMDBID(1), mediaType: .movie))
        // The card with no title is left out, as a row leaves it; a kind this app does not know, or none, is quiet.
        #expect(versions.map(\.item.identifier) == [MediaIdentifier(id: TMDBID(30), mediaType: .movie),
                                                    MediaIdentifier(id: TMDBID(20), mediaType: .tv),
                                                    MediaIdentifier(id: TMDBID(50), mediaType: .movie),
                                                    MediaIdentifier(id: TMDBID(60), mediaType: .movie)])
        #expect(versions.map(\.kind) == [.remake, .source, .source, .source])
        #expect(versions[0].item.posterPath == "/hydrated.jpg")
        #expect(versions[1].item.posterPath == "/b.jpg")
        #expect(mock.requestedURLs == ["https://atlas.example/index/versions/movie/1.json"])
    }

    @Test("an atlas from before the versions route, one that fails, or a title with none is no versions")
    func test_versionsMissing() async {
        let show = MediaIdentifier(id: TMDBID(1438), mediaType: .tv)
        #expect(await index(MockHTTPClient().setFallback(.status(404))).versions(for: show).isEmpty)
        #expect(await index(MockHTTPClient().setFallback(.status(503))).versions(for: show).isEmpty)
        let none = MockHTTPClient().on("/index/versions/series/1438.json",
                                       .json(#"{"seed":{"type":"series","id":1438},"total":0,"versions":[]}"#))
        #expect(await index(none).versions(for: show).isEmpty)
        #expect(none.requestedURLs == ["https://atlas.example/index/versions/series/1438.json"])
    }

    @Test("retryable Atlas detail and row APIs preserve transport failures but accept old-route absence")
    func test_retryablePresentationAPIsPreserveFailures() async throws {
        let film = MediaIdentifier(id: TMDBID(129), mediaType: .movie)
        let missing = index(MockHTTPClient().setFallback(.status(404)))
        #expect(try await missing.studiosThrowing(for: film).isEmpty)
        #expect(try await missing.versionsThrowing(for: film).isEmpty)
        #expect(try await missing.franchiseThrowing(for: film) == nil)

        await #expect(throws: AddonError.http(503)) {
            try await self.index(MockHTTPClient().setFallback(.status(503))).studiosThrowing(for: film)
        }
        await #expect(throws: AddonError.http(503)) {
            try await self.index(MockHTTPClient().setFallback(.status(503))).versionsThrowing(for: film)
        }
        await #expect(throws: AddonError.http(503)) {
            try await self.index(MockHTTPClient().setFallback(.status(503))).franchiseThrowing(for: film)
        }
        await #expect(throws: AddonError.http(503)) {
            try await self.index(MockHTTPClient().setFallback(.status(503))).rowThrowing(
                .movie, constraints: [("mood", "wistful")]
            )
        }
    }

    /// A POSTed title list as `type:id`, requiring each id to be a JSON number: atlas refuses a string id with a 400.
    private func refs(_ body: Data, _ field: String) throws -> [String] {
        let titles = try #require((try JSONSerialization.jsonObject(with: body) as? [String: Any])?[field]
            as? [[String: Any]])
        return try titles.map { title in
            let type = try #require(title["type"] as? String)
            let id = try #require(title["id"] as? NSNumber, "\(field): id must be a number, got \(title["id"] ?? "nil")")
            return "\(type):\(id.intValue)"
        }
    }

}
