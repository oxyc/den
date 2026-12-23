@testable import Den
import DenKit
import Foundation
import Testing

@Suite("Mobile new-episode notification tap")
@MainActor
struct MobileNewEpisodeNotificationTapTests {
    private let episode = NewEpisode(
        series: TMDBID(259_909), title: "Dexter: Resurrection", season: 2, episode: 1, foundAt: Date()
    )

    @Test("The notification's userInfo opens the series' detail page, as a Home poster tap does")
    func tapOpensSeriesDetail() throws {
        let userInfo = MobileNewEpisodeNotifications.content(for: episode).userInfo
        let url = try #require(MobileNewEpisodeNotifications.link(in: userInfo))

        let router = MobileRouter()
        #expect(router.handle(url))

        #expect(router.compactSelection == .home)
        #expect(router.detailItem(for: .home)?.identifier == MediaIdentifier(259_909, .tv))
        #expect(router.detailItem(for: .home)?.title == "Dexter: Resurrection")
    }

    @Test("A tap carries no profile, so it opens in the current profile whoever posted it")
    func tapNamesNoProfile() {
        let userInfo = MobileNewEpisodeNotifications.content(for: episode).userInfo
        #expect(Set(userInfo.keys.compactMap { $0 as? String }) == ["url"])
    }

    @Test("A batched follow-update tap opens Home")
    func batchTapOpensHome() throws {
        let url = try #require(MobileNewEpisodeNotifications.link(in: ["url": "den://tab/home"]))
        let router = MobileRouter()

        #expect(router.handle(url))
        #expect(router.compactSelection == .home)
    }

    @Test("A notification without a valid Den media link opens nothing")
    func foreignUserInfoIsIgnored() {
        #expect(MobileNewEpisodeNotifications.link(in: [:]) == nil)
        #expect(MobileNewEpisodeNotifications.link(in: ["url": "https://example.com/tv/1"]) == nil)
        #expect(MobileNewEpisodeNotifications.link(in: ["url": "den://search?q=x"]) == nil)
    }
}
