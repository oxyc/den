import DenKit
import Foundation
import Testing
@testable import Den

/// SVC-1 — the two new preferences (availability region + picked services) and their sync registration.
@MainActor
@Suite("Service preferences (SVC-1)")
struct ServicePreferencesTests {
    private func preferences() -> (UserPreferences, UserDefaults) {
        let defaults = UserDefaults(suiteName: "svc-prefs-\(UUID().uuidString)")!
        return (UserPreferences(defaults: defaults), defaults)
    }

    @Test("region defaults to the device and persists an explicit choice")
    func test_watchRegion_defaultAndPersist() {
        let (prefs, defaults) = preferences()
        #expect(prefs.watchRegion == nil)
        #expect(UserPreferences.effectiveWatchRegion(defaults) == Locale.current.region?.identifier)

        prefs.setWatchRegion("se")
        #expect(prefs.watchRegion == "SE", "normalized to uppercase for TMDB")
        #expect(UserPreferences.effectiveWatchRegion(defaults) == "SE")

        prefs.setWatchRegion(nil)
        #expect(prefs.watchRegion == nil)
        #expect(UserPreferences.effectiveWatchRegion(defaults) == Locale.current.region?.identifier)
    }

    private func pick(_ id: Int, _ country: String) -> ServicePick { ServicePick(serviceID: id, country: country)! }

