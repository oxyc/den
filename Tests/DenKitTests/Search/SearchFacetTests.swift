import Foundation
import Synchronization
import Testing
@testable import DenKit

/// The facet catalog and browse both apps share: one catalog, one selection rule, and a feed that keeps paging.
@Suite("SearchFacet")
struct SearchFacetTests {
    private let base = URL(string: "https://atlas.example")!

    private static func page(_ ids: [Int]) -> String {
        let titles = ids.map {
            #"{"type":"movie","id":\#($0),"title":"Atlas \#($0)","year":1984,"genreIds":[27],"primaryGenre":"Horror"}"#
        }
        return #"{"titles":[\#(titles.joined(separator: ","))],"total":400,"order":"abc","ignored":[],"coverage":{}}"#
    }

    private func facet(_ id: String, mediaType: MediaType? = nil) throws -> SearchFacet {
        try #require(SearchFacet.catalog(mediaType: mediaType).first { $0.id == id })
    }

    @Test("the catalog has every family, one id scheme and single-valued languages")
    func catalogShape() throws {
        let catalog = SearchFacet.catalog(mediaType: nil, now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(Set(catalog.map(\.group)) == Set(SearchFacet.Group.allCases))
        #expect(Set(catalog.map(\.id)).count == catalog.count)
        #expect(catalog.filter { $0.group == .language }.map(\.id).prefix(2) == ["language-en", "language-es"])
        #expect(catalog.contains { $0.id == "language-nl" } && catalog.contains { $0.id == "language-tr" })
        #expect(catalog.first { $0.group == .decade }?.id == "decade-2020")
    }

    @Test("a hidden genre is left out; All adds the series twin to a genre, a single type does not")
    func genresFollowScopeAndHiding() throws {
        #expect(!SearchFacet.catalog(mediaType: nil, hiddenGenres: [27]).contains { $0.id == "genre-27" })
        let twinned = try #require(SearchFacet.catalog(mediaType: nil).first {
            $0.group == .genre && $0.filterItems.count == 2
        })
        #expect(try facet(twinned.id, mediaType: .movie).filterItems == [twinned.filterItems[0]])
    }

    @Test("moods, recipes and genres stack; every other group keeps its latest pick")
    func toggling() throws {
        var selected: [SearchFacet] = []
        for id in ["mood-cozy", "mood-quirky-offbeat", "genre-27", "language-en", "language-fi",
                   "decade-1980", "decade-1990"] {
            selected = SearchFacet.toggled(try facet(id), in: selected)
        }
        #expect(selected.map(\.id) == ["mood-cozy", "mood-quirky-offbeat", "genre-27", "language-fi", "decade-1990"])
        selected = SearchFacet.toggled(try facet("mood-cozy"), in: selected)
        #expect(!selected.map(\.id).contains("mood-cozy"))
    }

    @Test("languages and countries are named by the locale, the rest by the app's strings")
    func displayLabels() throws {
        let finnish = Locale(identifier: "fi")
        #expect(try facet("language-sv").displayLabel(locale: finnish) { "x:" + $0 } == "ruotsi")
        #expect(try facet("country-FI").displayLabel(locale: finnish) { "x:" + $0 } == "Suomi")
        #expect(try facet("mood-cozy").displayLabel(locale: finnish) { "x:" + $0 } == "x:Cozy")
    }

    private final class Capture: LogSink, @unchecked Sendable {
        private let storage = Mutex<[String]>([])
        func write(_ event: LogEvent) { storage.withLock { $0.append(event.message) } }
        var messages: [String] { storage.withLock { $0 } }
    }

    private struct Hostile: Error, CustomStringConvertible {
        let description = "https://private-provider.example:8443/INSTALL_SECRET/index/filter PRIVATE_ERROR"
    }

    @Test("a failing page logs a closed category, never the error's text, host or URL")
    func pageFailureLogsNoSecrets() {
        let secretURL = URL(string: "https://private-provider.example:8443/INSTALL_SECRET/index/filter")!
        let errors: [any Error] = [
            Hostile(),
            URLError(.cannotFindHost, userInfo: [NSURLErrorFailingURLErrorKey: secretURL,
                                                  NSLocalizedDescriptionKey: "PRIVATE_ERROR \(secretURL)"]),
            AddonError.transport("PRIVATE_ERROR \(secretURL)"),
            AtlasFilterFeedError.atlas(.transport("PRIVATE_ERROR \(secretURL)")),
            AtlasFilterFeedError.selectionUnsupported(["INSTALL_SECRET"]),
            AddonError.http(503),
        ]
        let capture = Capture()
        let log = DenLog(sinks: [capture], minLevel: .debug)
        for (index, error) in errors.enumerated() { SearchFacet.logPageFailure(error, page: index + 1, log: log) }
        log.flush()
        #expect(capture.messages == [
            "search facet page 1 failed: Hostile", "search facet page 2 failed: dns",
            "search facet page 3 failed: addon-transport", "search facet page 4 failed: addon-transport",
            "search facet page 5 failed: unsupported", "search facet page 6 failed: http-503",
        ])
        let joined = capture.messages.joined(separator: "\n")
        for value in ["private-provider", "8443", "INSTALL_SECRET", "PRIVATE_ERROR"] {
            #expect(!joined.contains(value), "leaked \(value)")
        }
    }

    @Test("a facet with more than 100 matches keeps returning pages; atlas's last page ends it")
    func feedPagesPastOneHundred() async throws {
        let mock = MockHTTPClient()
        var responses = (0..<6).map { index -> MockHTTPClient.Stub in
            .json(Self.page(Array((index * 24 + 1)...((index + 1) * 24))))
        }
        responses.append(.json(Self.page([])))
        mock.onSequence("/index/filter/", responses)
        let feed = SearchFacet.feed(
            [try facet("genre-27")], mediaType: nil, atlas: AtlasIndex(httpClient: mock, baseURL: base),
            restrictsToEligible: false, fallback: { _, _ in Issue.record("TMDB asked"); return [] }
        )
        var total = 0
        for page in 1...6 { total += try await feed.page(page).count }
        #expect(total == 144, "more than the 100 the iPhone used to stop at")
        #expect(try await feed.page(7).isEmpty)
    }

    @Test("a single-type selection TMDB can express falls back to discover; a mood is Atlas's alone")
    func feedBackends() async throws {
        let asked = Mutex<[DiscoverQuery]>([])
        let fallback: AtlasFilterFeed.Fallback = { query, _ in asked.withLock { $0.append(query) }; return [] }

        let missing = MockHTTPClient().on("/index/filter/", .status(404))
        let expressible = SearchFacet.feed(
            [try facet("language-ko", mediaType: .movie), try facet("decade-1980", mediaType: .movie)],
            mediaType: .movie, atlas: AtlasIndex(httpClient: missing, baseURL: base),
            restrictsToEligible: false, fallback: fallback
        )
        _ = try await expressible.page(1)
        #expect(asked.withLock { $0 }.first?.originalLanguage == "ko")
        #expect(asked.withLock { $0 }.first?.releaseDateGte == "1980-01-01")

        asked.withLock { $0 = [] }
        let mood = SearchFacet.feed(
            [try facet("mood-cozy", mediaType: .movie)], mediaType: .movie,
            atlas: AtlasIndex(httpClient: missing, baseURL: base), restrictsToEligible: false, fallback: fallback
        )
        await #expect(throws: AtlasFilterFeedError.self) { try await mood.page(1) }
        #expect(asked.withLock { $0 }.isEmpty)
    }
}
