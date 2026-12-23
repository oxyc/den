import Foundation
import Testing
@testable import DenKit

/// The active profile's policy on every den-atlas request. Each test here fails on the old path, where an atlas
/// request carried no policy at all and a Kid profile was served exactly what Owner is.
@Suite("Atlas access policy")
struct AtlasAccessPolicyTests {
    private let base = URL(string: "https://atlas.example")!
    private let day = ISO8601DateFormatter().date(from: "2026-09-13T12:00:00Z")!
    private let kid = AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block, region: "fi", kidAudience: .child)
    private let teen = AtlasAccessPolicy(maximumAge: 12, unknownRatings: .block, kidAudience: .childOrTeen)

    private func client(_ mock: MockHTTPClient, _ scope: AtlasPolicyScope?) -> AddonClient {
        AddonClient(httpClient: mock, baseURL: base, policy: scope)
    }

    private func query(_ mock: MockHTTPClient) throws -> [String: String] {
        let url = try #require(mock.lastRequest?.url)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - The value

    @Test("an unrestricted policy puts nothing on the wire, so the legacy request and its cache keys are unchanged")
    func unrestrictedIsSilent() {
        #expect(AtlasAccessPolicy.unrestricted.queryItems.isEmpty)
        #expect(AtlasAccessPolicy.unrestricted.cacheIdentity.isEmpty)
        #expect(AtlasAccessPolicy.unrestricted.bodyFields.isEmpty)
        // A region alone is not a restriction: atlas keeps the legacy identity for it too.
        #expect(AtlasAccessPolicy(maximumAge: nil, unknownRatings: .allow, region: "FI").queryItems.isEmpty)
    }

    @Test("a Kid policy names the ceiling, the unknown-rating rule, the region and the audience")
    func kidWire() {
        #expect(kid.queryItems.map { "\($0.name)=\($0.value ?? "")" }
            == ["maximumAge=7", "unknownRatings=block", "region=FI", "kidAudience=child"])
        #expect(teen.queryItems.map(\.name) == ["maximumAge", "unknownRatings", "kidAudience"])
        #expect(teen.queryItems.last?.value == "child-or-teen")
        #expect(kid.bodyFields["maximumAge"] as? Int == 7)
        #expect(kid.bodyFields["kidAudience"] as? String == "child")
    }

    @Test("a ceiling of nil with unknown ratings blocked is still a restriction")
    func unknownOnly() {
        let policy = AtlasAccessPolicy(maximumAge: nil, unknownRatings: .block)
        #expect(policy.isRestricted)
        #expect(policy.queryItems.map(\.name) == ["unknownRatings"])
    }

    @Test("every field is part of the cache identity, and a different policy is a different identity")
    func identities() {
        let identities = [kid, teen, kid.withoutAudienceGate(),
                          AtlasAccessPolicy(maximumAge: 7, unknownRatings: .allow)].map(\.cacheIdentity)
        #expect(Set(identities).count == identities.count)
        #expect(AtlasAccessPolicy(maximumAge: 99, unknownRatings: .block).maximumAge == 18, "clamped to atlas's range")
    }

    // MARK: - Per endpoint

    @Test("catalog and catalog search carry the policy")
    func catalogs() async throws {
        let mock = MockHTTPClient().on("/catalog/", .json(#"{"metas":[]}"#))
        let atlas = client(mock, AtlasPolicyScope(kid))
        _ = try await atlas.catalog(type: .movie, id: "den-popular", country: "FI")
        #expect(try query(mock)["maximumAge"] == "7")
        #expect(try query(mock)["kidAudience"] == "child")
        #expect(mock.lastRequest?.url?.path.hasSuffix("/country=FI.json") == true, "the Stremio extra stays a path segment")
        _ = try await atlas.searchCatalog(type: .tv, id: "den-titles", query: "bluey")
        #expect(try query(mock)["unknownRatings"] == "block")
        #expect(mock.lastRequest?.url?.path.contains("search=bluey") == true)
    }

    @Test("index rows, filter pages, query, facets, similar and suggest carry the policy")
    func indexRoutes() async throws {
        let mock = MockHTTPClient()
            .on("/index/row/", .json(#"{"titles":[],"total":0}"#))
            .on("/index/filter/", .json(#"{"titles":[],"total":0}"#))
            .on("/index/query.json", .json(#"{"hits":[]}"#))
            .on("/index/facets.json", .json(#"{"titles":[]}"#))
            .on("/index/similar/", .json(#"{"ids":[]}"#))
            .on("/index/suggest/", .json(#"{"titles":[],"mixed":[],"total":0}"#))
        let atlas = client(mock, AtlasPolicyScope(teen))
        _ = try await atlas.indexRow(.movie, constraints: [("subgenre", "Heist")])
        #expect(try query(mock)["subgenre"] == "Heist")
        #expect(try query(mock)["maximumAge"] == "12")
        _ = try await atlas.filterTitles(.movie, items: [AtlasFilterItem("genre", "27")])
        #expect(try query(mock)["kidAudience"] == "child-or-teen")
        #expect(mock.lastRequest?.url?.absoluteString.contains("sel=") == true, "the selection is kept")
        _ = try await atlas.indexQueryAnswer("heist")
        #expect(try query(mock)["q"] == "heist")
        #expect(try query(mock)["maximumAge"] == "12")
        _ = try await atlas.indexFacets("80s horror")
        #expect(try query(mock)["unknownRatings"] == "block")
        _ = try await atlas.similar(MediaIdentifier(1, .movie))
        #expect(try query(mock)["kidAudience"] == "child-or-teen")
        _ = try await atlas.suggestions(for: MediaIdentifier(1, .movie))
        #expect(try query(mock)["maximumAge"] == "12")
    }

    @Test("billboard, franchise and versions carry the policy")
    func memberRoutes() async throws {
        let mock = MockHTTPClient()
            .on("/recommend/", .json(#"{"slides":[]}"#))
            .on("/index/franchise/", .json(#"{"franchise":null,"members":[]}"#))
            .on("/index/versions/", .json(#"{"versions":[]}"#))
        let atlas = client(mock, AtlasPolicyScope(kid))
        _ = try await atlas.billboard(.home, day: day)
        #expect(try query(mock)["day"] == "2026-09-13")
        #expect(try query(mock)["region"] == "FI")
        _ = try await atlas.franchise(MediaIdentifier(1, .movie))
        #expect(try query(mock)["maximumAge"] == "7")
        _ = try await atlas.titleVersions(MediaIdentifier(1, .movie))
        #expect(try query(mock)["kidAudience"] == "child")
    }

    @Test("a direct title lookup carries the Kid audience gate and reads Atlas eligibility")
    func titleCarriesAudienceGate() async throws {
        let mock = MockHTTPClient().on("/index/title/", .json(#"{"minimumAge":7,"maturityRatings":[],"eligible":false}"#))
        let answer = try await client(mock, AtlasPolicyScope(kid)).titleMaturity(MediaIdentifier(1, .movie))
        #expect(answer.minimumAge == 7)
        #expect(answer.eligible == false)
        let asked = try query(mock)
        #expect(asked["maximumAge"] == "7")
        #expect(asked["unknownRatings"] == "block")
        #expect(asked["kidAudience"] == "child")
    }

    @Test("a library billboard POST names the policy in its body, beside the rest of the request")
    func recommendBody() async throws {
        let mock = MockHTTPClient().on("/recommend", .json(#"{"slides":[]}"#))
        let request = RecommendRequest(
            surface: .home, now: day, fresh: false, services: [ServicePick](), records: [],
            hide: .init(minYear: nil, genres: [], languages: [], anime: false), lists: [])
        _ = try await client(mock, AtlasPolicyScope(kid)).recommend(request)
        let sent = try #require(mock.lastRequest?.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: sent) as? [String: Any])
        #expect(body["maximumAge"] as? Int == 7)
        #expect(body["unknownRatings"] as? String == "block")
        #expect(body["kidAudience"] as? String == "child")
        #expect(body["surface"] as? String == "home")

        let owner = MockHTTPClient().on("/recommend", .json(#"{"slides":[]}"#))
        _ = try await client(owner, AtlasPolicyScope()).recommend(request)
        let plainData = try #require(owner.lastRequest?.httpBody)
        let plain = try #require(JSONSerialization.jsonObject(with: plainData) as? [String: Any])
        #expect(plain["maximumAge"] == nil && plain["kidAudience"] == nil, "Owner's request is unchanged")
    }

    @Test("pooled suggestions: POST for an unrestricted profile, the policy-filtered per-title GET otherwise")
    func pooledSuggestionsUsePolicyRoute() async throws {
        func card(_ id: Int) -> String { #"{"type":"movie","id":\#(id),"title":"T\#(id)"}"# }
        func ref(_ id: Int) -> String { #"{"type":"movie","id":\#(id)}"# }
        let mock = MockHTTPClient()
            .on("/index/suggest.json", .json(#"{"pooledMixed":[{"type":"movie","id":50}]}"#))
            .on("/index/suggest/movie/1.json", .json(#"{"titles":[\#(card(5)),\#(card(6))],"mixed":[\#(ref(5)),\#(ref(6))],"total":2}"#))
            .on("/index/suggest/movie/2.json", .json(#"{"titles":[\#(card(6)),\#(card(7))],"mixed":[\#(ref(6)),\#(ref(7))],"total":2}"#))
        let seeds = [MediaIdentifier(1, .movie), MediaIdentifier(2, .movie)]

        let open = try await client(mock, AtlasPolicyScope()).pooledSuggestions(seeds: seeds)
        #expect(open == [MediaIdentifier(50, .movie)])
        #expect(mock.lastRequest?.httpMethod == "POST", "unrestricted keeps the pooled POST")

        let before = mock.requestCount
        let restricted = try await client(mock, AtlasPolicyScope(kid)).pooledSuggestions(seeds: seeds)
        #expect(restricted == [5, 6, 7].map { MediaIdentifier($0, .movie) }, "seed order, one layer at a time, no repeats")
        let asked = Array(mock.requestedURLs.dropFirst(before))
        #expect(asked.count == 2 && asked.allSatisfy { $0.contains("/index/suggest/movie/") })
        #expect(asked.allSatisfy { $0.contains("maximumAge=7") && $0.contains("kidAudience=child") },
                "every per-title request carries the policy")
        #expect(!mock.allRequests.dropFirst(before).contains { $0.httpMethod == "POST" })

        // A migrated Owner ceiling is restricted for atlas without being fail-closed: same route, no audience gate.
        let ceiling = AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 12, unknownRatings: .allow))
        let owner = try await client(mock, ceiling).pooledSuggestions(seeds: seeds, excluding: [MediaIdentifier(5, .movie)])
        #expect(owner == [6, 7].map { MediaIdentifier($0, .movie) })
        #expect(mock.requestedURLs.last?.contains("maximumAge=12") == true)
        #expect(mock.requestedURLs.last?.contains("kidAudience") == false)
    }

    @Test("a client without a scope, as every non-atlas addon is built, asks the legacy request")
    func noScope() async throws {
        let mock = MockHTTPClient().on("/catalog/", .json(#"{"metas":[]}"#))
        _ = try await client(mock, nil).catalog(type: .movie, id: "x")
        #expect(mock.lastRequest?.url?.query == nil)
    }

    // MARK: - A switch

    @Test("a profile switch changes the very next request, with no client rebuilt")
    func switchChangesNextRequest() async throws {
        let mock = MockHTTPClient().on("/index/row/", .json(#"{"titles":[],"total":0}"#))
        let scope = AtlasPolicyScope()
        let atlas = client(mock, scope)
        _ = try await atlas.indexRow(.movie, constraints: [])
        #expect(try query(mock)["maximumAge"] == nil)
        scope.set(kid)
        _ = try await atlas.indexRow(.movie, constraints: [])
        #expect(try query(mock)["maximumAge"] == "7")
        scope.set(.unrestricted)
        _ = try await atlas.indexRow(.movie, constraints: [])
        #expect(try query(mock)["maximumAge"] == nil)
    }

    @Test("a franchise remembered under Kid's policy is not replayed to Owner")
    func franchiseMemoIsPolicyScoped() async {
        let kidBody = #"{"franchise":{"id":"f","name":"F"},"members":[{"type":"movie","id":2,"title":"Kid film"}]}"#
        let allBody = #"{"franchise":{"id":"f","name":"F"},"members":[{"type":"movie","id":2,"title":"Kid film"},"#
            + #"{"type":"movie","id":3,"title":"Adult film"}]}"#
        let mock = MockHTTPClient()
            .on("maximumAge=7", .json(kidBody))
            .on("/index/franchise/", .json(allBody))
        let scope = AtlasPolicyScope(kid)
        let atlas = AtlasIndex(httpClient: mock, baseURL: base, policy: scope)
        let title = MediaIdentifier(1, .movie)
        #expect(await atlas.franchise(for: title)?.members.map(\.title) == ["Kid film"])
        scope.set(.unrestricted)
        #expect(await atlas.franchise(for: title)?.members.map(\.title) == ["Kid film", "Adult film"])
        scope.set(kid)
        #expect(await atlas.franchise(for: title)?.members.count == 1)
        #expect(mock.requestCount == 2, "each policy is asked once, then remembered under its own key")
    }

    @Test("a cache keyed on the URL never holds one policy's answer under another's")
    func httpCacheKeysDiffer() async throws {
        let mock = MockHTTPClient().on("/index/row/", .json(#"{"titles":[],"total":0}"#))
        let scope = AtlasPolicyScope()
        let atlas = client(mock, scope)
        _ = try await atlas.indexRow(.movie, constraints: [("subgenre", "Heist")])
        let owner = try #require(mock.lastRequest?.url?.absoluteString)
        scope.set(kid)
        _ = try await atlas.indexRow(.movie, constraints: [("subgenre", "Heist")])
        let restricted = try #require(mock.lastRequest?.url?.absoluteString)
        #expect(owner != restricted)
        #expect(CachingHTTPClient.cacheKey(for: URL(string: owner)!) != CachingHTTPClient.cacheKey(for: URL(string: restricted)!))
    }

    // MARK: - Evidence

    @Test("an atlas that cannot answer is no evidence, never an unrated title")
    func evidenceIsNilWhenAtlasFails() async {
        let down = MockHTTPClient().setFallback(.status(503))
        let atlas = AtlasIndex(httpClient: down, baseURL: base, policy: AtlasPolicyScope(kid))
        #expect(await atlas.maturityEvidence(for: MediaIdentifier(1, .movie)) == nil)
        // The presentation-only lookup keeps its old, quiet answer.
        #expect(await atlas.maturity(for: MediaIdentifier(1, .movie)).minimumAge == nil)
        let up = MockHTTPClient().on("/index/title/", .json(#"{"minimumAge":null,"maturityRatings":[]}"#))
        let known = AtlasIndex(httpClient: up, baseURL: base, policy: AtlasPolicyScope(kid))
        let evidence = await known.maturityEvidence(for: MediaIdentifier(1, .movie))
        #expect(evidence != nil && evidence?.minimumAge == nil, "a real answer of 'unrated' is evidence")
    }

    @Test("atlas's own title catalogue is searched under the policy and returns TMDB ids")
    func titleSearch() async {
        let mock = MockHTTPClient().on("/catalog/movie/den-titles/", .json(#"{"metas":[{"moviedb_id":7,"name":"A","type":"movie"}]}"#))
            .on("/catalog/series/den-titles/", .json(#"{"metas":[{"moviedb_id":8,"name":"B","type":"series"}]}"#))
        let atlas = AtlasIndex(httpClient: mock, baseURL: base, policy: AtlasPolicyScope(kid))
        let ids = await atlas.titleSearch("bluey")
        #expect(ids == [MediaIdentifier(7, .movie), MediaIdentifier(8, .tv)])
        #expect(mock.requestedURLs.allSatisfy { $0.contains("maximumAge=7") && $0.contains("kidAudience=child") })
    }

    // MARK: - Fallbacks that cannot be checked

    @Test("a restricted browse does not continue on TMDB discover when atlas has nothing")
    func filterFeedDoesNotFallBack() async throws {
        let mock = MockHTTPClient().on("/index/filter/", .json(#"{"titles":[],"total":0}"#))
        let fallback = FallbackCounter()
        let restricted = AtlasFilterFeed(
            query: DiscoverQuery(mediaType: .movie, genres: [27]),
            atlas: AtlasIndex(httpClient: mock, baseURL: base, policy: AtlasPolicyScope(kid))) { _, _ in
            fallback.hit(); return []
        }
        _ = try await restricted.page(1)
        #expect(fallback.calls == 0)

        let open = AtlasFilterFeed(
            query: DiscoverQuery(mediaType: .movie, genres: [27]),
            atlas: AtlasIndex(httpClient: mock, baseURL: base, policy: AtlasPolicyScope())) { _, _ in
            fallback.hit(); return []
        }
        _ = try await open.page(1)
        #expect(fallback.calls == 1, "Owner still falls back, as before")

        // A migrated ceiling that admits unrated titles is restricted for atlas but not fail-closed: it keeps TMDB.
        let ceiling = AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 12, unknownRatings: .allow))
        let lenient = AtlasFilterFeed(
            query: DiscoverQuery(mediaType: .movie, genres: [27]),
            atlas: AtlasIndex(httpClient: mock, baseURL: base, policy: ceiling)) { _, _ in
            fallback.hit(); return []
        }
        _ = try await lenient.page(1)
        #expect(fallback.calls == 2, "an Owner's ceiling keeps today's fallback")
        #expect(ceiling.current.queryItems.contains { $0.name == "maximumAge" })
    }

    @Test("only unknownRatings: block fails closed")
    func failsClosedFollowsUnknownRatings() {
        #expect(kid.failsClosed && teen.failsClosed)
        #expect(!AtlasAccessPolicy(maximumAge: 12, unknownRatings: .allow).failsClosed)
        #expect(!AtlasAccessPolicy.unrestricted.failsClosed)
        #expect(AtlasAccessPolicy(maximumAge: nil, unknownRatings: .block).failsClosed)
    }

    @Test("a recommendation pipeline withholds every tier from a restricted profile")
    func recoIsGated() async throws {
        let allowed = Locked(true)
        let pipeline = RecoPipeline([StubReco()], isPermitted: { allowed.value })
        #expect(try await pipeline.recommendations(for: MediaIdentifier(1, .movie)).count == 1)
        allowed.value = false
        #expect(try await pipeline.recommendations(for: MediaIdentifier(1, .movie)).isEmpty)
        #expect(try await pipeline.youMightAlsoLike(seeds: [MediaIdentifier(1, .movie)]).isEmpty)
    }
}

private final class FallbackCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    var calls: Int { lock.withLock { total } }
    func hit() { lock.withLock { total += 1 } }
}

private final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private struct StubReco: RecoProvider {
    let tier: RecoTier = .tmdb
    let servesSeeds = true
    func isAvailable() async -> Bool { true }
    func recommendations(for seed: MediaIdentifier, excluding: Set<MediaIdentifier>, limit: Int) async throws -> [MediaItem] {
        [MediaItem(identifier: MediaIdentifier(9, .movie), title: "T", overview: "", posterPath: "/p.jpg",
                   backdropPath: nil, voteAverage: 0, releaseDate: nil)]
    }
}
