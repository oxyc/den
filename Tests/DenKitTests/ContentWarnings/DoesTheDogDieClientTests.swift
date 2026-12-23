import CryptoKit
import Foundation
import Testing
@testable import DenKit

@Suite("DoesTheDogDie content warnings, through den-edge")
struct DoesTheDogDieClientTests {
    private let oldYeller = IMDbID("tt0050798")!
    private let edge = URL(string: "http://edge.test:8094")!
    private let kept = Data(#"""
        {"id":10752,"warnings":[
          {"id":153,"name":"a dog dies","category":"Animal Death","spoiler":false,"yes":57,"no":3},
          {"id":9,"name":"a child dies","category":"Death","spoiler":true,"yes":190,"no":6},
          {"id":4,"name":"someone cries","category":null,"spoiler":false,"yes":5,"no":40}
        ]}
        """#.utf8)

    @Test("decodes den-edge's kept title, and confirmed() is consensus + spoiler-safe")
    func test_warnings_decodeAndCurate() async throws {
        let mock = MockHTTPClient().on("/warnings/imdb/tt0050798", .ok(kept))
        let w = try await DoesTheDogDieClient(httpClient: mock, baseURL: edge).warnings(imdb: oldYeller)
        #expect(w.dddMediaID == 10752)
        #expect(w.all.count == 3)
        #expect(w.confirmed().map(\.displayName) == ["a dog dies"])
        #expect(w.confirmed().first?.category == "Animal Death")
        #expect(w.confirmed(includeSpoilers: true).map(\.displayName) == ["a child dies", "a dog dies"])
    }

    @Test("confirmed() shows a repeated warning once, at its most-voted entry")
    func test_warnings_dedupeByName() {
        func warning(_ id: Int, _ name: String, yes: Int) -> ContentWarning {
            ContentWarning(id: id, topic: name, summary: name, category: "Death", yes: yes, no: 0, isSpoiler: false)
        }
        let w = ContentWarnings(dddMediaID: 1, all: [
            warning(1, "a child dies", yes: 4), warning(2, "A Child Dies", yes: 30),
            warning(3, "a dog dies", yes: 9), warning(4, "a child dies", yes: 12),
        ])
        #expect(w.confirmed().map(\.id) == [2, 3])
    }

    @Test("sends this TV's key and its library membership only when it has them")
    func test_warnings_requestShape() async throws {
        let mock = MockHTTPClient().on("/warnings/imdb/", .ok(kept))
        _ = try await DoesTheDogDieClient(httpClient: mock, baseURL: edge).warnings(imdb: oldYeller)
        let bare = try #require(mock.lastRequest)
        #expect(bare.url?.absoluteString == "http://edge.test:8094/warnings/imdb/tt0050798")
        #expect(bare.value(forHTTPHeaderField: "X-API-KEY") == nil)
        #expect(bare.value(forHTTPHeaderField: "x-den-library-member") == nil)

        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(size: .bits256))
        _ = try await DoesTheDogDieClient(httpClient: mock, baseURL: edge, apiKey: { "ddd-key" }, member: { keys })
            .warnings(imdb: oldYeller)
        let full = try #require(mock.lastRequest)
        #expect(full.value(forHTTPHeaderField: "X-API-KEY") == "ddd-key")
        #expect(full.value(forHTTPHeaderField: "x-den-library-member") == "\(keys.id):\(keys.member)")
    }

    @Test("nothing kept, and nobody asking who may look it up → .notFound")
    func test_warnings_notFound() async throws {
        let mock = MockHTTPClient().on("/warnings/imdb/", .status(404, body: Data(#"{"error":"not_cached"}"#.utf8)))
        await #expect(throws: DoesTheDogDieError.notFound) {
            _ = try await DoesTheDogDieClient(httpClient: mock, baseURL: edge).warnings(imdb: oldYeller)
        }
    }

    @Test("a key check is den-edge's /warnings/check with the key; a refusal is .http(401)")
    func test_check() async throws {
        let good = MockHTTPClient().on("/warnings/check", .status(204))
        try await DoesTheDogDieClient(httpClient: good, baseURL: edge).check(key: "ddd-key")
        #expect(good.lastRequest?.value(forHTTPHeaderField: "X-API-KEY") == "ddd-key")

        let bad = MockHTTPClient().on("/warnings/check", .status(401))
        await #expect(throws: DoesTheDogDieError.http(401)) {
            try await DoesTheDogDieClient(httpClient: bad, baseURL: edge).check(key: "nope")
        }
    }

    @Test("the client keeps no cache of its own: den-edge's max-age, in the HTTP cache beneath, decides")
    func test_warnings_noOwnCache() async throws {
        let mock = MockHTTPClient().on("/warnings/imdb/", .ok(kept))
        let c = DoesTheDogDieClient(httpClient: mock, baseURL: edge)
        _ = try await c.warnings(imdb: oldYeller)
        _ = try await c.warnings(imdb: oldYeller)
        #expect(mock.requestCount == 2)
    }

    @Test("a kept title and a known-absent 404 are served from the disk cache for their max-age")
    func test_warnings_keptByHeaders() async throws {
        func cached(_ mock: MockHTTPClient) -> DoesTheDogDieClient {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("den-warnings-\(UUID().uuidString)")
            return DoesTheDogDieClient(httpClient: CachingHTTPClient(wrapping: mock, store: DiskCacheStore(directory: dir),
                                                                     ttl: 86_400), baseURL: edge)
        }
        let title = MockHTTPClient().on("/warnings/imdb/", MockHTTPClient.Stub.ok(kept).with(headers: ["Cache-Control": "max-age=3600"]))
        let keptClient = cached(title)
        _ = try await keptClient.warnings(imdb: oldYeller)
        #expect(try await keptClient.warnings(imdb: oldYeller).dddMediaID == 10752)
        #expect(title.requestCount == 1)

        let absent = MockHTTPClient().on("/warnings/imdb/", MockHTTPClient.Stub.status(404, body: Data(#"{"error":"not_found"}"#.utf8))
            .with(headers: ["Cache-Control": "public, max-age=3600"]))
        let absentClient = cached(absent)
        for _ in 0..<2 {
            await #expect(throws: DoesTheDogDieError.notFound) { _ = try await absentClient.warnings(imdb: oldYeller) }
        }
        #expect(absent.requestCount == 1)
    }
}