    /// A region change must NOT wipe the user's picks. A pick carries the country it was made in (SVC-2), so
    /// it stays resolvable through `ServiceDirectory` wherever the viewer moves to — clearing them was
    /// destroying data that would otherwise come back, and (being synced) doing it on every other device too.
    @Test("changing region keeps the picked services")
    func test_watchRegion_changeKeepsPicks() {
        let (prefs, _) = preferences()
        prefs.setMyServicePicks([pick(8, "FI"), pick(1899, "FI")])
        prefs.setWatchRegion("SE")
        #expect(prefs.myServiceIDs == [8, 1899])
        prefs.setWatchRegion("FI")
        #expect(prefs.myServicePicks == [pick(8, "FI"), pick(1899, "FI")],
                "round-tripping region restores the picks, countries intact")
    }

    @Test("toggling services persists them sorted for a stable iCloud mirror")
    func test_myServices_toggleSortedForSync() {
        let (prefs, defaults) = preferences()
        prefs.toggleService(pick(1899, "FI"))
        prefs.toggleService(pick(8, "FI"))
        #expect(prefs.isMyService(pick(8, "FI")))
        #expect(prefs.isMyService(pick(1899, "FI")))
        // SYNC-02: an unordered Set would serialize differently per device and read as "changed" every time.
        #expect(defaults.stringArray(forKey: "den.myServicePicks") == ["8@FI", "1899@FI"])

        prefs.toggleService(pick(8, "FI"))
        #expect(!prefs.isMyService(pick(8, "FI")))
        #expect(defaults.stringArray(forKey: "den.myServicePicks") == ["1899@FI"])
    }

    /// The country is what makes two picks of one provider distinct — a toggle that ignored it would remove
    /// the shelf the viewer wasn't looking at.
    @Test("toggling a provider in one country leaves the same provider in another alone")
    func test_myServices_toggleIsPerCountry() {
        let (prefs, _) = preferences()
        prefs.setMyServicePicks([pick(8, "FI"), pick(8, "US")])
        prefs.toggleService(pick(8, "US"))
        #expect(prefs.myServicePicks == [pick(8, "FI")])
        #expect(prefs.isMyService(anyCountry: 8), "still picked somewhere")
    }

    /// Both keys must be registered or they silently miss the record log's `set:prefs`.
    /// The legacy key stays registered so a device still on the old build keeps syncing its own picks.
    @Test("both new preferences are registered for sync")
    func test_servicePrefs_registeredForSync() {
        #expect(UserPreferences.syncedDefaultsTypes[InterfaceLanguageContract.key] == .string)
        #expect(UserPreferences.syncedDefaultsTypes["den.watchRegion"] == .string)
        #expect(UserPreferences.syncedDefaultsTypes["den.myServicePicks"] == .stringArray)
        #expect(UserPreferences.syncedDefaultsTypes["den.myServiceIDs"] == .intArray)
    }

    @Test("a profile is given the household's region and services it has not decided, once")
    func test_seedUndecided_isOnceAndKeepsDecisions() {
        let (household, _) = preferences()
        household.setWatchRegion("FI")
        household.setMyServicePicks([pick(8, "FI")])
        household.setHideAnime(true)

        let (kid, kidDefaults) = preferences()
        kid.setHideAnime(false)   // a decision of the profile's own
        kid.seedUndecided(from: household)
        #expect(kid.watchRegion == "FI")
        #expect(kid.myServicePicks == [pick(8, "FI")])
        #expect(!kid.hideAnime, "a value the profile already holds is never overwritten")

        // From here the two are independent: neither side's later change reaches the other, and a second seed adds nothing.
        household.setMyServicePicks([pick(8, "FI"), pick(337, "FI")])
        kid.setMyServicePicks([pick(1899, "SE")])
        kid.seedUndecided(from: household)
        #expect(kid.myServicePicks == [pick(1899, "SE")])
        #expect(household.myServicePicks == [pick(8, "FI"), pick(337, "FI")])
        #expect(UserPreferences(defaults: kidDefaults).watchRegion == "FI", "persisted in the profile's own defaults")
    }

    @Test("the region requests carry is the active profile's, not the household's")
    func test_activeProfileRegion() {
        let (owner, ownerDefaults) = preferences()
        let (kid, kidDefaults) = preferences()
        owner.setWatchRegion("FI")
        kid.setWatchRegion("SE")
        let previous = UserPreferences.activeDefaults
        defer { UserPreferences.activate(UserPreferences(defaults: previous)) }
        UserPreferences.activate(owner)
        #expect(UserPreferences.effectiveWatchRegion() == "FI")
        UserPreferences.activate(kid)
        #expect(UserPreferences.effectiveWatchRegion() == "SE")
        #expect(UserPreferences.effectiveWatchRegion(ownerDefaults) == "FI", "an explicit suite is still read as given")
        _ = kidDefaults
    }

    @Test("picked services survive a reload from defaults")
    func test_myServices_reloadFromDefaults() {
        let defaults = UserDefaults(suiteName: "svc-prefs-\(UUID().uuidString)")!
        UserPreferences(defaults: defaults).setMyServicePicks([pick(337, "FI"), pick(8, "US")])
        #expect(UserPreferences(defaults: defaults).myServicePicks == [pick(337, "FI"), pick(8, "US")])
    }
}

/// SVC-2 — the channel screen borrows an addon's chart rows, so their titles must not repeat the header.
@MainActor
@Suite("Service channel row titles")
struct ServiceChannelTitleTests {
    @Test("the service name is stripped when the header already says it")
    func test_sectionTitle_stripsServiceName() {
        #expect(ServiceChannelView.sectionTitle("Popular on Netflix", service: "Netflix") == "Popular")
        #expect(ServiceChannelView.sectionTitle("New on HBO Max", service: "HBO Max") == "New")
        #expect(ServiceChannelView.sectionTitle("Popular — Disney+", service: "Disney+") == "Popular")
    }

    @Test("an unrelated title is left alone")
    func test_sectionTitle_leavesOtherTitles() {
        // A different service's name must never be stripped, and an addon naming rows its own way is respected.
        #expect(ServiceChannelView.sectionTitle("Popular on Netflix", service: "Prime Video")
                == "Popular on Netflix")
        #expect(ServiceChannelView.sectionTitle("Trending Everywhere", service: "Netflix")
                == "Trending Everywhere")
        // Only a SUFFIX match counts — a name appearing mid-title isn't a redundant label.
        #expect(ServiceChannelView.sectionTitle("Netflix Originals ranked", service: "Netflix")
                == "Netflix Originals ranked")
    }
}

