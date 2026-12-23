@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Testing

@Suite("Mobile service semantic headings")
struct MobileServiceHeadingTests {
    @Test("known headings localize after semantic service-context transformation")
    func localizedContextTransform() {
        let semantic = MobileServiceAddonRow(
            id: "atlas:popular", sourceTitle: "Mutable legacy copy", heading: ShelfHeading(
                id: "atlas.catalog.popular_on", arguments: ["service": "Netflix"],
                fallback: "Popular on Netflix"
            ), mediaType: .movie, items: [], order: 0, pageSize: 20, canLoadMore: true
        )
        let all = MobileServiceChannelPresentation.addonTitle(semantic, type: .movie, namesType: true)
        #expect(all.args["service"] == "Netflix")
        #expect(all.args["elides_service"] == "true")
        #expect(all.args["names_media_type"] == "true")
        #expect(all.fallback == "Popular Movies")
        #expect(MobileMediaRail.headingText(all, locale: Locale(identifier: "en")) == "Popular Movies")
        #expect(MobileMediaRail.headingText(all, locale: Locale(identifier: "es"))
                == "Películas de lo más popular")
        #expect(MobileMediaRail.headingText(all, locale: Locale(identifier: "sv")) == "Filmer: Populärt")

        let oneType = MobileServiceChannelPresentation.addonTitle(semantic, type: .movie, namesType: false)
        #expect(oneType.fallback == "Popular")
        #expect(MobileMediaRail.headingText(oneType, locale: Locale(identifier: "es")) == "Lo más popular")
        let seriesRow = MobileServiceAddonRow(
            id: semantic.id, sourceTitle: semantic.sourceTitle, heading: semantic.heading,
            mediaType: .tv, items: [], order: 0, pageSize: 20, canLoadMore: true
        )
        let series = MobileServiceChannelPresentation.addonTitle(seriesRow, type: .tv, namesType: true)
        #expect(MobileMediaRail.headingText(series, locale: Locale(identifier: "sv")) == "Serier: Populärt")
        let seriesOnly = MobileServiceChannelPresentation.addonTitle(seriesRow, type: .tv, namesType: false)
        #expect(MobileMediaRail.headingText(seriesOnly, locale: Locale(identifier: "en")) == "Popular")
    }

    @Test("unknown, absent and malformed-known headings keep their whole fallback")
    func wholeFallbacks() {
        let unknown = ShelfHeading(id: "future.catalog.rank", fallback: "Producer fallback")
        let unknownRow = MobileServiceAddonRow(
            id: "future", sourceTitle: "Legacy must not replace it", heading: unknown,
            mediaType: .movie, items: [], order: 0, pageSize: 20, canLoadMore: false
        )
        #expect(MobileServiceChannelPresentation.addonTitle(
            unknownRow, type: .movie, namesType: true
        ) == unknown)
        let legacy = MobileServiceAddonRow(
            id: "legacy", sourceTitle: "Popular on Netflix", mediaType: .movie,
            items: [], order: 0, pageSize: 20, canLoadMore: false
        )
        let legacyHeading = MobileServiceChannelPresentation.addonTitle(legacy, type: .movie, namesType: true)
        #expect(legacyHeading.id == "den.verbatim")
        #expect(legacyHeading.fallback == "Popular on Netflix")

        let malformed = MobileServiceAddonRow(
            id: "malformed", sourceTitle: "Legacy name", heading: ShelfHeading(
                id: "atlas.catalog.popular_on", fallback: "Whole producer fallback"
            ), mediaType: .movie, items: [], order: 0, pageSize: 20, canLoadMore: false
        )
        #expect(MobileServiceChannelPresentation.addonTitle(
            malformed, type: .movie, namesType: true
        ).fallback == "Whole producer fallback")
    }

    @Test("the production manifest path preserves semantic and legacy headings through paging")
    func productionManifestBoundary() async throws {
        let http = MobileServiceHeadingHTTP()
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: http, metadataHTTP: http, manifestHTTP: http
        )

        let rows = await bridge.serviceRows(
            serviceID: 8, mediaTypes: [.movie], country: "FI",
            authorizedManifests: [MobileServiceHeadingHTTP.manifest]
        )
        #expect(rows.map(\.sourceTitle) == ["Popular on Netflix", "Future row", "Malformed fallback"])
        #expect(rows[0].heading?.id == "atlas.catalog.popular_on")
        #expect(rows[0].heading?.args["service"] == "Netflix")
        #expect(rows[1].heading?.id == "future.catalog.rank")
        #expect(rows[1].heading?.fallback == "Producer fallback")
        #expect(rows[2].heading == nil)
        #expect(rows[2].sourceTitle == "Malformed fallback")

        let next = await bridge.serviceRowPage(
            rowID: rows[0].id, page: 2, pageSize: rows[0].pageSize, country: "FI",
            authorizedManifests: [MobileServiceHeadingHTTP.manifest]
        )
        #expect(next.map(\.title) == ["Page 2"])
        #expect(rows[0].heading?.id == "atlas.catalog.popular_on",
                "paging appends items without replacing the row heading")
        let counts = await http.counts()
        #expect(counts.manifest == 1, "paging reuses the registry manifest instead of adding a request")
        #expect(counts.catalog == 4)
    }

    @Test("a catalog that fails contributes no row and says so in the log")
    func failedCatalogIsLogged() async {
        let http = MobileServiceHeadingHTTP(failsCatalogs: true)
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: http, metadataHTTP: http, manifestHTTP: http
        )

        let rows = await bridge.serviceRows(
            serviceID: 8, mediaTypes: [.movie], country: "FI",
            authorizedManifests: [MobileServiceHeadingHTTP.manifest]
        )
        let logged = DenLog.sharedRingBuffer.snapshot().filter { $0.level == .error }.map(\.message)

        #expect(rows.isEmpty)
        #expect(logged.contains { $0.contains("catalog movie:valid from org.example.catalog failed") })
    }

    @Test("cancelling service replacement cannot publish a held heading")
    func cancelledReplacement() async {
        let http = MobileServiceHeadingHTTP(holdsCatalogs: true)
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: http, metadataHTTP: http, manifestHTTP: http
        )
        let request = Task {
            await bridge.serviceRows(
                serviceID: 8, mediaTypes: [.movie], country: "FI",
                authorizedManifests: [MobileServiceHeadingHTTP.manifest]
            )
        }
        await http.waitUntilHeld()
        request.cancel()

        let rows = await request.value
        #expect(rows.isEmpty)
        #expect(await http.cancelledCatalogs() > 0,
                "profile/context replacement cancellation must retire the held catalog result")
    }
}

