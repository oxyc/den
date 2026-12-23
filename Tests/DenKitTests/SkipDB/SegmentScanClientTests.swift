import Foundation
import Testing
@testable import DenKit

/// `SegmentScanClient` over the `MockHTTPClient` seam: the request den-remux receives, and how each answer
/// maps to a status.
@Suite("SegmentScanClient")
struct SegmentScanClientTests {
    @Test("only Hearth can authorize a scan; the retired Scout and Hearth's first-build id cannot")
    func manifestIDs() {
        func manifest(_ id: String, _ capabilities: Set<String>? = nil) -> AddonManifest {
            AddonManifest(id: id, name: id, version: "1", resources: ["stream"], types: [],
                          capabilities: capabilities)
        }
        #expect(SegmentScanClient.acceptsScoutManifest(manifest("com.den.hearth")))
        #expect(!SegmentScanClient.acceptsScoutManifest(manifest("com.den.addon")))
        #expect(!SegmentScanClient.acceptsScoutManifest(manifest("com.den.scout")))
        #expect(!SegmentScanClient.acceptsScoutManifest(manifest("com.den.atlas")))
        #expect(!SegmentScanClient.acceptsScoutManifest(manifest("com.example.streams")))
        // capabilities-v1: a declared list decides; Hearth's own list answers as its id did.
        #expect(SegmentScanClient.acceptsScoutManifest(manifest("com.den.hearth", ["segmentScan", "jobs"])))
        #expect(!SegmentScanClient.acceptsScoutManifest(manifest("com.den.hearth", ["jobs"])))
        #expect(!SegmentScanClient.acceptsScoutManifest(manifest("com.den.atlas", ["dataset"])))
    }

    private let edge = URL(string: "https://edge.example")!
    private let install = "https://scout.example/CONFIGSEGMENT"
    private let imdb = IMDbID("tt0903747")!

    private func scan(_ mock: MockHTTPClient, install: String? = "https://scout.example/CONFIGSEGMENT") async
        -> SegmentScanClient.Status {
        await SegmentScanClient(httpClient: mock, baseURL: edge)
            .scan(imdbID: imdb, season: 2, episode: 5, scoutInstall: install)
    }

    @Test("POSTs the episode and the scout install to den-edge's remux relay")
    func test_scan_requestShape() async throws {
        let mock = MockHTTPClient().on("/remux/segments/scan", .json(#"{"status":"queued"}"#, status: 202))
        _ = await scan(mock)
        let request = try #require(mock.lastRequest)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://edge.example/remux/segments/scan")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try #require(request.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["imdb"] as? String == "tt0903747")
        #expect(json["season"] as? Int == 2)
        #expect(json["episode"] as? Int == 5)
        #expect(json["scout"] as? String == install)
        #expect(json.count == 4)
    }

    @Test("a 202 maps to the status it names", arguments: ["queued", "running", "done", "none"])
    func test_scan_acceptedStatuses(name: String) async {
        let mock = MockHTTPClient().on("/remux/segments/scan", .json(#"{"status":"\#(name)"}"#, status: 202))
        #expect(await scan(mock).rawValue == name)
    }

    @Test("401, 400 and 503 map to their own statuses")
    func test_scan_errorStatuses() async {
        func status(_ code: Int) async -> SegmentScanClient.Status {
            await scan(MockHTTPClient().on("/remux/segments/scan", .json(#"{"status":"busy"}"#, status: code)))
        }
        #expect(await status(401) == .unauthorized)
        #expect(await status(400) == .invalid)
        #expect(await status(503) == .busy)
        #expect(await status(500) == .failed)
    }

    @Test("a transport failure or an unreadable 202 is failed, not a crash")
    func test_scan_failures() async {
        let down = MockHTTPClient().setFallback(.failure(URLError(.notConnectedToInternet)))
        #expect(await scan(down) == .failed)
        let garbled = MockHTTPClient().on("/remux/segments/scan", .json("not json", status: 202))
        #expect(await scan(garbled) == .failed)
    }

    @Test("no scout install sends no request")
    func test_scan_noInstall() async {
        let mock = MockHTTPClient()
        #expect(await scan(mock, install: nil) == .noInstall)
        #expect(await scan(mock, install: "") == .noInstall)
        #expect(mock.requestCount == 0)
    }

    private func scanAhead(_ mock: MockHTTPClient, install: String? = "https://scout.example/CONFIGSEGMENT") async
        -> SegmentScanClient.Status? {
        await SegmentScanClient(httpClient: mock, baseURL: edge)
            .scanAhead(using: SkipDBClient(httpClient: mock, baseURL: edge), imdbID: imdb, season: 2, episode: 5,
                       scoutInstall: install)
    }

    @Test("an episode SkipDB has nothing for is scanned ahead of its play")
    func test_scanAhead_unknownEpisode() async throws {
        let mock = MockHTTPClient()
            .on("/skipdb/", .json(#"{"segments":null}"#))
            .on("/remux/segments/scan", .json(#"{"status":"queued"}"#, status: 202))
        #expect(await scanAhead(mock) == .queued)
        #expect(mock.requestedURLs == ["https://edge.example/skipdb/tt0903747/2/5",
                                       "https://edge.example/remux/segments/scan"])
        let body = try #require(mock.lastRequest?.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["season"] as? Int == 2)
        #expect(json["episode"] as? Int == 5)
    }

    @Test("an episode SkipDB already has the intro and the credits of is not scanned")
    func test_scanAhead_knownEpisode() async {
        let known = #"{"segments":{"intro":{"start_ms":61000,"end_ms":91000},"outro":{"start_ms":2760000,"end_ms":2820000}}}"#
        let mock = MockHTTPClient()
            .on("/skipdb/", .json(known))
            .on("/remux/segments/scan", .json(#"{"status":"queued"}"#, status: 202))
        #expect(await scanAhead(mock) == nil)
        #expect(mock.requestedURLs == ["https://edge.example/skipdb/tt0903747/2/5"])
    }

    @Test("an episode SkipDB knows only the intro of is still scanned, for its credits")
    func test_scanAhead_introOnly() async {
        let introOnly = #"{"segments":{"intro":{"start_ms":61000,"end_ms":91000}}}"#
        let mock = MockHTTPClient()
            .on("/skipdb/", .json(introOnly))
            .on("/remux/segments/scan", .json(#"{"status":"queued"}"#, status: 202))
        #expect(await scanAhead(mock) == .queued)
    }

    @Test("no scout install asks neither SkipDB nor the scanner")
    func test_scanAhead_noInstall() async {
        let mock = MockHTTPClient()
        #expect(await scanAhead(mock, install: nil) == .noInstall)
        #expect(mock.requestCount == 0)
    }

    @Test("the install is the manifest's origin and config segment, without manifest.json")
    func test_installURL() {
        let manifest = URL(string: "https://scout.example:8080/CONFIGSEGMENT/manifest.json")!
        #expect(SegmentScanClient.installURL(fromManifest: manifest) == "https://scout.example:8080/CONFIGSEGMENT")
    }
}
