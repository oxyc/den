import Foundation
import Testing
@testable import DenKit

/// Home's arrivals fold, Coming Soon row and card line, which the TV and the phone both build from `HomeReleases`.
@Suite("Shared Home releases")
struct HomeReleasesTests {
    private func item(_ id: Int, _ type: MediaType = .movie, arrives: Date? = nil) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, type), title: "T\(id)", overview: "", posterPath: "/\(id).jpg",
                  backdropPath: nil, voteAverage: 0, releaseDate: nil, arrivesAt: arrives)
    }

    private func resolved(_ id: Int, _ name: String, country: String, variants: Set<Int> = [],
                          types: Set<MediaType> = [.movie, .tv]) -> ServiceDirectory.Resolved {
        ServiceDirectory.Resolved(
            pick: ServicePick(serviceID: id, country: country)!,
            service: WatchService(id: id, name: name, logoPath: nil, displayPriority: 0,
                                  mediaTypes: types, variantIDs: variants)
        )
    }

    @Test("the scope is every pick in every country, with its tier variants")
    func providerScope() {
        let picks = [resolved(8, "Netflix", country: "FI", variants: [1796]),
                     resolved(15, "Hulu", country: "US"), resolved(8, "Netflix", country: "US", variants: [1796])]
        #expect(picks.providerIDs == [8, 1796, 15])
    }

    @Test("arrivals ask each pick's country per media type, take only -new charts, and lead New Releases")
    func arrivalsFold() async {
        let asked = Asked()
        let picks = [resolved(8, "Netflix", country: "FI"), resolved(15, "Hulu", country: "US", types: [.tv])]
        let arrivals = await HomeReleases.arrivals(services: picks) { id, type, country in
            await asked.record("\(id):\(type.rawValue):\(country)")
            return [HomeReleases.ServiceChart(id: "atlas:\(type.rawValue):\(id)-new", items: [item(id * 10)]),
                    HomeReleases.ServiceChart(id: "atlas:\(type.rawValue):\(id)-coming", items: [item(999)])]
        }
        #expect(Set(await asked.values) == ["8:movie:FI", "8:tv:FI", "15:tv:US"])
        #expect(arrivals.map(\.tmdbID.rawValue) == [80, 150])

        let spine = [DiscoveryShelf(id: "trending", title: "Trending", items: [item(1)]),
                     DiscoveryShelf(id: "new-releases", title: "New", items: [item(150), item(2)])]
        let merged = HomeReleases.merged(into: spine, arrivals: arrivals)
        #expect(merged[0] == spine[0], "every other row is untouched")
        #expect(merged[1].items.map(\.tmdbID.rawValue) == [80, 150, 2], "arrivals lead, releases follow deduped")
        #expect(HomeReleases.merged(into: spine, arrivals: []) == spine)
    }

    @Test("Coming Soon pools -coming charts, names their services, and sits straight after New Releases")
    func comingSoonPlacement() async {
        let picks = [resolved(8, "Netflix", country: "FI"), resolved(384, "Max Amazon Channel", country: "FI")]
        let coming = await HomeReleases.comingSoon(services: picks) { id, type, _ in
            guard type == .movie else { return [] }
            return [HomeReleases.ServiceChart(id: "atlas:movie:\(id)-coming", items: [item(7), item(id)])]
        }
        #expect(coming.map(\.item.tmdbID.rawValue) == [7, 8, 384])
        #expect(coming.first?.services == ["Netflix", "Max Amazon Channel"])

        let rows = [DiscoveryShelf(id: "trending", title: "T", items: [item(1)]),
                    DiscoveryShelf(id: "new-releases", title: "N", items: [item(2)]),
                    DiscoveryShelf(id: "upcoming", title: "U", items: [item(3)])]
        let placed = HomeReleases.placingComingSoon(coming.map(\.item), in: rows)
        #expect(placed.map(\.id) == ["trending", "new-releases", "coming-soon", "upcoming"])
        #expect(HomeReleases.placingComingSoon([], in: placed).map(\.id) == ["trending", "new-releases", "upcoming"])
        let noReleases = HomeReleases.placingComingSoon([item(4)], in: [rows[0], rows[2]])
        #expect(noReleases.map(\.id) == ["trending", "coming-soon", "upcoming"])
    }

    @Test("load fetches each service chart once concurrently and returns both arrivals and Coming Soon in order")
    func loadOnceForBoth() async {
        let asked = Asked()
        let picks = [resolved(8, "Netflix", country: "FI"), resolved(15, "Hulu", country: "US", types: [.tv])]
        let releases = await HomeReleases.load(services: picks) { id, type, country in
            await asked.record("\(id):\(type.rawValue):\(country)")
            return [HomeReleases.ServiceChart(id: "atlas:\(type.rawValue):\(id)-new", items: [item(id * 10)]),
                    HomeReleases.ServiceChart(id: "atlas:\(type.rawValue):\(id)-coming", items: [item(id * 100)])]
        }
        let calls = await asked.values
        #expect(calls.count == 3, "each service/type pair is fetched once, not twice")
        #expect(Set(calls) == ["8:movie:FI", "8:tv:FI", "15:tv:US"])
        #expect(releases.arrivals.map(\.tmdbID.rawValue) == [80, 150])
        #expect(releases.comingSoon.map(\.item.tmdbID.rawValue) == [800, 1500])
    }

    @Test("a big library's picks page New Releases with the same scope page one used")
    func pageScope() {
        let scope = (1...40).map { $0 }
        guard case .discover(let query) = HomeDiscoveryCatalog.homePageRequest(rowID: "new-releases",
                                                                                providerIDs: scope) else {
            Issue.record("New Releases must page through discover")
            return
        }
        #expect(query.watchProviders == scope)
        #expect(HomeDiscoveryCatalog.homePageRequest(rowID: "trending") == .trending(.movie, .week))
        #expect(HomeDiscoveryCatalog.homePageRequest(rowID: HomeReleases.comingSoonRowID) == nil)
    }
}

