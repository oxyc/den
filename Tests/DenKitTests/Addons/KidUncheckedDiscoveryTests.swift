import Foundation
import Testing
@testable import DenKit

/// Every Kid audience policy hides discovery that carries no maturity evidence, whatever its unknown-rating setting:
/// an unrated row is not evidence the title suits the Kid. A Kid with `unknownRatings: allow` used to reach TMDB lists.
@Suite("Kid unchecked discovery")
struct KidUncheckedDiscoveryTests {
    private let base = URL(string: "https://atlas.example")!
    private let kidPolicies: [AtlasAccessPolicy] = [
        AtlasAccessPolicy(maximumAge: 7, unknownRatings: .allow, kidAudience: .child),
        AtlasAccessPolicy(maximumAge: 12, unknownRatings: .allow, kidAudience: .childOrTeen),
        AtlasAccessPolicy(maximumAge: nil, unknownRatings: .allow, kidAudience: .childOrTeen),
        AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block, kidAudience: .child),
    ]

    @Test("every Kid audience policy fails closed, a non-Kid policy that allows unrated titles does not")
    func failsClosedForEveryKid() {
        for policy in kidPolicies { #expect(policy.failsClosed, "\(policy)") }
        #expect(!AtlasAccessPolicy(maximumAge: 12, unknownRatings: .allow).failsClosed)
        #expect(!AtlasAccessPolicy.unrestricted.failsClosed)
    }

    @Test("a Kid browse never continues on TMDB discover, with unrated titles allowed or not")
    func browseDoesNotFallBack() async throws {
        let mock = MockHTTPClient().on("/index/filter/", .json(#"{"titles":[],"total":0}"#))
        for policy in kidPolicies {
            let fallback = Counter()
            let feed = AtlasFilterFeed(
                query: DiscoverQuery(mediaType: .movie, genres: [27]),
                atlas: AtlasIndex(httpClient: mock, baseURL: base, policy: AtlasPolicyScope(policy))) { _, _ in
                fallback.hit(); return []
            }
            _ = try await feed.page(1)
            #expect(fallback.calls == 0, "\(policy)")
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.withLock { count } }
    func hit() { lock.withLock { count += 1 } }
}