/// #71 — the All / Movies / Series filter on a service page rebuilds the request set rather than hiding cards.
@MainActor
@Suite("Service channel type filter")
struct ServiceChannelTypeFilterTests {
    private let both: Set<MediaType> = [.movie, .tv]

    @Test("a service carrying one type has nothing to filter, whatever was chosen")
    func singleTypeIgnoresFilter() {
        #expect(ServiceChannelRowPlan.effectiveFilter(.series, carried: [.movie]) == .all)
        #expect(ServiceChannelRowPlan.mediaTypes(carried: [.movie], filter: .series) == [.movie])
        #expect(ServiceChannelRowPlan.effectiveFilter(.movies, carried: both) == .movies)
    }

    @Test("cold deep-link identity changes for one-type and two-type services")
    func coldDeepLinkIdentityChangesForEveryServiceShape() {
        let cold = ServiceChannelLoadKey(service: nil, serviceID: 8, country: "FI", filter: .all)
        for mediaTypes: Set<MediaType> in [[.movie], [.movie, .tv]] {
            let service = WatchService(id: 8, name: "Service", logoPath: nil,
                                       displayPriority: 0, mediaTypes: mediaTypes)
            let resolved = ServiceChannelLoadKey(service: service, serviceID: 8,
                                                 country: "FI", filter: .all)
            #expect(resolved != cold)
            #expect(!DiscoveryCatalog.serviceCategories(
                serviceID: service.id,
                mediaTypes: ServiceChannelRowPlan.mediaTypes(carried: mediaTypes, filter: .all),
                currentYear: 2026,
                country: "FI"
            ).isEmpty, "the restarted task has both a hero source and row definitions")
        }
    }

    @Test("each filter builds rows for its own media type only, so the other is never requested")
    func rowsAreBuiltForTheChosenTypeOnly() {
        func types(_ filter: MediaTypeFilter) -> Set<MediaType> {
            let requested = ServiceChannelRowPlan.mediaTypes(carried: both, filter: filter)
            return Set(DiscoveryCatalog.serviceCategories(serviceID: 8, mediaTypes: requested,
                                                          currentYear: 2026).map(\.mediaType))
        }
        #expect(types(.movies) == [.movie])
        #expect(types(.series) == [.tv])
        #expect(types(.all) == both)
    }

    @Test("the type suffix is dropped only when the filter already names the type")
    func suffixFollowsTheFilter() {
        #expect(ServiceChannelRowPlan.title("Most Popular Movies", under: .movies) == "Most Popular")
        #expect(ServiceChannelRowPlan.title("Korean Series", under: .series) == "Korean")
        #expect(ServiceChannelRowPlan.title("Most Popular Movies", under: .all) == "Most Popular Movies")
        // Not the filter's noun, or the whole title: left alone.
        #expect(ServiceChannelRowPlan.title("Critically Acclaimed", under: .movies) == "Critically Acclaimed")
        #expect(ServiceChannelRowPlan.title("Movies", under: .movies) == "Movies")
    }

    @Test("addons are asked only for the filtered types, and their answer settles into the rows")
    func addonsAreAskedForTheChosenTypes() async throws {
        var asked: [Set<MediaType>] = []
        let row = BrowseRowDef(id: DiscoveryCatalog.serviceRowID(serviceID: 8, mediaType: .tv, sort: .popular),
                               title: "Most Popular", loader: { _ in [] })
        let settled = await ServiceChannelRowPlan.settled(base: [row], types: [.tv], serviceID: 8,
                                                          addons: { types in asked.append(types); return [] })
        #expect(asked == [[.tv]])
        #expect(try #require(settled).rows.map(\.id) == [row.id])
        #expect(try #require(settled).hasAddonRows == false)
    }

    @Test("a load superseded by a newer filter publishes nothing")
    func supersededLoadPublishesNothing() async {
        // Each load answers whether it would publish, since the rows themselves are not Sendable.
        let stale = Task { @MainActor in
            await ServiceChannelRowPlan.settled(base: [], types: [.movie], serviceID: 8,
                                                addons: { _ in try? await Task.sleep(for: .seconds(30)); return [] })
                != nil
        }
        let current = Task { @MainActor in
            await ServiceChannelRowPlan.settled(base: [], types: [.tv], serviceID: 8, addons: { _ in [] }) != nil
        }
        // The page cancels the load it is replacing when the filter changes.
        stale.cancel()
        #expect(await stale.value == false)
        #expect(await current.value == true)
    }
}

