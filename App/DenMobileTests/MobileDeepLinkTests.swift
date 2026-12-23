import CoreGraphics
import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Mobile content-link journey")
struct MobileDeepLinkTests {
    @Test("duplicate input reaches safe Search recovery and a valid link still opens afterward")
    func malformedThenValidRecovery() {
        let router = MobileRouter()

        #expect(!router.handle(URL(string: "den://media?type=movie&id=1&id=2&title=Wrong")!))
        #expect(router.compactSelection == .search)
        #expect(router.searchRoute == MobileSearchRoute(query: "", scope: .all))
        #expect(router.detailItem(for: .search) == nil)

        #expect(router.handle(URL(string: "den://media/movie/550?title=Fight%20Club")!))
        #expect(router.compactSelection == .search)
        #expect(router.detailItem(for: .search)?.identifier == MediaIdentifier(550, .movie))
        #expect(router.detailItem(for: .search)?.title == "Fight Club")
    }

    @Test("mixed identity, overflow and duplicate search values never select attacker-controlled content")
    func rejectsAmbiguousInputs() {
        let router = MobileRouter()
        let malformed = [
            "den://media/movie/550?id=1",
            "den://media?type=movie&id=999999999999999999999999999999",
            "den://search?q=first&q=second",
        ]

        for raw in malformed {
            #expect(!router.handle(URL(string: raw)!))
            #expect(router.compactSelection == .search)
            #expect(router.searchRoute?.query == "")
            #expect(router.detailItem(for: .search) == nil)
        }
    }

    @Test("authority replacement clears retained destinations, queries and scroll state")
    func authorityReplacementClearsRoutes() {
        let router = MobileRouter()
        #expect(router.handle(URL(string: "den://media/movie/550")!))
        router.showSearch(.init(query: "private title", scope: .all))
        router.rememberSettledScrollOffset(CGPoint(x: 0, y: 400), for: "home:vertical")
        let homeRoot = router.homeRootRequest
        let searchRoot = router.searchRootRequest

        router.resetContentNavigation()

        #expect(router.detailItem(for: .home) == nil)
        #expect(router.searchRoute == nil)
        #expect(router.settledScrollOffset(for: "home:vertical") == nil)
        #expect(router.homeRootRequest == homeRoot + 1)
        #expect(router.searchRootRequest == searchRoot + 1)
    }

    @Test("a new-profile link survives its delayed context callback while old routes are cleared")
    func newProfileLinkWinsContextCallbackRace() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        let session = try #require(fixture.state.pairedLibrarySession)
        let ownerLibrary = try #require(session.library)
        let owner = MobileContentContext(state: fixture.state, library: ownerLibrary)
        let router = MobileRouter()

        router.activateContentContext(owner)
        #expect(router.handle(URL(string: "den://media/movie/550")!, in: owner))
        router.showSearch(.init(query: "Owner-only query", scope: .all))
        router.rememberSettledScrollOffset(CGPoint(x: 0, y: 400), for: "home:vertical")
        let ownerRoot = router.homeRootRequest

        #expect(await session.selectProfile(MobileCommandFixture.otherKid) == .activated)
        let kidLibrary = try #require(session.library)
        let kid = MobileContentContext(state: fixture.state, library: kidLibrary)
        #expect(kid != owner)

        // The observed ordering: Shell sees the new context while accepting the URL, then SwiftUI delivers the
        // already-pending onChange callback for that same context. The second activation must not erase the link.
        #expect(router.handle(URL(string: "den://media/movie/551")!, in: kid))
        let kidRoot = router.homeRootRequest
        router.activateContentContext(kid)

        #expect(router.detailItem(for: .home) == nil)
        #expect(router.detailItem(for: .search)?.identifier == MediaIdentifier(551, .movie))
        #expect(router.searchRoute == nil)
        #expect(router.settledScrollOffset(for: "home:vertical") == nil)
        #expect(kidRoot == ownerRoot + 1)
        #expect(router.homeRootRequest == kidRoot)

        // The ordinary ordering is symmetric: the context callback clears Owner first, then the Kid URL writes
        // once without another reset.
        let callbackFirst = MobileRouter()
        callbackFirst.activateContentContext(owner)
        #expect(callbackFirst.handle(URL(string: "den://media/movie/552")!, in: owner))
        callbackFirst.showSearch(.init(query: "Second Owner query", scope: .all))
        callbackFirst.rememberSettledScrollOffset(CGPoint(x: 0, y: 600), for: "home:vertical")
        let callbackOwnerRoot = callbackFirst.homeRootRequest

        callbackFirst.activateContentContext(kid)
        let callbackKidRoot = callbackFirst.homeRootRequest
        #expect(callbackFirst.detailItem(for: .home) == nil)
        #expect(callbackFirst.searchRoute == nil)
        #expect(callbackFirst.settledScrollOffset(for: "home:vertical") == nil)
        #expect(callbackKidRoot == callbackOwnerRoot + 1)

        #expect(callbackFirst.handle(URL(string: "den://media/movie/553")!, in: kid))
        #expect(callbackFirst.detailItem(for: .search)?.identifier == MediaIdentifier(553, .movie))
        #expect(callbackFirst.homeRootRequest == callbackKidRoot)
    }

    @Test("native mobile producers round-trip reserved characters without changing identity")
    func producerRoundTrips() async throws {
        let identifier = MediaIdentifier(550, .movie)
        let title = "A&id=2 / Å"
        let record = LibraryRecord(
            id: identifier, status: .watchlist, addedAt: .distantPast, title: title, at: .distantPast
        )
        let searchableItem = try #require(MobileSpotlightIndexer.searchableItem(
            for: record, locale: Locale(identifier: "en-US")
        ))
        let spotlight = try #require(searchableItem.attributeSet.contentURL)
        let metadata = await DenWatchActivity(identifier: identifier, title: title).metadata
        let watchActivity = metadata.fallbackURL

        #expect(DenContentLink.parse(spotlight) == .media(identifier, title: title))
        #expect(watchActivity.flatMap(DenContentLink.parse) == .media(identifier, title: title))
    }

    @Test("den://person and den://tab open on iPhone as they do on Apple TV")
    func personAndTabLinks() {
        let router = MobileRouter()
        #expect(router.handle(URL(string: "den://person/900")!))
        #expect(router.detailPerson(for: .home) == TMDBID(900))
        #expect(router.detailItem(for: .home) == nil)

        #expect(router.handle(URL(string: "den://tab/movies")!))
        #expect(router.compactSelection == .movies)
        #expect(router.handle(URL(string: "den://tab/watchlist")!))
        #expect(router.compactSelection == .watchlist)
        #expect(router.handle(URL(string: "den://settings")!))
        #expect(router.compactSelection == .settings)

        // Apple TV screens with no iPhone counterpart are refused, not turned into an empty search.
        #expect(!router.handle(URL(string: "den://season/tv/1399/1")!))
        #expect(!router.handle(URL(string: "den://settings/plugins")!))
        #expect(router.searchRoute == nil)
    }

    @Test("unknown schemes and hosts leave the current route untouched")
    func unrelatedLinksDoNotNavigate() {
        let router = MobileRouter()
        #expect(!router.handle(URL(string: "https://example.com/media/movie/1")!))
        #expect(!router.handle(URL(string: "den://bogus/movie/1")!))
        #expect(router.compactSelection == .home)
        #expect(router.detailItem(for: .home) == nil)
        #expect(router.searchRoute == nil)
    }
}