@Suite("Coming Soon card line")
struct ComingSoonCaptionTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    private let locale = Locale(identifier: "en_US")
    private let now = Date(timeIntervalSince1970: 1_772_323_200)   // 2026-03-01 UTC

    private func caption(_ arrives: Date?, _ services: [String]) -> HomeReleases.Caption? {
        let item = MediaItem(identifier: MediaIdentifier(1, .movie), title: "T", overview: "", posterPath: nil,
                             backdropPath: nil, voteAverage: 0, releaseDate: nil, arrivesAt: arrives)
        return HomeReleases.comingCaption(item, services: services, now: now, calendar: calendar, locale: locale)
    }

    @Test("date then service; the year only when it isn't this one")
    func dateAndService() {
        let march3 = now.addingTimeInterval(2 * 86_400)
        #expect(caption(march3, ["Netflix"])?.text == "Mar 3 · Netflix")
        #expect(caption(march3, ["Netflix"])?.spoken == "arrives March 3, 2026 on Netflix")
        #expect(caption(now.addingTimeInterval(400 * 86_400), ["Netflix"])?.text == "Apr 5, 2027 · Netflix")
    }

    @Test("more than one service is counted, not listed, on the card; VoiceOver hears them all")
    func boundedProviders() {
        let result = caption(now.addingTimeInterval(2 * 86_400), ["Netflix", "Max", "Hulu"])
        #expect(result?.text == "Mar 3 · Netflix +2")
        #expect(result?.spoken.contains("Netflix, Max, and Hulu") == true)
    }

    @Test("an undated title names its service; nothing known means no caption")
    func undated() {
        #expect(caption(nil, ["Max"])?.text == "Max")
        #expect(caption(nil, ["Max"])?.spoken == "coming to Max")
        #expect(caption(nil, []) == nil)
    }

    @Test("marketplace channels and long names are shortened for the card")
    func compactServiceName() {
        #expect(HomeReleases.compactServiceName("Max Amazon Channel") == "Max")
        #expect(HomeReleases.compactServiceName("Netflix") == "Netflix")
        #expect(HomeReleases.compactServiceName("Crunchyroll Premium Plus") == "Crunchyroll Pr…")
    }
}

private actor Asked {
    private(set) var values: [String] = []
    func record(_ value: String) { values.append(value) }
}