@MainActor
@Suite("Service channel stable rows")
struct ServiceChannelRowPlanTests {
    private actor PageRecorder {
        var pages: [Int] = []
        func append(_ page: Int) { pages.append(page) }
    }

    private func item(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "M\(id)", overview: "",
                  posterPath: nil, backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }

    @Test("empty addon result preserves every row identity and heading")
    func emptyKeepsBase() {
        let base = baseRows()
        let settled = ServiceChannelRowPlan.settle(base: base, addons: [], serviceID: 8)
        #expect(settled.map(\.id) == base.map(\.id))
        #expect(settled.map(\.title) == base.map(\.title))
    }

    @Test("successful chart keeps its slot stable and pages through duplicate fallback results")
    func successKeepsSlotAndPages() async throws {
        var asked: [Int] = []
        let popular = BrowseRowDef(id: DiscoveryCatalog.serviceRowID(serviceID: 8, mediaType: .movie,
                                                                      sort: .popular),
                                   title: "Most Popular Movies", loader: { page in
            asked.append(page)
            return page == 1 ? [item(1)] : page == 2 ? [item(2)] : []
        })
        let base = [popular,
                    BrowseRowDef(id: "service-8-genre-28-movie", title: "Action Movies", loader: { _ in [] })]
        let chart = AddonCatalogRow(id: "atlas:movie:jw-nfx", title: "Popular Movies", serviceIDs: [8],
                                    items: [item(1)], loadMore: nil, order: 0)
        let addon = ServiceChannelAddonRow(type: .movie, sourceTitle: "Popular on Netflix", row: chart)
        let settled = ServiceChannelRowPlan.settle(base: base, addons: [addon], serviceID: 8)
        #expect(settled.map(\.id) == base.map(\.id))
        #expect(settled.map(\.title) == base.map(\.title))
        #expect(try await settled[0].loader(1) == [item(1)])
        #expect(try await settled[0].loader(2) == [item(2)])
        #expect(asked == [1, 2])
    }

    @Test("addon pagination skips duplicate overlap, keeps later titles, then deduplicates fallback")
    func addonAndFallbackPaginationDoesNotDropOrDuplicate() async throws {
        let addonPages = PageRecorder()
        var fallbackPages: [Int] = []
        let first = item(1), second = item(2), third = item(3)
        let popular = BrowseRowDef(
            id: DiscoveryCatalog.serviceRowID(serviceID: 8, mediaType: .movie, sort: .popular),
            title: "Most Popular Movies",
            loader: { page in
                fallbackPages.append(page)
                return page == 1 ? [first] : page == 2 ? [third] : []
            })
        let chart = AddonCatalogRow(
            id: "atlas:movie:jw-nfx", title: "Popular Movies", serviceIDs: [8],
            items: [first, first],
            loadMore: { page in
                await addonPages.append(page)
                switch page {
                case 2: return [first, first]
                case 3: return [second]
                default: return []
                }
            }, order: 0)
        let rows = ServiceChannelRowPlan.settle(
            base: [popular],
            addons: [.init(type: .movie, sourceTitle: "Popular on Netflix", row: chart)],
            serviceID: 8)

        #expect(try await rows[0].loader(1).map(\.identifier) == [first.identifier])
        #expect(try await rows[0].loader(2).map(\.identifier) == [second.identifier])
        #expect(try await rows[0].loader(3).map(\.identifier) == [third.identifier])
        let recordedAddonPages = await addonPages.pages
        #expect(recordedAddonPages == [2, 3, 4])
        #expect(fallbackPages == [1, 2])
    }

