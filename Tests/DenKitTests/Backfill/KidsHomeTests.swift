import Foundation
import Testing
@testable import DenKit

/// A Kid profile's reviewed Home rows: which of atlas's rows are kept, the order a library puts them in, where each
/// one's titles come from, and that a failure is never mistaken for an answer.
@Suite("Kids home")
struct KidsHomeTests {
    private let base = URL(string: "https://atlas.example")!
    private let kid = AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block, kidAudience: .child))

    private func atlas(_ mock: MockHTTPClient) -> AtlasIndex {
        AtlasIndex(httpClient: mock, baseURL: base, policy: kid)
    }

    private func row(_ id: String, group: String = "g", _ source: String) -> String {
        #"{"id":"\#(id)","title":"Row \#(id)","group":"\#(group)","source":\#(source)}"#
    }

    private func cards(_ ids: [Int], score: Double? = nil) -> String {
        ids.map {
            #"{"type":"series","id":\#($0),"title":"Title \#($0)","posterPath":"/p.jpg"\#(score.map { #","score":\#($0)"# } ?? "")}"#
        }.joined(separator: ",")
    }

    private func rows(_ list: [String]) async throws -> [KidsHomeRow] {
        let mock = MockHTTPClient().on("/index/kids-home.json", .json(#"{"rows":[\#(list.joined(separator: ","))]}"#))
        return try await atlas(mock).kidsHome()
    }

    private func record(_ id: Int, _ type: MediaType = .tv, at: Date, genres: [Int] = [], year: Int? = nil) -> LibraryRecord {
        LibraryRecord(id: MediaIdentifier(id, type), status: .watched, addedAt: at, title: "Seen \(id)",
                      posterPath: nil, year: year, genreIDs: genres, at: at)
    }

    // MARK: The list

    @Test("atlas's rows are read in its order, under the Kid's policy")
    func readsTheList() async throws {
        let mock = MockHTTPClient().on("/index/kids-home.json", .json("""
        {"rows":[
          {"id":"a","title":"A","group":"g","heading":{"id":"shelf.kids.a","args":{},"fallback":"A!"},
           "source":{"kind":"query","query":"Moomins","minimum_score":0.69}},
          {"id":"b","title":"B","group":"g","source":{"kind":"franchise","type":"movie","id":12}},
          {"id":"c","title":"C","group":"h","source":{"kind":"filter","type":"all","selection":["decade:1930|1940"]}}
        ]}
        """))
        let rows = try await atlas(mock).kidsHome()
        #expect(rows.map(\.id) == ["a", "b", "c"])
        #expect(rows.map(\.source) == [
            .query("Moomins", minimumScore: 0.69), .franchise(MediaIdentifier(12, .movie)),
            .filter(nil, [AtlasFilterItem("decade", "1930|1940")]),
        ])
        #expect(rows[0].heading?.fallback == "A!" && rows[1].heading == nil)
        #expect(mock.requestedURLs.first?.contains("maximumAge=7") == true)
    }

    @Test("a row this app cannot read is left out and the rest stay", arguments: [
        #"{"kind":"query","query":" ","minimum_score":0.5}"#,
        #"{"kind":"query","query":"x","minimum_score":-1}"#,
        #"{"kind":"query","query":"x"}"#,
        #"{"kind":"query","query":"x","minimum_score":0.5,"affinity":[]}"#,
        #"{"kind":"query","query":"x","minimum_score":0.5,"affinity":[{"type":"person","id":3}]}"#,
        #"{"kind":"franchise","type":"all","id":4}"#,
        #"{"kind":"filter","type":"all","selection":[]}"#,
        #"{"kind":"filter","type":"all","selection":["genre:16","noir"]}"#,
        #"{"kind":"filter","type":"book","selection":["genre:16"]}"#,
        #"{"kind":"carousel","id":4}"#,
    ])
    func dropsUnreadableRows(source: String) async throws {
        let good = row("good", #"{"kind":"franchise","type":"series","id":4}"#)
        #expect(try await rows([row("bad", source), good, good]).map(\.id) == ["good"], "and a repeated id once")
    }

    @Test("no list on this atlas is no rows; any other failure throws")
    func absentAndFailed() async throws {
        #expect(try await atlas(MockHTTPClient().on("/index/kids-home.json", .status(404))).kidsHome().isEmpty)
        await #expect(throws: AddonError.self) {
            _ = try await atlas(MockHTTPClient().on("/index/kids-home.json", .status(503))).kidsHome()
        }
        await #expect(throws: AddonError.self) {
            _ = try await atlas(MockHTTPClient().on("/index/kids-home.json", .json("<html>"))).kidsHome()
        }
    }

    // MARK: Order

    @Test("a library that says nothing keeps atlas's order")
    func keepsAtlasOrder() async throws {
        let list = try await rows([row("a", #"{"kind":"franchise","type":"series","id":1}"#),
                                   row("b", #"{"kind":"franchise","type":"series","id":2}"#)])
        let now = Date()
        #expect(KidsHomeRow.ranked(list, for: []).map(\.id) == ["a", "b"])
        #expect(KidsHomeRow.ranked(list, for: [record(99, at: now)], now: now).map(\.id) == ["a", "b"])
    }

    @Test("a watched world leads, then the rows of its genre and decade; no row is lost")
    func tasteLeads() async throws {
        let list = try await rows([
            row("plain", #"{"kind":"franchise","type":"series","id":1}"#),
            row("decade", #"{"kind":"filter","type":"all","selection":["decade:1980|1990"]}"#),
            row("genre", #"{"kind":"filter","type":"movie","selection":["genre:16"]}"#),
            row("world", #"{"kind":"query","query":"x","minimum_score":0.5,"affinity":[{"type":"series","id":7}]}"#),
        ])
        let now = Date()
        let ranked = KidsHomeRow.ranked(list, for: [record(7, at: now, genres: [16], year: 1994)], now: now)
        #expect(ranked.map(\.id) == ["world", "genre", "decade", "plain"])
    }

    @Test("an older title counts for less, and rows of one group are spread")
    func recencyAndSpread() async throws {
        let list = try await rows([
            row("old", group: "one", #"{"kind":"franchise","type":"series","id":1}"#),
            row("new", group: "two", #"{"kind":"franchise","type":"series","id":2}"#),
        ])
        let now = Date()
        let records = [record(1, at: now.addingTimeInterval(-120 * 86_400)), record(2, at: now)]
        #expect(KidsHomeRow.ranked(list, for: records, now: now).map(\.id) == ["new", "old"])

        let filter = #"{"kind":"filter","type":"all","selection":["genre:16"]}"#
        let grouped = try await rows([row("a1", group: "a", filter), row("a2", group: "a", filter),
                                      row("b1", group: "b", filter)])
        #expect(KidsHomeRow.ranked(grouped, for: [record(5, at: now, genres: [16])], now: now).map(\.id)
            == ["a1", "b1", "a2"])
    }

    // MARK: Titles

    @Test("a query row keeps the hits at or over its floor, 40 a page")
    func queryPages() async throws {
        let mock = MockHTTPClient().on("/index/query.json", .json(
            #"{"hits":[\#(cards([1], score: 0.9)),\#(cards([2], score: 0.69)),\#(cards([3], score: 0.5)),\#(cards([4]))]}"#))
        let list = try await rows([row("a", #"{"kind":"query","query":"Moomins","minimum_score":0.69}"#)])
        let pages = list[0].pages(from: atlas(mock))
        #expect(try await pages(1).map(\.tmdbID.rawValue) == [1, 2])
        _ = try await pages(2)
        #expect(mock.requestedURLs.map { $0.contains("skip=0&limit=40") || $0.contains("skip=40&limit=40") } == [true, true])
        #expect(mock.requestedURLs.allSatisfy { $0.contains("maximumAge=7") && $0.contains("unknownRatings=block") })
    }

    @Test("a franchise row pages its members, a filter row sends its selection")
    func franchiseAndFilterPages() async throws {
        let mock = MockHTTPClient()
            .on("/index/franchise/series/4.json",
                .json(#"{"franchise":{"id":"f","name":"F"},"members":[\#(cards(Array(1...30)))]}"#))
            .on("/index/filter/all/titles.json", .json(#"{"titles":[\#(cards([8]))],"total":1,"ignored":[]}"#))
        let list = try await rows([
            row("f", #"{"kind":"franchise","type":"series","id":4}"#),
            row("s", #"{"kind":"filter","type":"all","selection":["decade:1940|1930"]}"#),
        ])
        let franchise = list[0].pages(from: atlas(mock))
        #expect(try await franchise(1).count == 24)
        #expect(try await franchise(2).map(\.tmdbID.rawValue) == Array(25...30))
        #expect(try await franchise(3).isEmpty)
        #expect(try await list[1].pages(from: atlas(mock))(1).map(\.tmdbID.rawValue) == [8])
        #expect(mock.requestedURLs.last?.contains("sel=decade:1930%7C1940&") == true)
    }

    @Test("a row atlas cannot answer is empty; an outage throws and never reads as empty")
    func rowFailures() async throws {
        let list = try await rows([
            row("q", #"{"kind":"query","query":"x","minimum_score":0.5}"#),
            row("f", #"{"kind":"franchise","type":"series","id":4}"#),
            row("s", #"{"kind":"filter","type":"all","selection":["author:Q1"]}"#),
        ])
        for row in list {
            #expect(try await row.pages(from: atlas(MockHTTPClient().setFallback(.status(404))))(1).isEmpty)
            await #expect(throws: AtlasPresentationError.unavailable) {
                _ = try await row.pages(from: atlas(MockHTTPClient().setFallback(.status(503))))(1)
            }
        }
        let older = MockHTTPClient()
            .on("/index/filter/", .json(#"{"titles":[\#(cards([1]))],"total":1,"ignored":["author"]}"#))
        #expect(try await list[2].pages(from: atlas(older))(1).isEmpty, "a selection atlas ignored is not this row's")
    }

    @Test("the billboard is the four leading rows' titles, once each, without the library's own")
    func billboard() async throws {
        let list = try await rows((1...5).map { row("r\($0)", #"{"kind":"franchise","type":"series","id":\#($0)}"#) })
        let mock = MockHTTPClient()
        let members = [1: [10, 11], 2: [11, 12], 4: [13], 5: [14]]
        for (id, titles) in members {
            mock.on("/index/franchise/series/\(id).json",
                    .json(#"{"franchise":{"id":"f","name":"F"},"members":[\#(cards(titles))]}"#))
        }
        mock.on("/index/franchise/series/3.json", .status(503))
        let slides = try await KidsHomeRow.billboard(list, atlas: atlas(mock), owned: [MediaIdentifier(12, .tv)])
        #expect(slides.map(\.tmdbID.rawValue) == [10, 11, 13], "a failed row gives nothing and hides nothing")
        await #expect(throws: AtlasPresentationError.unavailable) {
            _ = try await KidsHomeRow.billboard(list, atlas: atlas(MockHTTPClient().setFallback(.status(503))), owned: [])
        }
    }
}