private actor MobileServiceHeadingHTTP: HTTPClient {
    struct Counts: Sendable {
        let manifest: Int
        let catalog: Int
    }

    static let manifest = URL(string: "https://mobile-heading.example/manifest.json")!
    private let holdsCatalogs: Bool
    private let failsCatalogs: Bool
    private var manifestRequests = 0
    private var catalogRequests = 0
    private var held = false
    private var cancellations = 0

    init(holdsCatalogs: Bool = false, failsCatalogs: Bool = false) {
        self.holdsCatalogs = holdsCatalogs
        self.failsCatalogs = failsCatalogs
    }

    func counts() -> Counts { Counts(manifest: manifestRequests, catalog: catalogRequests) }
    func cancelledCatalogs() -> Int { cancellations }
    func waitUntilHeld() async { while !held { await Task.yield() } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        if url.path.hasSuffix("/manifest.json") {
            manifestRequests += 1
            return response(url, body: Self.manifestBody)
        }
        guard url.path.contains("/catalog/movie/") else { throw URLError(.unsupportedURL) }
        catalogRequests += 1
        if failsCatalogs { throw URLError(.badServerResponse) }
        if holdsCatalogs {
            held = true
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                cancellations += 1
                throw error
            }
        }
        let title = url.path.contains("skip=1") ? "Page 2" : "Page 1"
        return response(url, body: #"{"metas":[{"id":"tt1","moviedb_id":1,"type":"movie","name":"\#(title)"}]}"#)
    }

    private func response(_ url: URL, body: String) -> (Data, HTTPURLResponse) {
        (Data(body.utf8), HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!)
    }

    private static let manifestBody = #"""
    {"id":"org.example.catalog","resources":["catalog"],"types":["movie"],"catalogs":[
      {"type":"movie","id":"valid","name":"Popular on Netflix","denProviderIds":[8],
       "extra":[{"name":"skip"}],"heading":{"id":"atlas.catalog.popular_on","args":{"service":"Netflix"},"fallback":"Popular on Netflix"}},
      {"type":"movie","id":"future","name":"Future row","denProviderIds":[8],
       "heading":{"id":"future.catalog.rank","args":{},"fallback":"Producer fallback"}},
      {"type":"movie","id":"malformed","name":"Malformed fallback","denProviderIds":[8],
       "heading":{"id":"shelf.watchlist","args":{},"fallback":"Watchlist","locale":"sv"}}
    ]}
    """#
}