    @Test("addon-only continuation failure retries the same page and keeps deduplication")
    func addonOnlyFailureRetriesSamePage() async throws {
        let calls = PageRecorder()
        let first = item(1), second = item(2)
        let chart = AddonCatalogRow(
            id: "atlas:movie:only", title: "Addon only", serviceIDs: [8], items: [first],
            loadMore: { page in
                await calls.append(page)
                if await calls.pages.count == 1 {
                    throw TMDBError.transport("controlled addon failure")
                }
                return [first, second]
            }, order: 0)
        let pager = ServiceChannelRowPager(addon: chart)

        do {
            _ = try await pager.load(2)
            Issue.record("the controlled addon continuation unexpectedly succeeded")
        } catch {
            #expect(await calls.pages == [2])
        }

        let recovered = try await pager.load(2)
        #expect(await calls.pages == [2, 2], "Retry must retain the addon's failed cursor")
        #expect(recovered.map(\.identifier) == [second.identifier],
                "the retained first page is still deduplicated from the retry response")
    }

    @Test("cancelling an addon continuation does not switch to its fallback")
    func addonCancellationPreservesPrimaryCursor() async throws {
        let addonCalls = PageRecorder(), fallbackCalls = PageRecorder()
        let first = item(1), second = item(2)
        let chart = AddonCatalogRow(
            id: "atlas:movie:cancel", title: "Cancellable addon", serviceIDs: [8], items: [first],
            loadMore: { page in
                await addonCalls.append(page)
                if await addonCalls.pages.count == 1 { throw CancellationError() }
                return [second]
            }, order: 0)
        let pager = ServiceChannelRowPager(addon: chart, fallback: { page in
            await fallbackCalls.append(page)
            return [self.item(99)]
        })

        do {
            _ = try await pager.load(2)
            Issue.record("the controlled cancellation unexpectedly succeeded")
        } catch is CancellationError {
            // Expected: cancellation belongs to this owner and cannot select a different source.
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }

        let recovered = try await pager.load(2)
        #expect(recovered.map(\.identifier) == [second.identifier])
        #expect(await addonCalls.pages == [2, 2])
        #expect(await fallbackCalls.pages.isEmpty)
    }

    @Test("addon-only row is settled between the stable head and category feed")
    func extrasFollowHead() {
        let base = baseRows()
        let leaving = AddonCatalogRow(id: "atlas:movie:jw-nfx-leaving", title: "Leaving Movies",
                                      serviceIDs: [8], items: [item(3)], loadMore: nil, order: 1)
        let settled = ServiceChannelRowPlan.settle(
            base: base,
            addons: [.init(type: .movie, sourceTitle: "Leaving Netflix", row: leaving)],
            serviceID: 8)
        #expect(settled.map(\.id) == [base[0].id, leaving.id, base[1].id])
    }

    @Test("billboard reserves identical geometry before and after data arrives")
    func heroGeometryIsStable() {
        #expect(FeaturedHero.layoutHeight(itemCount: 0) == FeaturedHero.layoutHeight(itemCount: 20))
        #expect(FeaturedHero.layoutHeight(itemCount: 0) == FeaturedHero.reservedHeight)
    }

    private func baseRows() -> [BrowseRowDef] {
        [
            BrowseRowDef(id: DiscoveryCatalog.serviceRowID(serviceID: 8, mediaType: .movie, sort: .popular),
                         title: "Most Popular Movies", loader: { _ in [] }),
            BrowseRowDef(id: "service-8-genre-28-movie", title: "Action Movies", loader: { _ in [] }),
        ]
    }
}
