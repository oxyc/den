import Foundation
import Testing
@testable import DenKit

@Suite("Hearth read browsing")
struct HearthReadBrowserTests {
    private static let first = "addon:11111111111111111111111111111111"
    private static let second = "addon:22222222222222222222222222222222"

    /// Answers each base and catalog by its path and the catalog id in the body, and records the catalogs asked.
    private final class ReadServer: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var askedCatalogs: [String] = []

        var catalogsAsked: [String] { lock.withLock { askedCatalogs } }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            guard let url = request.url else { throw URLError(.badURL) }
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            let (status, json) = answer(path: url.path, body: body)
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                 headerFields: ["Content-Type": "application/json"]) else {
                throw URLError(.badServerResponse)
            }
            return (Data(json.utf8), response)
        }

        private func answer(path: String, body: String) -> (Int, String) {
            if path.hasSuffix("/read/catalog") {
                let id = ["empty", "needs", "hits", "late"].first { body.contains("\"catalogId\":\"\($0)\"") } ?? "?"
                lock.withLock { askedCatalogs.append(id) }
                return (200, items(id))
            }
            switch path {
            case "/den/a/read/addons": return (200, addons(HearthReadBrowserTests.first, catalogs: ["empty", "needs", "hits"]))
            case "/den/b/read/addons": return (426, "{}")
            case "/den/c/read/addons": return (500, "{}")
            case "/den/d/read/addons": return (200, addons(HearthReadBrowserTests.second, catalogs: ["late"]))
            default: return (404, "{}")
            }
        }

        private func addons(_ authority: String, catalogs: [String]) -> String {
            let entries = catalogs.map { id in
                let extras = id == "needs" ? #"[{"name":"genre","required":true}]"# : "[]"
                return #"{"type":"movie","id":"\#(id)","name":"\#(id)","extras":\#(extras)}"#
            }
            return #"{"addons":[{"authority":"\#(authority)","manifestId":"org.fixture","manifestVersion":"1.0.0","#
                + #""name":"Fixture","catalogs":[\#(entries.joined(separator: ","))],"resources":[]}]}"#
        }

        private func items(_ catalogID: String) -> String {
            guard catalogID == "hits" || catalogID == "late" else { return #"{"items":[]}"# }
            let authority = catalogID == "hits" ? HearthReadBrowserTests.first : HearthReadBrowserTests.second
            return #"{"items":[{"identity":{"namespace":"\#(authority)","type":"movie","id":"\#(catalogID)-1"},"#
                + #""name":"Title"}]}"#
        }
    }

    @Test("shelves keep base, add-on and catalog order; empty, unopenable and failed ones are left out")
    func discoverKeepsOrderAndSkips() async throws {
        let server = ReadServer()
        let browser = HearthReadBrowser(
            product: .appleTV, http: server,
            context: HearthReadProjectionContext(
                interfaceLocale: "en-US", profileID: "owner",
                contentPolicy: .init(maximumAge: nil, unknownRatings: .allow, revision: "r1")
            )
        )
        let bases = ["a", "b", "c", "d"].map { URL(string: "https://hearth.example/den/\($0)")! }

        let found = await browser.discover(bases: bases)

        #expect(found.addons.map(\.addon.authority) == [Self.first, Self.second])
        #expect(found.addons.map(\.baseURL) == [bases[0], bases[3]])
        #expect(found.shelves.map(\.catalog.catalogID) == ["hits", "late"])
        #expect(found.shelves.map(\.baseURL) == [bases[0], bases[3]])
        #expect(found.updateRequired, "a base answering 426 asks for a client update")
        #expect(!server.catalogsAsked.contains("needs"), "a catalog with a required extra unset is never asked")
        #expect(Set(server.catalogsAsked) == ["empty", "hits", "late"])
    }
}
