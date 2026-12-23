@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Observation
import SwiftUI
import Synchronization
import Testing
import UIKit
// swiftlint:disable file_length

@MainActor
private final class HeldLibrarySnapshotBoundary {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var waiting = false

    func wait() async {
        waiting = true
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        waiting = false
        continuation?.resume()
        continuation = nil
    }
}

private struct MobileHomeServiceFixtureError: Error {}

private final class MobileHomeServiceLoaderFixture: @unchecked Sendable {
    enum Outcome: Sendable {
        case loaded(ServiceCatalog, complete: Bool = true)
        case failed
    }

    private let lock = NSLock()
    private var outcomes: [String: [Outcome]]
    private var calls: [String] = []

    init(_ outcomes: [String: [Outcome]]) {
        self.outcomes = outcomes
    }

    func load(_ country: String) async throws -> MobileHomeServiceCountryFetch {
        let outcome = lock.withLock { () -> Outcome in
            calls.append(country)
            var queued = outcomes[country] ?? []
            let next = queued.isEmpty ? Outcome.failed : queued.removeFirst()
            outcomes[country] = queued
            return next
        }
        switch outcome {
        case .loaded(let catalog, let complete):
            return MobileHomeServiceCountryFetch(catalog: catalog, complete: complete)
        case .failed: throw MobileHomeServiceFixtureError()
        }
    }

    var requestedCountries: [String] { lock.withLock { calls } }
}

private actor HeldMobileHomeServiceLoader {
    private var continuation: CheckedContinuation<MobileHomeServiceCountryFetch, Never>?
    private(set) var waiting = false
    private(set) var requestCount = 0

    func load(_ country: String) async -> MobileHomeServiceCountryFetch {
        requestCount += 1
        waiting = true
        return await withCheckedContinuation { continuation = $0 }
    }

    func release(_ catalog: ServiceCatalog) {
        waiting = false
        continuation?.resume(returning: MobileHomeServiceCountryFetch(catalog: catalog))
        continuation = nil
    }
}

private final class MobileHomeServicePartialHTTP: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var tvFailuresRemaining = 1
    private var paths: [String] = []

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        let shouldFail = lock.withLock { () -> Bool in
            paths.append(path)
            guard path.hasSuffix("/watch/providers/tv"), tvFailuresRemaining > 0 else { return false }
            tvFailuresRemaining -= 1
            return true
        }
        if shouldFail { throw URLError(.timedOut) }
        let id = path.hasSuffix("/watch/providers/movie") ? 8 : 9
        let body = Data(#"{"results":[{"provider_id":\#(id),"provider_name":"Service \#(id)","logo_path":null,"display_priority":1}]}"#.utf8)
        return (body, HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
        )!)
    }

    func requests(ending suffix: String) -> Int {
        lock.withLock { paths.filter { $0.hasSuffix(suffix) }.count }
    }
}

@Suite("Mobile browse and Watchlist parity")
@MainActor
// The parity contract intentionally lives in one suite so its cross-page invariants run and report together.
// swiftlint:disable:next type_body_length
struct MobileParityPresentationTests {
    nonisolated private static func moreLikeThisItem(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)", overview: "",
                  posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    private final class CountingMobileDetailHTTP: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private let base = MobileProductionSmokeHTTP()

        var requests: Int { lock.withLock { count } }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            lock.withLock { count += 1 }
            return try await base.data(for: request)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            lock.withLock { count += 1 }
            return try await base.boundedData(for: request, maxBytes: maxBytes)
        }
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    private final class LockedIntArray: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []
        func append(_ value: Int) { lock.withLock { values.append(value) } }
        var snapshot: [Int] { lock.withLock { values } }
    }

    private actor DetailCancellationProbe {
        nonisolated let started: AsyncStream<Void>
        nonisolated let cancelled: AsyncStream<Void>
        private let startedContinuation: AsyncStream<Void>.Continuation
        private let cancelledContinuation: AsyncStream<Void>.Continuation
        private(set) var cancellationCount = 0

        init() {
            let started = AsyncStream.makeStream(of: Void.self)
            self.started = started.stream
            startedContinuation = started.continuation
            let cancelled = AsyncStream.makeStream(of: Void.self)
            self.cancelled = cancelled.stream
            cancelledContinuation = cancelled.continuation
        }

        func hold() async throws {
            startedContinuation.yield(())
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                cancellationCount += 1
                cancelledContinuation.yield(())
                throw error
            }
        }
    }

    private final class BlockingMobileDetailHTTP: HTTPClient, @unchecked Sendable {
        let probe: DetailCancellationProbe
        init(probe: DetailCancellationProbe) { self.probe = probe }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await probe.hold()
            throw CancellationError()
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            try await data(for: request)
        }
    }

    private actor ProviderRetryProbe {
        nonisolated let started: AsyncStream<Void>
        private let startedContinuation: AsyncStream<Void>.Continuation
        private var held: CheckedContinuation<(Data, HTTPURLResponse), Never>?

        init() {
            let started = AsyncStream.makeStream(of: Void.self)
            self.started = started.stream
            startedContinuation = started.continuation
        }

        func answer(_ request: URLRequest) async -> (Data, HTTPURLResponse) {
            startedContinuation.yield(())
            return await withCheckedContinuation { held = $0 }
        }

        func release(_ request: URLRequest) {
            let body = Data(#"{"results":{"US":{"flatrate":[{"provider_id":8,"provider_name":"Recovered Flix","logo_path":null}]}}}"#.utf8)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
            )!
            held?.resume(returning: (body, response))
            held = nil
        }
    }

    private final class ProviderRecoveryHTTP: HTTPClient, @unchecked Sendable {
        private let base = MobileProductionSmokeHTTP()
        private let probe: ProviderRetryProbe?
        private let lock = NSLock()
        private var retryRequest: URLRequest?
        private var initialRequests = 0
        private var retryRequests = 0
        private var retryCancellations = 0

        var requestCounts: (initial: Int, retry: Int, cancelled: Int) {
            lock.withLock { (initialRequests, retryRequests, retryCancellations) }
        }

        init(probe: ProviderRetryProbe? = nil) { self.probe = probe }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            if request.url?.path.hasSuffix("/watch/providers") == true {
                lock.withLock {
                    retryRequest = request
                    retryRequests += 1
                }
                if let probe {
                    return await withTaskCancellationHandler {
                        await probe.answer(request)
                    } onCancel: {
                        self.lock.withLock { self.retryCancellations += 1 }
                    }
                }
                let body = Data(#"{"results":{"US":{"flatrate":[{"provider_id":8,"provider_name":"Recovered Flix","logo_path":null}]}}}"#.utf8)
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
                )!
                return (body, response)
            }
            lock.withLock { initialRequests += 1 }
            let (data, response) = try await base.data(for: request)
            var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            object["watch/providers"] = nil
            return (try JSONSerialization.data(withJSONObject: object), response)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            try await data(for: request)
        }

        func release() async {
            guard let probe, let request = lock.withLock({ retryRequest }) else { return }
            await probe.release(request)
        }
    }

    private final class AuthoritativeEmptyProviderHTTP: HTTPClient, @unchecked Sendable {
        private let base = MobileProductionSmokeHTTP()

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let (data, response) = try await base.data(for: request)
            guard request.url?.path.hasSuffix("/movie/550") == true else { return (data, response) }
            var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            object["watch/providers"] = ["results": ["US": ["flatrate": []]]]
            return (try JSONSerialization.data(withJSONObject: object), response)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            try await data(for: request)
        }
    }

    private actor SuspendedShelfLoader {
        nonisolated let started: AsyncStream<Void>
        private let startedContinuation: AsyncStream<Void>.Continuation
        private var held: CheckedContinuation<MobileDetailAtlasContent?, Never>?

        init() {
            let started = AsyncStream.makeStream(of: Void.self)
            self.started = started.stream
            startedContinuation = started.continuation
        }

        func load() async -> MobileDetailAtlasContent? {
            startedContinuation.yield(())
            return await withCheckedContinuation { held = $0 }
        }

        func finish(_ content: MobileDetailAtlasContent?) {
            held?.resume(returning: content)
            held = nil
        }
    }

    private actor SuspendedMoreLikeThisLoader {
        nonisolated let started: AsyncStream<MoreLikeThisPage.Cursor>
        private let startedContinuation: AsyncStream<MoreLikeThisPage.Cursor>.Continuation
        private var held: CheckedContinuation<MoreLikeThisPage.Outcome?, Never>?

        init() {
            let started = AsyncStream.makeStream(of: MoreLikeThisPage.Cursor.self)
            self.started = started.stream
            startedContinuation = started.continuation
        }

        func load(_ cursor: MoreLikeThisPage.Cursor) async -> MoreLikeThisPage.Outcome? {
            startedContinuation.yield(cursor)
            return await withCheckedContinuation { held = $0 }
        }

        func finish(_ outcome: MoreLikeThisPage.Outcome?) {
            held?.resume(returning: outcome)
            held = nil
        }
    }

    private final class ResettableBrowseLoader: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private var held: CheckedContinuation<[MediaItem]?, Never>?
        private var cancelledBeforeHold = false
        let started = AsyncStream.makeStream(of: Void.self)
        let result: MediaItem

        init(result: MediaItem) { self.result = result }

        func load(_ page: Int) async -> [MediaItem]? {
            let call = lock.withLock { calls += 1; return calls }
            guard call == 1 else { return page == 1 ? [result] : [] }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let resumeNow = lock.withLock { () -> Bool in
                        if cancelledBeforeHold { return true }
                        held = continuation
                        return false
                    }
                    if resumeNow { continuation.resume(returning: nil) }
                    started.continuation.yield(())
                }
            } onCancel: {
                let continuation = self.lock.withLock { () -> CheckedContinuation<[MediaItem]?, Never>? in
                    self.cancelledBeforeHold = true
                    defer { self.held = nil }
                    return self.held
                }
                continuation?.resume(returning: nil)
            }
        }
    }

    @Test("production detail fixture exercises the loaded metadata transition")
    func productionDetailFixtureLoads() async throws {
        let client = TMDBClient(
            httpClient: MobileProductionSmokeHTTP(), apiKey: { "" },
            edge: URL(string: "https://fixture.invalid/tmdb/3")
        )
        let bundle = try await client.fullDetail(MediaIdentifier(550, .movie), region: "US")

        #expect(bundle.detail.tagline == "Loaded detail metadata")
        #expect(bundle.detail.posterPath == "/production-fixture-550.jpg")
        #expect(bundle.detail.watchProviders.map(\.name) == ["FixtureFlix"])
        #expect(bundle.detail.watchProviders.first?.variantIDs == [1796])
        #expect(bundle.detail.budget == 63_000_000)
        #expect(bundle.detail.revenue == 100_000_000)
    }

    @Test("retained Detail reauthorization performs one lightweight lookup before one primary bundle")
    func retainedDetailReauthorizationRequestCount() async throws {
        let http = CountingMobileDetailHTTP()
        let client = TMDBClient(
            httpClient: http, apiKey: { "" }, edge: URL(string: "https://fixture.invalid/tmdb/3")
        )
        let id = MediaIdentifier(550, .movie)

        let authorizedItem = try await client.item(id)
        _ = try await MobileDetailRetention.shared.bundle(
            for: id, client: client, authority: UUID().uuidString
        )

        #expect(authorizedItem.identifier == id)
        #expect(http.requests == 2,
                "reauthorization must not fetch a full Detail bundle and then fetch it again for presentation")
    }

    @Test("detail posters keep Web's 2:3 header geometry while metadata loads")
    func detailPosterGeometry() {
        let compact = MobileDetailHeaderLayout.posterSize(for: .compact)
        let regular = MobileDetailHeaderLayout.posterSize(for: .regular)

        #expect(compact == CGSize(width: 96, height: 144))
        #expect(regular == CGSize(width: 180, height: 270))
        #expect(compact.height / compact.width == 1.5)
        #expect(regular.height / regular.width == 1.5)
        #expect(MobileDetailHeaderLayout.gap(for: .compact) == 20)
        #expect(MobileDetailHeaderLayout.gap(for: .regular) == 40)
    }

    @Test("compact poster grids use two equal whole-card columns")
    func compactPosterGridColumns() {
        #expect(MobilePosterGridLayout.columns(.compact).count == 2)
        #expect(MobilePosterGridLayout.columns(.regular).count == 1)
    }

    /// A rail used to pass its record's status, so a saved series with an episode mark read "On your watchlist"
    /// wherever no rail passed a projected status, while Apple TV read "Watching". Every poster now makes Apple
    /// TV's decision from the library record and the episode store's marks.
    @Test("poster standing is Apple TV's decision on every shelf")
    @MainActor
    func posterStanding() async throws {
        let episodes = try EpisodeLibraryModel(path: ":memory:", deviceID: "mobiletest000001")
        let started = MediaIdentifier(70, .tv), saved = MediaIdentifier(71, .tv), seen = MediaIdentifier(72, .movie)
        let library = LibraryModel(store: InMemoryLibraryStore([
            LibraryRecord(id: started, status: .watchlist, addedAt: Date(), title: "Started", at: Date()),
            LibraryRecord(id: saved, status: .watchlist, addedAt: Date(), title: "Saved", at: Date()),
            LibraryRecord(id: seen, status: .watched, addedAt: Date(), title: "Seen", at: Date()),
        ]), deviceIdentity: { LibraryDeviceIdentityResolution(id: "mobiletest000001") })
        await library.refresh()
        let series = MediaItem(identifier: started, title: "Started", overview: "", posterPath: nil,
                               backdropPath: nil, voteAverage: 0, releaseDate: nil)
        _ = try await episodes.record(series: series, season: 1, episode: 1, progress: 0.3)
        let collections = await EpisodeLibraryCollections.load(library: library, episodes: episodes)
        let marks = MobileSeriesMarks()
        marks.replace(collections.markedSeries)

        #expect(MobilePosterStanding.resolve(started, record: library.record(started), marks: marks) == .watching)
        #expect(MobilePosterStanding.resolve(saved, record: library.record(saved), marks: marks) == .watchlist)
        #expect(MobilePosterStanding.resolve(seen, record: library.record(seen), marks: marks) == .watched)
        #expect(MobilePosterStanding.resolve(MediaIdentifier(73, .tv), record: nil, marks: marks) == nil)
        for id in [started, saved, seen] {
            let record = library.record(id)
            #expect(MobilePosterStanding.resolve(id, record: record, marks: marks)
                    == TitleStanding.of(record, started: collections.markedSeries.contains(id)))
        }
    }

    @Test("a series' mark redraws its own poster's badge, not another series'")
    @MainActor
    func seriesMarksAreObservedPerSeries() {
        let marks = MobileSeriesMarks()
        let shown = MediaIdentifier(80, .tv), other = MediaIdentifier(81, .tv)
        final class Fired: @unchecked Sendable { var value = false }
        func redraws(after change: () -> Void) -> Bool {
            let fired = Fired()
            withObservationTracking { _ = marks.isMarked(shown) } onChange: { fired.value = true }
            change()
            return fired.value
        }
        #expect(!redraws { marks.replace([other]) })
        #expect(redraws { marks.replace([other, shown]) })
        #expect(marks.isMarked(shown))
        #expect(!redraws { marks.replace([shown]) })
    }

    @Test("settings switch thumbs remain visible in both states")
    func settingsSwitchContrast() {
        #expect(contrast(UIColor(MobileTheme.background), UIColor(MobileTheme.accent)) > 4.5)
        #expect(contrast(UIColor(MobileTheme.foreground), UIColor(MobileTheme.line)) > 4.5)
    }

    @Test("page tabs share a full touch-sized height")
    func pageTabHeight() {
        #expect(MobileTabMetrics.minimumHeight >= 44)
    }

    @Test("Search exposes the complete web facet families")
    func searchFacetFamilies() {
        let facets = SearchFacet.catalog(mediaType: nil)
        #expect(Set(facets.map(\.group)) == Set(SearchFacet.Group.allCases))
        #expect(facets.contains { $0.id.hasPrefix("mood-") })
        #expect(facets.contains { $0.id.hasPrefix("recipe-") })
        #expect(facets.contains { $0.id.hasPrefix("genre-") })
        #expect(facets.contains { $0.id.hasPrefix("language-") })
        #expect(facets.contains { $0.id.hasPrefix("country-") })
        #expect(facets.contains { $0.id.hasPrefix("region-") })
        #expect(facets.contains { $0.id.hasPrefix("decade-") })
        #expect(facets.contains { $0.id.hasPrefix("rating-") })
    }

    @Test("Search facets form an Atlas query and People is a separate path")
    func searchFacetQueryAndPeoplePath() throws {
        let model = MobileSearchModel()
        let facets = SearchFacet.catalog(mediaType: .movie)
        model.toggle(try #require(facets.first { $0.id == "country-KR" }))
        model.toggle(try #require(facets.first { $0.id == "decade-1980" }))
        #expect(model.effectiveQuery == "Korean 1980s")
        #expect(AtlasFilter.titlesQuery(items: model.selectedFacets.flatMap(\.filterItems))
            == "sel=country:KR,decade:1980")

        model.query = "horror"
        #expect(model.effectiveQuery == "horror")
        model.toggle(try #require(facets.first { $0.id == "genre-27" }))
        #expect(model.effectiveQuery == "horror")

        model.setDestination(.people)
        #expect(model.destination == .people)
        #expect(model.selectedFacets.isEmpty)
        #expect(model.effectiveQuery == "horror")

        let mood = try #require(facets.first { $0.id == "mood-mind-bending" })
        #expect(mood.filterItems == [AtlasFilterItem("mood", "Mind-bending")])
    }

    @Test("local-only Search retires People synchronously and exposes titles only")
    func localOnlySearchRetiresPeople() {
        let model = MobileSearchModel()
        model.query = "Greta Gerwig"
        model.setDestination(.people)
        #expect(model.destination == .people)
        #expect(MobileSearchPresentation.destinations(allowsRemoteSearch: true) == [.explore, .people])

        model.restrictToTitleSearch()

        #expect(model.destination == .explore)
        #expect(model.query == "Greta Gerwig")
        #expect(model.phase == .idle)
        #expect(MobileSearchPresentation.destinations(allowsRemoteSearch: false) == [.explore])
        #expect(MobileSearchPresentation.destination(.people, allowsRemoteSearch: false) == .explore)
        #expect(MobileLocalization.string(
            "Search this profile’s library", locale: Locale(identifier: "es")
        ) == "Buscar en la biblioteca de este perfil")
        #expect(MobileLocalization.string(
            "For privacy, this profile searches only titles already synced to its library.",
            locale: Locale(identifier: "sv")
        ).hasPrefix("Av integritetsskäl"))
    }

    @Test("mounted Search retires a held Owner People request on Kid replacement", .timeLimit(.minutes(1)))
    func mountedSearchRetiresPeopleOnKidReplacement() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        let library = try #require(fixture.state.library)
        let model = MobileSearchModel()
        model.query = "Greta Gerwig"
        model.setDestination(.people)
        await fixture.edge.holdSearch()
        let mounted = try MountedMobileSearch(state: fixture.state, library: library, model: model)
        defer { mounted.close() }

        #expect(await mounted.waitUntil {
            // The HTTP boundary is actor-owned; the mounted view's loading phase is the synchronous proof that
            // its production task was admitted. The request count below proves that task reached the provider.
            model.phase == .loading
        })
        // The edge resumes this when the held request actually parks at the HTTP boundary.
        await fixture.edge.waitForSearch()
        try #require(await fixture.edge.discoveryRequests == 1)
        #expect(await mounted.waitUntil { mounted.snapshot?.showsDestinationMenu == true })
        let session = try #require(fixture.state.pairedLibrarySession)
        #expect(await session.selectProfile(MobileCommandFixture.kid) == .activated)
        #expect(await mounted.waitUntil { model.destination == .explore })
        // The profile switch clears the query; the Kid lands on titles-only Search with no People menu.
        #expect(await mounted.waitUntil {
            mounted.snapshot == .init(
                destination: .explore, allowsRemoteSearch: true, showsDestinationMenu: false,
                showsLocalOnlyLanding: false, phase: .idle
            )
        })
        #expect(await fixture.edge.discoveryRequests == 1)

        await fixture.edge.releaseSearch()
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.destination == .explore)
        #expect(model.visibleItems.isEmpty, "the released Owner result must not replace the Kid presentation")
        #expect(mounted.snapshot?.phase == .idle)
        #expect(await fixture.edge.discoveryRequests == 1, "the Kid replacement never asks TMDB search")

        #expect(await session.selectProfile(MobileCommandFixture.owner, ownerPIN: "1234") == .activated)
        #expect(await mounted.waitUntil { fixture.state.allowsRemoteSearch })
        #expect(await mounted.waitUntil { mounted.snapshot?.showsDestinationMenu == true })
    }

    @Test("credential handoffs retire with real Owner to Kid authority replacement")
    func credentialHandoffsRetireOnProfileReplacement() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        let session = try #require(fixture.state.pairedLibrarySession)

        let origin = URL(string: "https://d.den.example")
        #expect(MobileCredentialHandoffPresentation.current(session, origin: nil) == nil,
                "a build with no Den Web offers no credential handoff")
        let owner = try #require(MobileCredentialHandoffPresentation.current(session, origin: origin))
        for (url, fragment) in [(owner.metadataURL, "connections"), (owner.appleTVAccessURL, "advanced")] {
            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            #expect(components.scheme == "https")
            #expect(components.host == "d.den.example")
            #expect(components.path == "/settings")
            #expect(components.fragment == fragment)
            #expect(components.query == nil)
            #expect(components.user == nil)
            #expect(components.password == nil)
        }
        #expect(MobileLocalization.string(
            MobileCredentialHandoffPresentation.appleTVAccessLabel,
            locale: Locale(identifier: "es")
        ) == "Administrar el acceso fuera de casa de Apple TV en la web")
        #expect(MobileLocalization.string(
            MobileCredentialHandoffPresentation.appleTVAccessHint,
            locale: Locale(identifier: "sv")
        ).contains("ändrar inte åtkomsttoken"))
        #expect(!MobileCredentialHandoffPresentation.admitted(
            isReady: true, canManageDevices: true, isSelectingProfile: true
        ))

        #expect(await session.selectProfile(MobileCommandFixture.kid) == .activated)
        #expect(MobileCredentialHandoffPresentation.current(session, origin: origin) == nil)
    }

    @Test("mounted policy-restricted Search refuses an injected People destination without a TMDB request",
          .timeLimit(.minutes(1)))
    func mountedLocalOnlySearchRefusesPeople() async throws {
        let fixture = try await MobileCommandFixture.open(kidTitle: true)
        defer { fixture.close() }
        let library = try #require(fixture.state.library)
        let model = MobileSearchModel()
        model.query = "Greta Gerwig"
        model.setDestination(.people)
        let mounted = try MountedMobileSearch(state: fixture.state, library: library, model: model)
        defer { mounted.close() }

        #expect(await mounted.waitUntil { model.destination == .explore })
        #expect(await mounted.waitUntil {
            mounted.snapshot?.destination == .explore
                && mounted.snapshot?.allowsRemoteSearch == true
                && mounted.snapshot?.showsDestinationMenu == false
        })
        #expect(await fixture.edge.discoveryRequests == 0)
    }

    @Test("Search retains one bounded slice and identical snapshots do not publish")
    func searchSlicesAndUnchangedPublication() {
        let model = MobileSearchModel()
        let items = (1...61).map { id in
            SearchItem.media(MediaItem(
                identifier: MediaIdentifier(id, .movie), title: "Movie \(id)", overview: "",
                posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
            ))
        }

        model.replaceResults(items)
        #expect(model.visibleItems.count == 24)
        let firstRevision = model.publicationRevision
        model.replaceResults(items)
        #expect(model.publicationRevision == firstRevision)

        model.loadNextVisibleSlice()
        #expect(model.visibleItems.count == 48)
        let expandedWindow = model.visibleLimit
        model.replaceResults(Array(items.prefix(55)), resetsWindow: false)
        #expect(model.visibleLimit == expandedWindow,
                "a progressive settled snapshot must not collapse the user's admitted window")
        model.loadNextVisibleSlice()
        #expect(model.visibleItems.count == 55)
        #expect(!model.hasMoreVisibleItems)
    }

    private static func facetPager(pages: Int, perPage: Int, denied: Set<Int> = []) -> MobileFacetPager {
        { page in
            guard page <= pages else { return MobileFacetPage(items: [], isEnd: true) }
            let ids = ((page - 1) * perPage + 1)...(page * perPage)
            let items = ids.filter { !denied.contains($0) }.map {
                MediaItem(identifier: MediaIdentifier($0, .movie), title: "Movie \($0)", overview: "",
                          posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
            }
            return MobileFacetPage(items: items, isEnd: false)
        }
    }

    /// Scrolls to the bottom the way the grid's sentinel does: ask for the next slice until there is none.
    private func scrollToEnd(_ model: MobileSearchModel) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while model.hasMoreVisibleItems, ContinuousClock.now < deadline {
            model.loadNextVisibleSlice()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("a facet with more than 100 matches keeps loading pages on scroll")
    func facetBrowsePagesPastOneHundred() async throws {
        let model = MobileSearchModel()
        model.toggle(try #require(SearchFacet.catalog(mediaType: nil).first { $0.id == "genre-27" }))
        await model.search(
            state: MobileAppState(testingLibrarySeed: []), access: .remote,
            facetPagerOverride: Self.facetPager(pages: 6, perPage: 30)
        )
        #expect(model.visibleItems.count == 24, "the first window is one slice")
        await scrollToEnd(model)
        #expect(model.visibleItems.count == 180)
        #expect(!model.hasMoreVisibleItems)
        #expect(model.facetBrowse.ended)
    }

    @Test("a facet page the viewer may not see is skipped, not the end of the scroll")
    func facetBrowseSkipsAFullyHiddenPage() async throws {
        let model = MobileSearchModel()
        model.toggle(try #require(SearchFacet.catalog(mediaType: nil).first { $0.id == "genre-27" }))
        let hidden = Set(31...60)
        await model.search(
            state: MobileAppState(testingLibrarySeed: []), access: .remote,
            facetPagerOverride: Self.facetPager(pages: 3, perPage: 30, denied: hidden),
            permits: { !hidden.contains(Int($0.id.rawValue)) }
        )
        await scrollToEnd(model)
        #expect(model.visibleItems.count == 60)
        #expect(!model.hasMoreVisibleItems)
    }

    @Test("Search progressive snapshots never remove presentation metadata")
    func searchSnapshotsDoNotRegressPosters() throws {
        let id = MediaIdentifier(91_001, .movie)
        let rich = SearchItem.media(MediaItem(
            identifier: id, title: "The Result", overview: "Already hydrated",
            posterPath: "/poster.jpg", backdropPath: "/backdrop.jpg", voteAverage: 8.2,
            releaseDate: Date(timeIntervalSince1970: 1_700_000_000), genreIDs: [18],
            originalLanguage: "en", popularity: 100, ratingSource: .tmdb, voteCount: 500
        ))
        let sparse = SearchItem.media(MediaItem(
            identifier: id, title: "The Result", overview: "", posterPath: nil,
            backdropPath: nil, voteAverage: 0, releaseDate: nil
        ))
        let model = MobileSearchModel()
        model.replaceResults([rich])
        model.replaceResults([sparse], resetsWindow: false)

        guard case .media(let kept) = try #require(model.visibleItems.first) else {
            Issue.record("expected a media result")
            return
        }
        #expect(kept.posterPath == "/poster.jpg")
        #expect(kept.backdropPath == "/backdrop.jpg")
        #expect(kept.overview == "Already hydrated")
        #expect(kept.voteAverage == 8.2)
        #expect(kept.genreIDs == [18])
    }

    @Test("Search enrichment does not reshuffle cards already on screen")
    func searchSnapshotsKeepPaintedOrder() {
        func item(_ id: Int, poster: String? = nil) -> SearchItem {
            .media(MediaItem(
                identifier: MediaIdentifier(id, .movie), title: "Movie \(id)", overview: "",
                posterPath: poster, backdropPath: nil, voteAverage: 0, releaseDate: nil
            ))
        }
        let model = MobileSearchModel()
        model.replaceResults([item(1, poster: "/one.jpg"), item(2), item(3)])
        model.replaceResults(
            [item(3, poster: "/three.jpg"), item(2, poster: "/two.jpg"), item(1)],
            resetsWindow: false, preservesExistingOrder: true
        )
        #expect(model.visibleItems.map(\.id) == [item(1).id, item(2).id, item(3).id])
        guard case .media(let first) = model.visibleItems[0] else {
            Issue.record("expected media result")
            return
        }
        #expect(first.posterPath == "/one.jpg", "a sparse repaint must preserve known artwork")
    }

    @Test("Search caches stay warm only inside the same add-on authority")
    func searchCachesAreAuthorityScoped() async {
        let pool = MobileSearchCachePool()
        let first = await pool.entry(for: "profile-a|atlas")
        let revisit = await pool.entry(for: "profile-a|atlas")
        let other = await pool.entry(for: "profile-b|atlas")

        #expect(first.hydration === revisit.hydration)
        #expect(first.results === revisit.results)
        #expect(first.hydration !== other.hydration)
        #expect(first.results !== other.results)
    }

    @Test("Search owner cancels superseded work")
    func searchCancelsSupersededWork() async {
        let model = MobileSearchModel()
        let cancelled = LockedFlag()
        let started = AsyncStream.makeStream(of: Void.self)
        let first = Task { @MainActor in
            await model.runOwned {
                await withTaskCancellationHandler {
                    started.continuation.yield(())
                    try? await Task.sleep(for: .seconds(30))
                } onCancel: {
                    cancelled.set()
                }
            }
        }
        for await _ in started.stream { break }
        model.inputChanged()
        _ = await first.value
        #expect(cancelled.isSet)
    }

    @Test("same-profile policy replacement clears Search immediately and fences late cards")
    func searchPolicyReplacementFencesLateCards() async throws {
        let retained = SearchItem.media(MediaItem(
            identifier: MediaIdentifier(76_001, .movie), title: "Retained", overview: "Old policy",
            posterPath: "/retained.jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil
        ))
        let late = SearchItem.media(MediaItem(
            identifier: MediaIdentifier(76_002, .movie), title: "Late", overview: "Old request",
            posterPath: "/late.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil
        ))
        let restored = SearchItem.media(MediaItem(
            identifier: MediaIdentifier(76_003, .movie), title: "Restored", overview: "New policy",
            posterPath: "/restored.jpg", backdropPath: nil, voteAverage: 9, releaseDate: nil
        ))
        let model = MobileSearchModel()
        model.query = "policy"
        let facet = try #require(SearchFacet.catalog(mediaType: nil).first)
        model.toggle(facet)
        model.replaceResults([retained])
        let old = AsyncThrowingStream.makeStream(of: [SearchItem].self, throwing: Error.self)
        let state = MobileAppState(testingLibrarySeed: [])
        let request = Task { @MainActor in
            await model.search(
                state: state, access: .syncedLibraryOnly([]), snapshotOverride: old.stream,
                presentationRevision: 1, policyRevision: 1
            )
        }
        while !model.isRefreshing { await Task.yield() }

        #expect(model.phase(forPresentationRevision: 2) == .loading)
        #expect(model.visibleItems(forPresentationRevision: 2).isEmpty,
                "the render path must fail closed before SwiftUI delivers its onChange callback")
        model.resetForPresentationAuthorityChange(
            presentationRevision: 2, policyRevision: 2, permits: { _ in false }
        )
        #expect(model.visibleItems.isEmpty,
                "cards authorized by the former policy must disappear in the synchronous revision callback")
        #expect(model.query == "policy")
        #expect(model.selectedFacets == [facet])
        #expect(model.visibleLimit == 24)
        #expect(model.phase == .loading)

        old.continuation.yield([late])
        old.continuation.finish()
        await request.value
        try? await Task.sleep(for: .milliseconds(30))
        #expect(model.visibleItems.isEmpty, "a late stream from the former policy cannot repaint the grid")
        #expect(model.phase == .loading)

        let fresh = AsyncThrowingStream.makeStream(of: [SearchItem].self, throwing: Error.self)
        let reload = Task { @MainActor in
            await model.search(
                state: state, access: .syncedLibraryOnly([]), snapshotOverride: fresh.stream,
                presentationRevision: 2, policyRevision: 2
            )
        }
        fresh.continuation.yield([restored])
        fresh.continuation.finish()
        await reload.value
        #expect(model.visibleItems == [restored], "the retained query must recover through a fresh authorized load")
    }

    @Test("Search keeps the fresh policy request when SwiftUI delivers onChange after task start")
    func searchLatePolicyCallbackKeepsFreshRequest() async {
        let restored = SearchItem.media(MediaItem(
            identifier: MediaIdentifier(76_004, .movie), title: "Restored", overview: "New policy",
            posterPath: "/restored.jpg", backdropPath: nil, voteAverage: 9, releaseDate: nil
        ))
        let model = MobileSearchModel()
        model.query = "policy"
        let stream = AsyncThrowingStream.makeStream(of: [SearchItem].self, throwing: Error.self)
        let state = MobileAppState(testingLibrarySeed: [])
        let request = Task { @MainActor in
            await model.search(
                state: state, access: .syncedLibraryOnly([]), snapshotOverride: stream.stream,
                presentationRevision: 2, policyRevision: 2
            )
        }
        while model.phase != .loading { await Task.yield() }

        model.resetForPresentationAuthorityChange(
            presentationRevision: 2, policyRevision: 2, permits: { _ in true }
        )
        stream.continuation.yield([restored])
        stream.continuation.finish()
        await request.value

        #expect(model.visibleItems(forPresentationRevision: 2) == [restored])
    }

    @Test("an approval-only Search edit retires revoked cards and restores a newly approved result")
    func searchApprovalEditRetiresAndRestores() async {
        let kept = SearchItem.media(MediaItem(
            identifier: MediaIdentifier(76_010, .movie), title: "Kept", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        ))
        let revoked = SearchItem.media(MediaItem(
            identifier: MediaIdentifier(76_011, .movie), title: "Revoked", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        ))
        let model = MobileSearchModel()
        model.query = "policy"
        let stream = AsyncThrowingStream.makeStream(of: [SearchItem].self, throwing: Error.self)
        let state = MobileAppState(testingLibrarySeed: [])
        let request = Task { @MainActor in
            await model.search(
                state: state, access: .syncedLibraryOnly([]), snapshotOverride: stream.stream,
                presentationRevision: 10, policyRevision: 4, restoreRevision: 0
            )
        }
        stream.continuation.yield([kept, revoked])
        stream.continuation.finish()
        await request.value
        let publication = model.publicationRevision

        #expect(model.visibleItems(forPresentationRevision: 11).isEmpty)
        let needsReload = model.resetForPresentationAuthorityChange(
            presentationRevision: 11, policyRevision: 4, restoreRevision: 0,
            permits: { $0 == MediaIdentifier(76_010, .movie) }
        )

        #expect(model.visibleItems(forPresentationRevision: 11) == [kept])
        #expect(model.phase(forPresentationRevision: 11) == .loaded([kept]))
        #expect(model.publicationRevision == publication + 1)
        #expect(!needsReload, "a pure revocation must finish with the bounded synchronous filter")

        let restored = SearchItem.media(MediaItem(
            identifier: MediaIdentifier(76_012, .movie), title: "Restored approval", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        ))
        let restoredStream = AsyncThrowingStream.makeStream(of: [SearchItem].self, throwing: Error.self)
        let restoredRequest = Task { @MainActor in
            await model.search(
                state: state, access: .syncedLibraryOnly([]), snapshotOverride: restoredStream.stream,
                presentationRevision: 12, policyRevision: 4, restoreRevision: 1,
                permits: { $0 != MediaIdentifier(76_011, .movie) }
            )
        }
        restoredStream.continuation.yield([kept, revoked, restored])
        restoredStream.continuation.finish()
        await restoredRequest.value

        #expect(model.visibleItems(forPresentationRevision: 12) == [kept, restored])
        #expect(model.query == "policy", "approval recovery keeps the query and scroll destination")
    }

    @Test("pure revocation keeps a held local Search query and filters its first snapshot")
    func searchRevocationBeforeFirstSnapshotKeepsAuthorizedResults() async {
        let kept = SearchItem.media(MediaItem(
            identifier: MediaIdentifier(76_014, .movie), title: "Kept", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        ))
        let revoked = SearchItem.media(MediaItem(
            identifier: MediaIdentifier(76_015, .movie), title: "Revoked", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        ))
        let allowed = Mutex(Set([
            MediaIdentifier(76_014, .movie), MediaIdentifier(76_015, .movie),
        ]))
        let stream = AsyncThrowingStream.makeStream(of: [SearchItem].self, throwing: Error.self)
        let model = MobileSearchModel()
        model.query = "policy"
        let state = MobileAppState(testingLibrarySeed: [])
        let request = Task { @MainActor in
            await model.search(
                state: state, access: .syncedLibraryOnly([]), snapshotOverride: stream.stream,
                presentationRevision: 10, policyRevision: 4, restoreRevision: 0,
                permits: { id in allowed.withLock { $0.contains(id) } }
            )
        }
        while model.phase != .loading { await Task.yield() }

        allowed.withLock { $0 = [MediaIdentifier(76_014, .movie)] }
        #expect(!model.resetForPresentationAuthorityChange(
            presentationRevision: 11, policyRevision: 4, restoreRevision: 0,
            permits: { $0 == MediaIdentifier(76_014, .movie) }
        ))
        stream.continuation.yield([kept, revoked])
        stream.continuation.finish()
        await request.value

        #expect(model.visibleItems(forPresentationRevision: 11) == [kept])
    }

    @Test("pure revocation live-filters a snapshot already queued for the next frame")
    func searchRevocationFiltersQueuedSnapshot() async {
        let keptID = MediaIdentifier(76_016, .movie)
        let revokedID = MediaIdentifier(76_017, .movie)
        let kept = SearchItem.media(MediaItem(
            identifier: keptID, title: "Kept queued", overview: "", posterPath: nil,
            backdropPath: nil, voteAverage: 0, releaseDate: nil
        ))
        let revoked = SearchItem.media(MediaItem(
            identifier: revokedID, title: "Revoked queued", overview: "", posterPath: nil,
            backdropPath: nil, voteAverage: 0, releaseDate: nil
        ))
        let allowed = Mutex(Set([keptID, revokedID]))
        let stream = AsyncThrowingStream.makeStream(of: [SearchItem].self, throwing: Error.self)
        let model = MobileSearchModel()
        model.query = "queued"
        let state = MobileAppState(testingLibrarySeed: [])
        let request = Task { @MainActor in
            await model.search(
                state: state, access: .syncedLibraryOnly([]), snapshotOverride: stream.stream,
                presentationRevision: 20, policyRevision: 7, restoreRevision: 0,
                permits: { id in allowed.withLock { $0.contains(id) } }
            )
        }
        while model.phase != .loading { await Task.yield() }
        stream.continuation.yield([kept, revoked])
        while !model.hasPendingSnapshotForTesting { await Task.yield() }

        allowed.withLock { $0 = [keptID] }
        #expect(!model.resetForPresentationAuthorityChange(
            presentationRevision: 21, policyRevision: 7, restoreRevision: 0,
            permits: { $0 == keptID }
        ))
        stream.continuation.finish()
        await request.value

        #expect(model.visibleItems(forPresentationRevision: 21) == [kept])
    }

    @Test("restored approval re-projects the real synced-library Search source without HTTP")
    func searchApprovalRestorationUsesLocalProductionPath() async throws {
        let kept = record(76_020, .movie, "Policy kept")
        let restored = record(76_021, .movie, "Policy restored")
        let http = CountingMobileDetailHTTP()
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: http, testingLibrarySeed: [kept, restored]
        )
        let library = try #require(state.library)
        await library.refresh()
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 9, unknownRatings: .block)
        _ = resolver.activateKid(
            identity: "approval-search", policy: policy, approved: [kept.id]
        )
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))

        let model = MobileSearchModel()
        model.query = "policy"
        await model.search(
            state: state, access: .syncedLibraryOnly(library.searchableItems),
            presentationRevision: library.presentationRevision,
            policyRevision: library.presentationPolicyRevision,
            restoreRevision: library.presentationRestoreRevision,
            permits: library.permitsPresentation
        )
        #expect(model.visibleItems.map(\.id) == [SearchItem.media(kept.displayItem).id])
        let requestsBeforeRestoration = http.requests

        _ = resolver.activateKid(
            identity: "approval-search", policy: policy, approved: [kept.id, restored.id]
        )
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let needsReload = model.resetForPresentationAuthorityChange(
            presentationRevision: library.presentationRevision,
            policyRevision: library.presentationPolicyRevision,
            restoreRevision: library.presentationRestoreRevision,
            permits: library.permitsPresentation
        )
        #expect(needsReload)
        await model.search(
            state: state, access: .syncedLibraryOnly(library.searchableItems),
            presentationRevision: library.presentationRevision,
            policyRevision: library.presentationPolicyRevision,
            restoreRevision: library.presentationRestoreRevision,
            permits: library.permitsPresentation
        )

        #expect(Set(model.visibleItems.map(\.id)) == Set([
            SearchItem.media(kept.displayItem).id, SearchItem.media(restored.displayItem).id,
        ]))
        #expect(http.requests == requestsBeforeRestoration,
                "Kid approval restoration must remain a local library projection")
    }

    @Test("fresh policy evidence re-projects the real local Search source without HTTP")
    func searchPolicyAdmissionUsesLocalProductionPath() async throws {
        let kept = record(76_030, .movie, "Policy kept")
        let admitted = record(76_031, .movie, "Policy admitted")
        let http = CountingMobileDetailHTTP()
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: http, testingLibrarySeed: [kept, admitted]
        )
        let library = try #require(state.library)
        await library.refresh()
        let resolver = PairedTitleMetadataResolver()
        let scope = resolver.activateKid(
            identity: "policy-search", policy: .init(maximumAge: 9, unknownRatings: .block),
            approved: [kept.id]
        )
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let model = MobileSearchModel()
        model.query = "policy"
        await model.search(
            state: state, access: .syncedLibraryOnly(library.searchableItems),
            presentationRevision: library.presentationRevision,
            policyRevision: library.presentationPolicyRevision,
            restoreRevision: library.presentationRestoreRevision,
            permits: library.permitsPresentation
        )
        #expect(model.visibleItems.map(\.id) == [SearchItem.media(kept.displayItem).id])
        let rawRevision = library.searchableContentRevision
        let requestsBeforeAdmission = http.requests

        let admissionAuthority = library.presentationAuthorityRevision(for: admitted.id)
        #expect(library.admitPresentation(
            admitted.id, scope: scope, ifCurrent: admissionAuthority
        ) != nil)
        #expect(library.searchableContentRevision == rawRevision)
        #expect(model.resetForPresentationAuthorityChange(
            presentationRevision: library.presentationRevision,
            policyRevision: library.presentationPolicyRevision,
            restoreRevision: library.presentationRestoreRevision,
            permits: library.permitsPresentation
        ))
        await model.search(
            state: state, access: .syncedLibraryOnly(library.searchableItems),
            presentationRevision: library.presentationRevision,
            policyRevision: library.presentationPolicyRevision,
            restoreRevision: library.presentationRestoreRevision,
            permits: library.permitsPresentation
        )

        #expect(Set(model.visibleItems.map(\.id)) == Set([
            SearchItem.media(kept.displayItem).id, SearchItem.media(admitted.displayItem).id,
        ]))
        #expect(http.requests == requestsBeforeAdmission,
                "fresh Kid policy evidence must only re-project the local library")
    }

    @Test("Detail presentation leases retire and recover without work for identical authority")
    func detailPresentationLeaseTracksPolicyRevision() throws {
        let id = MediaIdentifier(76_100, .movie)
        let item = MediaItem(
            identifier: id, title: "Policy title", overview: "Authorized copy",
            posterPath: "/policy.jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil
        )
        let resolver = PairedTitleMetadataResolver()
        let library = LibraryModel(store: InMemoryLibraryStore())

        _ = resolver.activateUnrestricted(identity: "same-profile")
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let first = try #require(MobileDetailPresentation(item: item, library: library))
        #expect(first.current(in: library))

        _ = resolver.activateKid(
            identity: "same-profile",
            policy: .init(maximumAge: 9, unknownRatings: .block), approved: []
        )
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        #expect(!first.current(in: library), "the retained rich page must retire before any replacement lookup")
        #expect(MobileDetailPresentation(item: item, library: library) == nil)

        _ = resolver.activateUnrestricted(identity: "same-profile")
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let recovered = try #require(MobileDetailPresentation(item: item, library: library))
        #expect(recovered.current(in: library))
        let restoredRevision = library.presentationRevision

        _ = resolver.activateUnrestricted(identity: "same-profile")
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        #expect(library.presentationRevision == restoredRevision,
                "an identical control refresh must not schedule Detail recomputation or network work")
        #expect(recovered.current(in: library))
    }

    @Test("Mobile Search snapshot bridge publishes without duplicating an identical settled answer")
    func mobileSearchSnapshotBridge() async throws {
        let item = MediaItem(
            identifier: MediaIdentifier(77_001, .movie), title: "Progressive Match", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let state = MobileAppState(testingLibrarySeed: [])
        var snapshots: [[SearchItem]] = []
        for try await snapshot in state.searchSnapshots(
            "progressive", scope: .all, access: .syncedLibraryOnly([item]),
            includesPreliminaryTitles: true
        ) {
            snapshots.append(snapshot)
        }
        #expect(snapshots == [[.media(item)]])
    }

    @Test("Mobile Search progressively publishes multiple transport snapshots")
    func mobileSearchProgressivelyPublishesSnapshots() async {
        let first = MediaItem(
            identifier: MediaIdentifier(77_101, .movie), title: "First", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let second = MediaItem(
            identifier: MediaIdentifier(77_102, .movie), title: "Second", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let channel = AsyncThrowingStream.makeStream(of: [SearchItem].self, throwing: Error.self)
        let snapshots = channel.stream
        let model = MobileSearchModel()
        model.query = "progressive"
        let state = MobileAppState(testingLibrarySeed: [])
        let search = Task { @MainActor in
            await model.search(
                state: state, access: .syncedLibraryOnly([]), snapshotOverride: snapshots
            )
        }

        channel.continuation.yield([.media(first)])
        // The model intentionally publishes at most once per display frame; yielding the executor is not a frame.
        for _ in 0..<100 where model.visibleItems.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.visibleItems == [.media(first)])
        let firstRevision = model.publicationRevision

        channel.continuation.yield([.media(first), .media(second)])
        channel.continuation.finish()
        await search.value
        #expect(model.visibleItems == [.media(first), .media(second)])
        #expect(model.publicationRevision > firstRevision)
    }

    @Test("Detail primary bundle is retained by primitive identity")
    func detailPrimaryRetention() async throws {
        let http = CountingMobileDetailHTTP()
        let client = TMDBClient(
            httpClient: http, apiKey: { "" }, edge: URL(string: "https://fixture.invalid/tmdb/3")
        )
        let id = MediaIdentifier(550, .movie)
        let authority = UUID().uuidString

        _ = try await MobileDetailRetention.shared.bundle(for: id, client: client, authority: authority)
        _ = try await MobileDetailRetention.shared.bundle(for: id, client: client, authority: authority)
        #expect(http.requests == 1)

        _ = try await MobileDetailRetention.shared.bundle(for: id, client: client, authority: "other-region")
        #expect(http.requests == 2, "a different metadata authority must never reuse the first region's bundle")

        let now = Date(timeIntervalSince1970: 10_000)
        _ = try await MobileDetailRetention.shared.bundle(
            for: id, client: client, authority: "fresh", now: now, lifetime: 60
        )
        _ = try await MobileDetailRetention.shared.bundle(
            for: id, client: client, authority: "fresh", now: now.addingTimeInterval(61), lifetime: 60
        )
        #expect(http.requests == 4, "process retention must return to the HTTP cache after its short UI lifetime")
    }

    @Test("Pull-to-refresh refetches the retained bundle without blanking the loaded title")
    func detailRefreshBypassesRetention() async {
        let http = CountingMobileDetailHTTP()
        let client = TMDBClient(
            httpClient: http, apiKey: { "" }, edge: URL(string: "https://fixture.invalid/tmdb/3")
        )
        let model = MobileDetailModel()
        let id = MediaIdentifier(550, .movie)
        let authority = UUID().uuidString

        await model.load(client: client, identifier: id, allowsDiscovery: true, retentionAuthority: authority)
        await model.load(client: client, identifier: id, allowsDiscovery: true, retentionAuthority: authority)
        let retained = http.requests
        #expect(retained == 1, "an ordinary reload inside the retention window must not refetch")

        await model.load(
            client: client, identifier: id, allowsDiscovery: true, retentionAuthority: authority, refreshing: true
        )
        #expect(http.requests == retained * 2, "a refresh must go past the retained bundle")
        guard case .loaded = model.phase else {
            Issue.record("a refresh must leave the title loaded")
            return
        }
    }

    @Test("Detail region authority selects and retains only that region's providers")
    func detailRegionAuthority() async throws {
        let http = CountingMobileDetailHTTP()
        let client = TMDBClient(
            httpClient: http, apiKey: { "" }, edge: URL(string: "https://fixture.invalid/tmdb/3")
        )
        let retention = MobileDetailRetention()
        let id = MediaIdentifier(550, .movie)

        let us = try await retention.bundle(
            for: id, client: client, authority: "profile:one:US", region: "US"
        )
        let fi = try await retention.bundle(
            for: id, client: client, authority: "profile:one:FI", region: "FI"
        )

        #expect(us.detail.watchProviders.map(\.name) == ["FixtureFlix"])
        #expect(fi.detail.watchProviders.map(\.name) == ["FixtureFlix FI"])
        #expect(http.requests == 2)
    }

    @Test("Detail provider partial failure retries only the regional provider lane")
    func detailProviderRecovery() async throws {
        let http = ProviderRecoveryHTTP()
        let client = TMDBClient(
            httpClient: http, apiKey: { "" }, edge: URL(string: "https://fixture.invalid/tmdb/3")
        )
        let model = MobileDetailModel()
        let id = MediaIdentifier(550, .movie)
        let authority = UUID().uuidString

        await model.load(
            client: client, identifier: id, allowsDiscovery: true, region: "US",
            retentionAuthority: authority
        )
        #expect(model.providerPhase == .failed)

        await model.retryProviders(client: client, identifier: id, region: "US", authority: authority)
        await model.waitForProviderRetry()
        #expect(model.providerPhase == .ready([
            WatchProvider(id: 8, name: "Recovered Flix", logoPath: nil),
        ]))
        guard case .loaded = model.phase else {
            Issue.record("provider recovery must not restart or replace the usable base detail")
            return
        }
        #expect(http.requestCounts.initial == 1)
        #expect(http.requestCounts.retry == 1)

        model.invalidate()
        await model.load(
            client: client, identifier: id, allowsDiscovery: true, region: "US",
            retentionAuthority: authority
        )
        #expect(model.providerPhase == .ready([
            WatchProvider(id: 8, name: "Recovered Flix", logoPath: nil),
        ]), "same-authority resume must restore the retained recovery")

        let reopened = MobileDetailModel()
        await reopened.load(
            client: client, identifier: id, allowsDiscovery: true, region: "US",
            retentionAuthority: authority
        )
        #expect(reopened.providerPhase == .ready([
            WatchProvider(id: 8, name: "Recovered Flix", logoPath: nil),
        ]))
        #expect(http.requestCounts.initial == 1)
        #expect(http.requestCounts.retry == 1)
    }

    @Test("Same-authority resume restores resolved and failed provider presentation")
    func detailProviderResume() async {
        let id = MediaIdentifier(550, .movie)
        let resolvedClient = TMDBClient(
            httpClient: MobileProductionSmokeHTTP(), apiKey: { "" },
            edge: URL(string: "https://fixture.invalid/tmdb/3")
        )
        let resolved = MobileDetailModel()
        let resolvedAuthority = UUID().uuidString
        await resolved.load(
            client: resolvedClient, identifier: id, allowsDiscovery: true, region: "US",
            retentionAuthority: resolvedAuthority
        )
        resolved.invalidate()
        await resolved.load(
            client: resolvedClient, identifier: id, allowsDiscovery: true, region: "US",
            retentionAuthority: resolvedAuthority
        )
        guard case .ready(let providers) = resolved.providerPhase else {
            Issue.record("resolved providers disappeared after same-authority resume")
            return
        }
        #expect(providers.map(\.id) == [8])

        let failedClient = TMDBClient(
            httpClient: ProviderRecoveryHTTP(), apiKey: { "" },
            edge: URL(string: "https://fixture.invalid/tmdb/3")
        )
        let failed = MobileDetailModel()
        let failedAuthority = UUID().uuidString
        await failed.load(
            client: failedClient, identifier: id, allowsDiscovery: true, region: "US",
            retentionAuthority: failedAuthority
        )
        failed.invalidate()
        await failed.load(
            client: failedClient, identifier: id, allowsDiscovery: true, region: "US",
            retentionAuthority: failedAuthority
        )
        #expect(failed.providerPhase == .failed,
                "a failed append must restore its Retry instead of becoming a false empty state")
    }

    @Test("Authoritative empty providers stay empty without a false recovery notice")
    func detailProviderAuthoritativeEmpty() async {
        let client = TMDBClient(
            httpClient: AuthoritativeEmptyProviderHTTP(), apiKey: { "" },
            edge: URL(string: "https://fixture.invalid/tmdb/3")
        )
        let model = MobileDetailModel()
        await model.load(
            client: client, identifier: MediaIdentifier(550, .movie), allowsDiscovery: true,
            region: "US", retentionAuthority: UUID().uuidString
        )
        #expect(model.providerPhase == .ready([]))
        guard case .loaded(let bundle) = model.phase else {
            Issue.record("authoritative empty provider data must keep the usable production bundle")
            return
        }
        #expect(bundle.detail.productionCompanies == ["Fixture Studio"])
        #expect(bundle.watchProvidersResolved)
    }

    @Test("Late provider retry cannot republish after authority retirement")
    func detailProviderRetryRetirement() async throws {
        let probe = ProviderRetryProbe()
        let http = ProviderRecoveryHTTP(probe: probe)
        let client = TMDBClient(
            httpClient: http, apiKey: { "" }, edge: URL(string: "https://fixture.invalid/tmdb/3")
        )
        let model = MobileDetailModel()
        let id = MediaIdentifier(550, .movie)
        let authority = UUID().uuidString
        await model.load(
            client: client, identifier: id, allowsDiscovery: true, region: "US",
            retentionAuthority: authority
        )

        await model.retryProviders(client: client, identifier: id, region: "US", authority: authority)
        for await _ in probe.started { break }
        model.invalidate()
        for _ in 0..<20 where http.requestCounts.cancelled == 0 { await Task.yield() }
        #expect(http.requestCounts.cancelled == 1)
        await http.release()
        for _ in 0..<20 { await Task.yield() }

        #expect(model.providerPhase == .idle)
    }

    @Test("Detail primary coalescing cancels transport only after its last waiter leaves")
    func detailPrimaryWaiterCancellation() async {
        let probe = DetailCancellationProbe()
        let client = TMDBClient(
            httpClient: BlockingMobileDetailHTTP(probe: probe), apiKey: { "" },
            edge: URL(string: "https://fixture.invalid/tmdb/3")
        )
        let retention = MobileDetailRetention()
        let id = MediaIdentifier(88_101, .movie)
        let authority = UUID().uuidString
        let first = Task { try await retention.bundle(for: id, client: client, authority: authority) }
        for await _ in probe.started { break }
        let second = Task { try await retention.bundle(for: id, client: client, authority: authority) }
        for _ in 0..<100 {
            if await retention.inFlightWaiterCount(for: id, client: client, authority: authority) == 2 {
                break
            }
            await Task.yield()
        }
        #expect(await retention.inFlightWaiterCount(for: id, client: client, authority: authority) == 2)

        first.cancel()
        do {
            _ = try await first.value
            Issue.record("a cancelled detail waiter unexpectedly received the shared answer")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(await retention.inFlightWaiterCount(for: id, client: client, authority: authority) == 1)
        #expect(await probe.cancellationCount == 0, "one remaining waiter must keep the shared request alive")

        second.cancel()
        do {
            _ = try await second.value
            Issue.record("the last cancelled detail waiter unexpectedly received an answer")
        } catch {
            #expect(error is CancellationError)
        }
        for await _ in probe.cancelled { break }
        #expect(await retention.inFlightWaiterCount(for: id, client: client, authority: authority) == 0)
        #expect(await probe.cancellationCount > 0)
    }

    @Test("Detail Atlas coalescing cancels its loader only after its last waiter leaves")
    func detailAtlasWaiterCancellation() async {
        let retention = MobileDetailShelfRetention()
        let probe = DetailCancellationProbe()
        let key = UUID().uuidString
        let shelf = DiscoveryShelf(id: "held", title: "Held", items: [])
        let load: @Sendable () async -> MobileDetailAtlasContent? = {
            do { try await probe.hold(); return MobileDetailAtlasContent(shelves: [shelf]) } catch { return nil }
        }
        let first = Task { await retention.shelves(key: key, load: load) }
        for await _ in probe.started { break }
        let second = Task { await retention.shelves(key: key, load: load) }
        for _ in 0..<100 {
            if await retention.inFlightWaiterCount(key: key) == 2 { break }
            await Task.yield()
        }
        #expect(await retention.inFlightWaiterCount(key: key) == 2)

        first.cancel()
        #expect(await first.value == nil)
        #expect(await retention.inFlightWaiterCount(key: key) == 1)
        #expect(await probe.cancellationCount == 0)

        second.cancel()
        #expect(await second.value == nil)
        for await _ in probe.cancelled { break }
        #expect(await retention.inFlightWaiterCount(key: key) == 0)
        #expect(await probe.cancellationCount == 1)
    }

    @Test("Detail authority uses the resolved locale region")
    func detailResolvedRegion() {
        let finnish = Locale(identifier: "fi_FI")
        #expect(MobileDetailAuthority.resolvedRegion(explicit: nil, locale: finnish) == "FI")
        #expect(MobileDetailAuthority.resolvedRegion(explicit: "uy", locale: finnish) == "UY")
        #expect(MobileDetailAuthority.resolvedRegion(explicit: nil, locale: finnish) != "LOCALE")
    }

    @Test("Detail Atlas snapshots never cross an authority key")
    func detailAtlasAuthorityTransition() {
        let shelf = DiscoveryShelf(id: "atlas-a", title: "A", items: [])
        let snapshot = MobileDetailAtlasSnapshot(key: "owner:FI", shelves: [shelf])
        #expect(snapshot.shelves(for: "owner:FI") == [shelf])
        #expect(snapshot.shelves(for: "kid:FI").isEmpty)
    }

    // The reshuffle on Greetings from the North: TMDB's recommendations painted first, then atlas's rows landed
    // and More Like This was swapped for another list higher up the page. While atlas is loading there is no row.
    @Test("TMDB's More Like This never stands in while atlas's rows are loading")
    func detailFallbackWaitsForAtlas() {
        let similar = DiscoveryShelf(id: "atlas-similar", title: "More Like This", items: [])
        let key = "owner:FI"
        #expect(!MobileDetailAtlasSnapshot.showsFallback(nil, currentKey: key, atlasExpected: true),
                "atlas still loading: no row yet, so nothing is replaced")
        #expect(!MobileDetailAtlasSnapshot.showsFallback(
            MobileDetailAtlasSnapshot(key: "kid:FI", shelves: []), currentKey: key, atlasExpected: true),
                "another key's rows are not this key's answer")
        #expect(!MobileDetailAtlasSnapshot.showsFallback(
            MobileDetailAtlasSnapshot(key: key, shelves: [similar]), currentKey: key, atlasExpected: true))
        #expect(MobileDetailAtlasSnapshot.showsFallback(
            MobileDetailAtlasSnapshot(key: key, shelves: []), currentKey: key, atlasExpected: true),
                "no atlas: TMDB's recommendations are the row")
        #expect(MobileDetailAtlasSnapshot.showsFallback(nil, currentKey: key, atlasExpected: false))
    }

    @Test("A late in-flight Atlas response is rejected after authority changes")
    func lateAtlasAuthorityResponseIsRejected() async {
        let retention = MobileDetailShelfRetention()
        let loader = SuspendedShelfLoader()
        let ownerKey = "owner:FI:\(UUID().uuidString)"
        let kidKey = "kid:FI:\(UUID().uuidString)"
        let shelf = DiscoveryShelf(id: "owner-only", title: "Owner only", items: [])
        let request = Task { await retention.shelves(key: ownerKey) { await loader.load() } }
        for await _ in loader.started { break }

        await loader.finish(MobileDetailAtlasContent(shelves: [shelf]))
        let response = await request.value
        let accepted = response.flatMap {
            MobileDetailAtlasSnapshot.accepting($0, requestedKey: ownerKey, currentKey: kidKey)
        }
        #expect(accepted == nil)
    }

    @Test("Detail optional and shelf retention are isolated, fresh, and retry nil answers")
    func detailOptionalRetentionIsolation() async {
        let prefix = UUID().uuidString
        let now = Date(timeIntervalSince1970: 20_000)
        let optional = MobileDetailOptionalSnapshot(
            ratings: Ratings(imdb: 8.1, imdbVotes: 10, rottenTomatoes: nil, metacritic: nil),
            warnings: [], maturity: []
        )
        await MobileDetailOptionalRetention.shared.set(optional, for: prefix + ":owner", now: now)
        #expect(await MobileDetailOptionalRetention.shared.value(
            for: prefix + ":owner", now: now.addingTimeInterval(30), lifetime: 60
        )?.ratings?.imdb == 8.1)
        #expect(await MobileDetailOptionalRetention.shared.value(for: prefix + ":kid", now: now) == nil)
        #expect(await MobileDetailOptionalRetention.shared.value(
            for: prefix + ":owner", now: now.addingTimeInterval(61), lifetime: 60
        ) == nil)

        let shelf = DiscoveryShelf(id: "fresh", title: "Fresh", items: [])
        let content = MobileDetailAtlasContent(shelves: [shelf])
        let first = await MobileDetailShelfRetention.shared.shelves(
            key: prefix + ":shelf", now: now, lifetime: 60
        ) { content }
        let isolated = await MobileDetailShelfRetention.shared.shelves(key: prefix + ":other") {
            MobileDetailAtlasContent()
        }
        #expect(first == content)
        #expect(isolated == MobileDetailAtlasContent())
        let refreshed = await MobileDetailShelfRetention.shared.shelves(
            key: prefix + ":shelf", now: now.addingTimeInterval(61), lifetime: 60
        ) { MobileDetailAtlasContent() }
        #expect(refreshed == MobileDetailAtlasContent(),
                "expired shelf retention must return to the transport cache")
        let nilKey = prefix + ":nil"
        #expect(await MobileDetailShelfRetention.shared.shelves(key: nilKey) { nil } == nil)
        #expect(await MobileDetailShelfRetention.shared.shelves(key: nilKey) { content } == content)
    }

    @Test("More Like This keeps upstream order and filters only each new physical page")
    func moreLikeThisStableAppend() async {
        let physicalRequests = LockedIntArray()
        let neighbours: MoreLikeThisPage.Neighbours = { skip, _ in
            physicalRequests.append(skip)
            switch skip {
            case 0: return ([Self.moreLikeThisItem(1)], 72)
            case 24:
                return ([Self.moreLikeThisItem(1), Self.moreLikeThisItem(2), Self.moreLikeThisItem(2)], 72)
            case 48: return ([Self.moreLikeThisItem(2), Self.moreLikeThisItem(3)], 72)
            default: return ([], 72)
            }
        }
        let first = await MoreLikeThisPage.advance(
            neighbours: neighbours, recommendations: { _ in [] }
        )
        let firstPage = first.page
        var admittedIDs: [[Int]] = []
        let admit: @MainActor ([MediaItem]) -> [MediaItem] = { page in
            admittedIDs.append(page.map(\.identifier.id.rawValue))
            return page.filter { $0.identifier.id.rawValue != 1 }
        }
        let pager = MobileDetailMoreLikeThisCoordinator(
            identity: "owner:title-1", items: firstPage?.items ?? [], cursor: firstPage?.next,
            admit: admit
        )
        #expect(pager.items.isEmpty, "the raw first page is entirely blocked by franchise/policy admission")
        await pager.next(load: { cursor, requestBudget in
            await MoreLikeThisPage.advance(
                from: cursor, requestBudget: requestBudget,
                neighbours: neighbours, recommendations: { _ in [] }
            )
        }, admit: admit)
        await pager.next(load: { cursor, requestBudget in
            await MoreLikeThisPage.advance(
                from: cursor, requestBudget: requestBudget,
                neighbours: neighbours, recommendations: { _ in [] }
            )
        }, admit: admit)

        #expect(pager.items.map(\.identifier.id.rawValue) == [2, 3])
        #expect(physicalRequests.snapshot == [0, 24, 48])
        #expect(admittedIDs == [[1], [1, 2, 2], [2, 3]],
                "retained cards must not be re-filtered on later appends")
    }

    @Test("More Like This caps filtered recommendations and resumes the exact next page")
    func moreLikeThisPhysicalRequestBudget() async {
        let requested = LockedIntArray()
        let recommendations: MoreLikeThisPage.Recommendations = { page in
            requested.append(page)
            if page == 5 { return [Self.moreLikeThisItem(4)] }
            return [Self.moreLikeThisItem(page)]
        }
        let pager = MobileDetailMoreLikeThisCoordinator(
            identity: "owner:title-1", items: [], cursor: .recommendations(page: 1)
        )
        func load(_ cursor: MoreLikeThisPage.Cursor, _ requestBudget: Int) async
            -> MoreLikeThisPage.Outcome? {
            await MoreLikeThisPage.advance(
                from: cursor, requestBudget: requestBudget,
                neighbours: nil, recommendations: recommendations
            )
        }

        await pager.next(load: load, admit: { _ in [] })
        #expect(requested.snapshot == Array(1...MobileDetailMoreLikeThisCoordinator.physicalRequestBudget))
        #expect(pager.items.isEmpty)
        #expect(!pager.finished, "a local filter hitting the budget is not upstream exhaustion")
        #expect(pager.loadMoreAvailable)
        #expect(!pager.retryAvailable)

        await pager.next(load: load, admit: { $0 })
        #expect(requested.snapshot == [1, 2, 3, 4], "the next trigger resumes after every consumed page")
        #expect(pager.items.map(\.identifier.id.rawValue) == [4])

        await pager.next(load: load, admit: { $0 })
        #expect(requested.snapshot == [1, 2, 3, 4, 5, 6])
        #expect(Set(requested.snapshot).count == requested.snapshot.count, "no physical page is requested twice")
        #expect(pager.items.map(\.identifier.id.rawValue) == [4, 6], "duplicate cards are not republished")
    }

    @Test("More Like This finishes only after an empty upstream recommendations page")
    func moreLikeThisActualExhaustion() async {
        let requested = LockedIntArray()
        let pager = MobileDetailMoreLikeThisCoordinator(
            identity: "owner:title-1", items: [], cursor: .recommendations(page: 1)
        )
        await pager.next(load: { cursor, requestBudget in
            await MoreLikeThisPage.advance(
                from: cursor, requestBudget: requestBudget, neighbours: nil,
                recommendations: { page in
                    requested.append(page)
                    return page < 3 ? [Self.moreLikeThisItem(page)] : []
                }
            )
        }, admit: { _ in [] })

        #expect(requested.snapshot == [1, 2, 3])
        #expect(pager.finished)
        #expect(!pager.loadMoreAvailable)
        #expect(pager.items.isEmpty)
    }

    @Test("More Like This retry resumes the failed physical cursor")
    func moreLikeThisRetry() async {
        let restored = MediaItem(identifier: MediaIdentifier(2, .movie), title: "Two", overview: "",
                                 posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
        let pager = MobileDetailMoreLikeThisCoordinator(
            identity: "owner:title-1", items: [], cursor: .atlas(skip: 0)
        )
        var requested: [MoreLikeThisPage.Cursor] = []
        await pager.next(load: { cursor, _ in
            requested.append(cursor)
            return .retry(.atlas(skip: 24))
        }, admit: { $0 })
        #expect(pager.retryAvailable)
        #expect(pager.items.isEmpty)

        await pager.next(load: { cursor, _ in
            requested.append(cursor)
            return .page(.init(items: [restored], next: nil))
        }, admit: { $0 })
        #expect(requested == [.atlas(skip: 0), .atlas(skip: 24)])
        #expect(pager.items == [restored])
        #expect(pager.finished)
    }

    @Test("profile, policy, and title replacement reject an old More Like This page")
    func moreLikeThisReplacementFence() async {
        func item(_ id: Int) -> MediaItem {
            MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)", overview: "",
                      posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
        }
        let pager = MobileDetailMoreLikeThisCoordinator(
            identity: "owner:policy-a:title-1", items: [item(1)], cursor: .atlas(skip: 24)
        )
        let loader = SuspendedMoreLikeThisLoader()
        let old = Task { await pager.next(load: { cursor, _ in await loader.load(cursor) }, admit: { $0 }) }
        for await cursor in loader.started {
            #expect(cursor == .atlas(skip: 24))
            break
        }
        pager.replace(
            identity: "kid:policy-b:title-2", items: [item(10)], cursor: .atlas(skip: 0)
        )
        await loader.finish(.page(.init(items: [item(2)], next: .atlas(skip: 48))))
        await old.value
        #expect(pager.items.map(\.identifier.id.rawValue) == [10])
        #expect(pager.identity == "kid:policy-b:title-2")
    }

    @Test("cancelled More Like This work cannot publish and leaves its cursor retryable")
    func moreLikeThisCancellationFence() async {
        let pager = MobileDetailMoreLikeThisCoordinator(
            identity: "owner:title-1", items: [Self.moreLikeThisItem(1)], cursor: .atlas(skip: 24)
        )
        let loader = SuspendedMoreLikeThisLoader()
        let old = Task {
            await pager.next(load: { cursor, _ in await loader.load(cursor) }, admit: { $0 })
        }
        for await cursor in loader.started {
            #expect(cursor == .atlas(skip: 24))
            break
        }
        old.cancel()
        pager.invalidate()
        await loader.finish(.page(.init(
            items: [Self.moreLikeThisItem(2)], next: .atlas(skip: 48)
        )))
        await old.value
        #expect(pager.items.map(\.identifier.id.rawValue) == [1])
        #expect(!pager.isLoading)

        var resumed: MoreLikeThisPage.Cursor?
        await pager.next(load: { cursor, _ in
            resumed = cursor
            return .page(.init(items: [Self.moreLikeThisItem(3)], next: nil))
        }, admit: { $0 })
        #expect(resumed == .atlas(skip: 24))
        #expect(pager.items.map(\.identifier.id.rawValue) == [1, 3])
    }

    @Test("retained Detail Atlas content reopens with its cursor without another rebuild")
    func moreLikeThisCacheReopen() async {
        let retention = MobileDetailShelfRetention()
        let key = "owner:policy:title:\(UUID().uuidString)"
        let item = MediaItem(identifier: MediaIdentifier(2, .movie), title: "Two", overview: "",
                             posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
        let shelf = DiscoveryShelf(id: "atlas-similar", title: "More Like This", items: [item])
        let content = MobileDetailAtlasContent(
            shelves: [shelf], moreLikeThisCursor: .atlas(skip: 48)
        )
        let calls = LockedCounter()
        let first = await retention.shelves(key: key) {
            calls.increment()
            return content
        }
        let reopened = await retention.shelves(key: key) {
            calls.increment()
            return MobileDetailAtlasContent()
        }
        #expect(first == content)
        #expect(reopened == content)
        #expect(calls.count == 1)

        let pager = MobileDetailMoreLikeThisCoordinator(
            identity: key, items: reopened?.shelves.first?.items ?? [],
            cursor: reopened?.moreLikeThisCursor
        )
        var resumed: MoreLikeThisPage.Cursor?
        await pager.next(load: { cursor, _ in
            resumed = cursor
            return .page(.init(items: [], next: nil))
        }, admit: { $0 })
        #expect(resumed == .atlas(skip: 48))
    }

    @Test("More Like This cannot enter the legacy numbered studio page")
    func detailShelfPagingRoutes() {
        #expect(MobileDetailShelfRoute.resolve("atlas-similar") == .cursor)
        #expect(MobileDetailShelfRoute.resolve("tmdb-more-like-this") == .cursor)
        #expect(MobileDetailShelfRoute.resolve("atlas-studio:42") == .numberedStudio)
        #expect(MobileDetailShelfRoute.resolve("atlas-fan-picks") == .inline)
    }

    @Test("failed and cancelled Detail lanes never enter the 60-second success cache")
    func detailPartialFailureIsNotCached() async {
        let retention = MobileDetailShelfRetention()
        let failedKey = "failed:\(UUID().uuidString)"
        let cancelledKey = "cancelled:\(UUID().uuidString)"
        let calls = LockedCounter()
        let partial = MobileDetailAtlasContent(
            shelves: [DiscoveryShelf(id: "healthy", title: "Healthy", items: [])],
            failures: [MobileDetailLaneFailure(id: "person-1", cause: .generic)]
        )
        #expect(await retention.shelves(key: failedKey) {
            calls.increment()
            return partial
        } == partial)
        let recovered = MobileDetailAtlasContent(
            shelves: [DiscoveryShelf(id: "recovered", title: "Recovered", items: [])]
        )
        #expect(await retention.shelves(key: failedKey) {
            calls.increment()
            return recovered
        } == recovered)
        #expect(calls.count == 2, "a partial result must return to the production loader immediately")

        let cancelled = MobileDetailAtlasContent(wasCancelled: true)
        #expect(await retention.shelves(key: cancelledKey) { cancelled } == cancelled)
        #expect(await retention.shelves(key: cancelledKey) { recovered } == recovered)
    }

    @Test("Restricted Detail clears retained optional metadata")
    func restrictedDetailClearsOptionalMetadata() async throws {
        let id = MediaIdentifier(550, .movie)
        let authority = "restricted-transition-\(UUID().uuidString)"
        let cacheKey = "\(authority):\(id.mediaType.rawValue):\(id.id.rawValue)"
        await MobileDetailOptionalRetention.shared.set(
            MobileDetailOptionalSnapshot(
                ratings: Ratings(imdb: 9.0, imdbVotes: 20, rottenTomatoes: nil, metacritic: nil),
                warnings: [ContentWarning(
                    id: 1, topic: "Warning", summary: nil, category: "other",
                    yes: 1, no: 0, isSpoiler: false
                )],
                maturity: [AtlasMaturityRating(authority: "FI", authorityID: "1", rating: "K-16")]
            ), for: cacheKey
        )
        let state = MobileAppState(testingLibrarySeed: [])
        let library = try #require(state.library)
        let client = TMDBClient(
            httpClient: MobileProductionSmokeHTTP(), apiKey: { "" },
            edge: URL(string: "https://fixture.invalid/tmdb/3")
        )
        let model = MobileDetailModel()
        await model.load(
            client: client, identifier: id, allowsDiscovery: true,
            state: state, library: library, retentionAuthority: authority
        )
        #expect(model.ratings?.imdb == 9.0)
        #expect(!model.warnings.isEmpty)
        #expect(!model.maturityRatings.isEmpty)

        let authorityChange = Task { @MainActor in
            await model.load(
                client: client, identifier: id, allowsDiscovery: true,
                state: state, library: library, retentionAuthority: authority + ":other-region"
            )
        }
        await Task.yield()
        #expect(model.ratings == nil, "old-authority ratings must clear before the new primary request finishes")
        #expect(model.warnings.isEmpty)
        #expect(model.maturityRatings.isEmpty)
        authorityChange.cancel()
        await authorityChange.value

        await model.load(
            client: client, identifier: id, allowsDiscovery: false,
            state: state, library: library, retentionAuthority: "kid"
        )
        #expect(model.ratings == nil)
        #expect(model.warnings.isEmpty)
        #expect(model.maturityRatings.isEmpty)
    }

    @Test("Detail admits optional rows and episodes in bounded near-viewport slices")
    func detailAdmissionWindows() {
        #expect(MobileDetailAdmission.initialOptionalRows == 2)
        #expect(MobileDetailAdmission.next(2, total: 10, step: MobileDetailAdmission.optionalRowStep) == 4)
        #expect(MobileDetailAdmission.initialEpisodes == 6)
        #expect(MobileDetailAdmission.next(6, total: 20, step: MobileDetailAdmission.episodeStep) == 12)
        #expect(MobileDetailAdmission.next(18, total: 20, step: MobileDetailAdmission.episodeStep) == 20)
    }

    @Test("detail metadata routes into the compact Search destination")
    func detailMetadataSearchRoute() throws {
        let router = MobileRouter()
        let route = MobileSearchRoute(query: "", scope: .movies, facetID: "genre-18")
        router.showSearch(route)
        #expect(router.compactSelection == .search)
        #expect(router.searchRoute == route)

        let model = MobileSearchModel()
        model.apply(route)
        #expect(model.destination == .explore)
        #expect(model.scope == .movies)
        #expect(model.query.isEmpty)
        #expect(model.selectedFacets.map(\.id) == ["genre-18"])
        #expect(model.selectedFacets.flatMap(\.filterItems) == [AtlasFilterItem("genre", "18")])

        let studio = MobileSearchRoute(query: "A24", scope: .movies)
        model.apply(studio)
        #expect(model.query == "A24")
        #expect(model.selectedFacets.isEmpty)
    }

    @Test("Detail provider route preserves canonical and regional variant ids")
    func detailProviderRoutePreservesVariants() {
        let service = MobileDetailProviderRoute.service(
            WatchProvider(id: 8, name: "FixtureFlix", logoPath: nil, variantIDs: [1796, 1900]),
            mediaType: .movie
        )
        #expect(service.id == 8)
        #expect(service.variantIDs == [1796, 1900])
        #expect(service.variantIDs.union([service.id]) == [8, 1796, 1900])
        #expect(service.mediaTypes == [.movie])
    }

    @Test("Detail country and language wire values localize from stable ISO codes")
    func detailMetadataLocalizesISOValues() {
        let spanish = Locale(identifier: "es")
        let swedish = Locale(identifier: "sv")
        #expect(MobileDetailMetadataLocale.country(
            code: "US", fallback: "United States", locale: spanish
        ) == "Estados Unidos")
        #expect(MobileDetailMetadataLocale.language(
            code: "en", fallback: "English", locale: spanish
        ) == "inglés")
        #expect(MobileDetailMetadataLocale.country(
            code: "US", fallback: "United States", locale: swedish
        ) == "USA")
        #expect(MobileDetailMetadataLocale.language(
            code: "en", fallback: "English", locale: swedish
        ) == "engelska")
    }

    @Test("poster captions match Web's two-row metadata contract")
    func posterCaptionsMatchWeb() {
        let movie = MediaItem(
            identifier: MediaIdentifier(10, .movie), title: "Long Movie Title", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 7,
            releaseDate: Calendar(identifier: .gregorian).date(from: DateComponents(year: 2021))
        )
        let series = MediaItem(
            identifier: MediaIdentifier(20, .tv), title: "Long Series Title", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 8,
            releaseDate: Calendar(identifier: .gregorian).date(from: DateComponents(year: 2019))
        )

        let english = Locale(identifier: "en")
        #expect(MobilePosterMetadata.caption(for: movie, locale: english) == "2021")
        #expect(MobilePosterMetadata.caption(for: series, locale: english) == "2019 · Series")
        #expect(MobilePosterMetadata.caption(for: series, seriesSize: .seasons(2), locale: english)
                == "2019 · 2 seasons")
        #expect(MobilePosterMetadata.caption(for: series, seriesSize: .episodes(1), locale: english)
                == "2019 · 1 episode")
        #expect(MobilePosterMetadata.caption(for: series, explicit: "S2 · E3", seriesSize: .seasons(2),
                                             locale: english) == "S2 · E3")
    }

    /// The episode store used to hand posters English text ("4 seasons"), which each draw parsed back into a count
    /// to translate. It hands over the count, which is worded in the viewer's language where it is drawn.
    @Test("a series size is a count, worded in the poster's language")
    func seriesSizeIsWordedWhereDrawn() {
        let series = MediaItem(
            identifier: MediaIdentifier(20, .tv), title: "Series", overview: "", posterPath: nil, backdropPath: nil,
            voteAverage: 8, releaseDate: Calendar(identifier: .gregorian).date(from: DateComponents(year: 2024))
        )
        #expect(MobilePosterMetadata.caption(for: series, seriesSize: .seasons(4), locale: Locale(identifier: "es"))
                == "2024 · 4 temporadas")
        #expect(MobileLocalization.seriesSize(.episodes(1), locale: Locale(identifier: "sv")) == "1 avsnitt")
        #expect(MobileLocalization.seriesSize(nil, locale: Locale(identifier: "es")) == "Series")
    }

    @Test("Other Versions captions carry the franchise label or Remake, worded in the poster's language")
    func otherVersionsCaptions() {
        func item(_ id: Int, _ type: MediaType, year: Int?) -> MediaItem {
            MediaItem(identifier: MediaIdentifier(id, type), title: "T\(id)", overview: "", posterPath: nil,
                      backdropPath: nil, voteAverage: 0,
                      releaseDate: year.flatMap { Calendar(identifier: .gregorian).date(from: DateComponents(year: $0)) })
        }
        let versions = [
            AtlasVersion(item: item(1, .tv, year: 2008), kind: .source, label: "Wallander (Sweden)"),
            AtlasVersion(item: item(2, .movie, year: 1983), kind: .remake),
            AtlasVersion(item: item(3, .movie, year: nil), kind: .remake),
            AtlasVersion(item: item(4, .movie, year: 1999), kind: .source),
        ]
        let shelf = DiscoveryShelf(
            id: "atlas-versions", heading: .fixed("shelf.other_versions", "Other Versions"),
            items: versions.map(\.item),
            versionNotes: Dictionary(uniqueKeysWithValues: versions.compactMap { version in
                version.note.map { (version.item.identifier, $0) }
            })
        )
        func captions(_ language: String) -> [Int: String] {
            Dictionary(uniqueKeysWithValues: MobilePosterMetadata.versionCaptions(
                shelf, items: shelf.items, locale: Locale(identifier: language)
            ).map { ($0.key.id.rawValue, $0.value) })
        }
        #expect(captions("en") == [1: "2008 · Wallander (Sweden)", 2: "1983 · Remake", 3: "Remake"])
        #expect(captions("es") == [1: "2008 · Wallander (Sweden)", 2: "1983 · Nueva versión", 3: "Nueva versión"])
        #expect(captions("sv") == [1: "2008 · Wallander (Sweden)", 2: "1983 · Nyinspelning", 3: "Nyinspelning"])
        // The year-only source version stays uncaptioned, so the card falls back to its ordinary year.
        #expect(captions("es")[4] == nil)
        // A filtered row only captions the cards it still shows.
        #expect(MobilePosterMetadata.versionCaptions(
            shelf, items: [shelf.items[1]], locale: Locale(identifier: "sv")
        ) == [shelf.items[1].identifier: "1983 · Nyinspelning"])
    }

    @Test("Continue Watching owns the first rail slot before and after its series projection")
    func continueWatchingSlotNeverLetsWatchlistMoveAboveIt() {
        let movie = record(1, .movie, "Movie")
        let series = record(2, .tv, "Series")

        let opening = MobileHomeContinueSlot.resolve(
            hasEpisodeStore: true, fresh: nil, kept: nil, titleRecords: [movie]
        )
        #expect(opening == .loading)

        let kept = SavedContinueWatching(records: [series, movie], subtitles: [series.id: "S2 · E3"])
        #expect(MobileHomeContinueSlot.resolve(
            hasEpisodeStore: true, fresh: nil, kept: kept, titleRecords: [movie]
        ) == .records(kept))

        let projected = SavedContinueWatching(records: [series, movie], subtitles: [series.id: "S2 · E3"])
        #expect(MobileHomeContinueSlot.resolve(
            hasEpisodeStore: true, fresh: projected, kept: kept, titleRecords: [movie]
        ) == .records(projected))
    }

    @Test("a first launch never exposes the known-incomplete movie-only row")
    func firstLaunchHoldsCompleteContinueWatchingSlot() {
        let movie = record(1, .movie, "Movie")
        #expect(MobileHomeContinueSlot.resolve(
            hasEpisodeStore: true, fresh: nil, kept: nil, titleRecords: [movie]
        ) == .loading)
        #expect(MobileHomeContinueSlot.resolve(
            hasEpisodeStore: false, fresh: nil, kept: nil, titleRecords: [movie]
        ) == .records(SavedContinueWatching(records: [movie], subtitles: [:])))
    }

    @Test("Home opens on this profile's retained personal billboard without a generic lead flash")
    func retainedBillboardFirstPaint() {
        let defaults = UserDefaults(suiteName: "den.mobile.billboard.test.\(UUID().uuidString)")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let personal = MediaItem(
            identifier: MediaIdentifier(42, .movie), title: "Personal lead", overview: "Kept",
            posterPath: "/poster", backdropPath: "/backdrop", voteAverage: 8,
            releaseDate: now, genreIDs: [18]
        )

        MobileBillboardRetention.keep([personal], authority: "profile:a", now: now, defaults: defaults)

        #expect(MobileBillboardRetention.opening(
            authority: "profile:a", now: now.addingTimeInterval(60), defaults: defaults
        ).map(\.identifier) == [personal.identifier])
        #expect(MobileBillboardRetention.opening(
            authority: "profile:b", now: now.addingTimeInterval(60), defaults: defaults
        ).isEmpty)
        #expect(MobileBillboardRetention.opening(
            authority: "profile:a", now: now.addingTimeInterval(BillboardTaste.keptFor + 1), defaults: defaults
        ).isEmpty)
    }

    @Test("Series uses the complete shared discovery tail")
    func seriesDeepCatalog() {
        let preferred = LibraryRecord(
            id: MediaIdentifier(1, .tv), status: .watched, addedAt: Date(),
            title: "Drama", genreIDs: [18], at: Date()
        )

        let categories = MobileBrowseComposition.categories(
            mediaType: .tv, records: [preferred], atlas: MobileAtlasContent(),
            minimumYear: nil, excluding: []
        )

        #expect(categories.count > 30)
        #expect(categories.allSatisfy { $0.mediaType == .tv })
        // The taste genre leads as tvOS's "Because you watch Drama" row, and the tail does not repeat it.
        #expect(categories.first?.id == "genre-18")
        #expect(categories.first?.heading == .becauseGenre("Drama"))
        #expect(!categories.contains { $0.id == "genre-18-tv" })
        #expect(categories.contains { $0.id.hasPrefix("decade-") })
        #expect(categories.contains { $0.id.hasPrefix("country-") })
    }

    @Test("Watchlist keeps a series the viewer has started, as on Apple TV")
    func underwaySeriesStayOnTheWatchlist() {
        let movie = record(1, .movie, "Movie")
        let waitingSeries = record(2, .tv, "Waiting")
        let underwaySeries = record(3, .tv, "Underway")

        let shown = LibraryCollectionPresentation.saved([movie, waitingSeries, underwaySeries])

        #expect(shown.map(\.id) == [movie.id, waitingSeries.id, underwaySeries.id])
    }

    @Test("Watchlist presentation is immutable, windowed, and does not rebuild an unchanged revision")
    func watchlistPresentationMemoization() async {
        // Recent order follows the watchlist status stamp; wall-clock fixture creation can give adjacent titles
        // equal timestamps, whose stable-ID tie-break is intentionally not reverse insertion order.
        let records = (1...80).map { id in
            let listed = Date(timeIntervalSince1970: Double(id))
            return LibraryRecord(id: MediaIdentifier(id, id.isMultiple(of: 2) ? .movie : .tv),
                                 status: .watchlist, addedAt: listed, title: "Title \(id)", at: listed)
        }
        let model = MobileLibraryPresentationModel()
        await model.rebuild(
            key: "revision-1", identity: "profile-a",
            watchlist: records, watched: [], resume: [], episodeCollections: nil,
            isWatchedCollection: false, includesResume: true, includesWatched: false,
            query: "", filter: .all, sort: .recent
        )

        #expect(model.snapshot.shownTotal == 80)
        #expect(model.snapshot.shown.count == 48)
        #expect(model.snapshot.shown.map(\.id) == Array(records.reversed().prefix(48)).map(\.id))
        let builds = model.buildCount

        await model.rebuild(
            key: "revision-1", identity: "profile-a",
            watchlist: records, watched: [], resume: [], episodeCollections: nil,
            isWatchedCollection: false, includesResume: true, includesWatched: false,
            query: "", filter: .all, sort: .recent
        )
        #expect(model.buildCount == builds)
        #expect(model.isReady)
        model.setWindow(primary: 80, resume: 24, watched: 48)
        #expect(model.snapshot.shown.count == 80)
        #expect(model.buildCount == builds, "paging only projects a new immutable window; it never filters/sorts again")

        await model.rebuild(
            key: "revision-2", identity: "profile-b",
            watchlist: [], watched: [], resume: [], episodeCollections: nil,
            isWatchedCollection: false, includesResume: true, includesWatched: false,
            query: "", filter: .all, sort: .recent
        )
        #expect(model.snapshot.source.isEmpty, "a new profile cannot retain the previous profile's immutable page")
    }

    @Test("Library refuses a retained authority snapshot while its replacement build is held")
    func librarySnapshotFailsClosedForLiveRequestKey() async {
        let model = MobileLibraryPresentationModel()
        let retained = (1...10_000).map { record(100_000 + $0, .movie, "Retained \($0)") }
        #expect(await model.rebuild(
            key: "content|authority=1", buildKey: "content", identity: "kid|watchlist",
            watchlist: retained, watched: [], resume: [], episodeCollections: nil,
            isWatchedCollection: false, includesResume: true, includesWatched: false,
            query: "", filter: .all, sort: .recent
        ))
        #expect(model.snapshot(for: "kid|watchlist", requestKey: "content|authority=1").source.count == 10_000)
        let builds = model.buildCount
        #expect(model.snapshot(
            for: "kid|watchlist", requestKey: "content|authority=2", buildKey: "content",
            permits: { _ in true }
        ).source.count == 10_000)
        #expect(model.buildCount == builds,
                "an absent-title approval edit keeps the immutable 10k-capable source warm")

        let boundary = HeldLibrarySnapshotBoundary()
        model.beforeSnapshotPublication = { await boundary.wait() }
        let replacement = Task { @MainActor in
            await model.rebuild(
                key: "empty|authority=3", buildKey: "empty", identity: "kid|watchlist",
                watchlist: [], watched: [], resume: [], episodeCollections: nil,
                isWatchedCollection: false, includesResume: true, includesWatched: false,
                query: "", filter: .all, sort: .recent
            )
        }
        while !boundary.waiting { await Task.yield() }
        model.cachePresentationFilter(
            for: "kid|watchlist", requestKey: "empty|authority=3", buildKey: "empty",
            permits: { _ in true }
        )
        #expect(model.snapshot(
            for: "kid|watchlist", requestKey: "empty|authority=3", buildKey: "empty",
            permits: { _ in true }
        ).source.isEmpty,
                "a changed heavy build key must refuse the old immutable page even when every title is permitted")
        #expect(!model.isReady(for: "kid|watchlist", buildKey: "empty"),
                "a heavy projection replacement must remain unready until its matching snapshot publishes")
        boundary.release()
        #expect(await replacement.value)
        #expect(model.isReady(for: "kid|watchlist", buildKey: "empty"))
        #expect(model.snapshot(for: "kid|watchlist", requestKey: "empty|authority=3").source.isEmpty)
    }

    @Test("Library memo filters and restores exact authority with the same heavy build")
    func librarySnapshotMemoRecoversForSameBuild() async {
        let model = MobileLibraryPresentationModel()
        let records = (1...4).map { record(110_000 + $0, .movie, "Exact \($0)") }
        let retired = records[1].id
        #expect(await model.rebuild(
            key: "content|authority=1", buildKey: "content", identity: "kid|watchlist",
            watchlist: records, watched: [], resume: [], episodeCollections: nil,
            isWatchedCollection: false, includesResume: true, includesWatched: false,
            query: "", filter: .all, sort: .recent
        ))
        let builds = model.buildCount

        model.cachePresentationFilter(
            for: "kid|watchlist", requestKey: "content|authority=2", buildKey: "content",
            permits: { $0 != retired }
        )
        #expect(model.snapshot(
            for: "kid|watchlist", requestKey: "content|authority=2", buildKey: "content",
            permits: { $0 != retired }
        ).shown.map(\.id).contains(retired) == false)

        model.cachePresentationFilter(
            for: "kid|watchlist", requestKey: "content|authority=3", buildKey: "content",
            permits: { _ in true }
        )
        let restored = model.snapshot(
            for: "kid|watchlist", requestKey: "content|authority=3", buildKey: "content",
            permits: { _ in true }
        )
        #expect(restored.shown.map(\.id).contains(retired))
        #expect(restored.shown.count == records.count)
        #expect(model.isReady(for: "kid|watchlist", buildKey: "content"))
        #expect(model.buildCount == builds,
                "same-build approval revoke and restore only filter the bounded published window")
    }

    @Test("Library removes denied episode-only rows before immutable publication")
    func libraryFiltersEpisodeOnlyAuthority() async {
        let allowed = Self.moreLikeThisItem(9_811)
        let denied = Self.moreLikeThisItem(9_812)
        let continued = [allowed, denied].map {
            EpisodeContinueEntry(
                series: $0,
                target: ContinueTarget(episode: EpisodeCoord(season: 1, episode: 2), resumeFraction: 0.4),
                updatedAt: Date(), seconds: 600
            )
        }
        let history = [allowed, denied].map {
            EpisodeHistoryEntry(
                series: $0, watchedEpisodes: 1, totalEpisodes: 2,
                latestEpisode: EpisodeCoord(season: 1, episode: 1), watchedAt: Date()
            )
        }
        let episodes = EpisodeLibraryCollections(
            continueRow: EpisodeContinueRow(series: continued), titleWatched: [],
            episodeHistory: history,
            posterSeriesSizes: [allowed.identifier: .episodes(2), denied.identifier: .episodes(2)],
            markedSeries: [allowed.identifier, denied.identifier]
        )
        let model = MobileLibraryPresentationModel()
        #expect(await model.rebuild(
            key: "restricted", identity: "kid|watchlist",
            watchlist: [], watched: [], resume: [], episodeCollections: episodes,
            isWatchedCollection: false, includesResume: true, includesWatched: true,
            query: "", filter: .all, sort: .recent,
            permittedEpisodeIDs: [allowed.identifier]
        ))
        let snapshot = model.snapshot(for: "kid|watchlist", requestKey: "restricted")
        #expect(snapshot.resume.map(\.id) == [allowed.identifier])
        #expect(snapshot.watched.map(\.id) == [allowed.identifier])
        #expect(snapshot.shownResume.map(\.id) == [allowed.identifier])
        #expect(snapshot.shownWatched.map(\.id) == [allowed.identifier])
    }

    @Test("Library selectively rebuilds an initially denied episode row when approval is restored")
    func libraryRestoresInitiallyDeniedEpisodeOnlyAuthority() async {
        let allowed = Self.moreLikeThisItem(9_821)
        let restored = Self.moreLikeThisItem(9_822)
        let episodes = EpisodeLibraryCollections(
            continueRow: EpisodeContinueRow(series: [allowed, restored].map {
                EpisodeContinueEntry(
                    series: $0,
                    target: ContinueTarget(
                        episode: EpisodeCoord(season: 1, episode: 2), resumeFraction: 0.4
                    ),
                    updatedAt: Date(), seconds: 600
                )
            }),
            titleWatched: [], episodeHistory: [], posterSeriesSizes: [:], markedSeries: []
        )
        let model = MobileLibraryPresentationModel()
        let buildKey = "unchanged-episode-projection"
        #expect(await model.rebuild(
            key: "\(buildKey)|authority=1", buildKey: buildKey, identity: "kid|watchlist",
            watchlist: [], watched: [], resume: [], episodeCollections: episodes,
            isWatchedCollection: false, includesResume: true, includesWatched: false,
            query: "", filter: .all, sort: .recent,
            permittedEpisodeIDs: [allowed.identifier]
        ))
        #expect(model.snapshot.shownResume.map(\.id) == [allowed.identifier])
        let builds = model.buildCount
        #expect(MobileLibraryPresentationModel.requestKey(
            buildKey: buildKey, restoreRevision: 0
        ) != MobileLibraryPresentationModel.requestKey(buildKey: buildKey, restoreRevision: 1))

        #expect(await model.rebuild(
            key: "\(buildKey)|authority=2", buildKey: buildKey, identity: "kid|watchlist",
            watchlist: [], watched: [], resume: [], episodeCollections: episodes,
            isWatchedCollection: false, includesResume: true, includesWatched: false,
            query: "", filter: .all, sort: .recent,
            permittedEpisodeIDs: [allowed.identifier, restored.identifier]
        ))
        #expect(Set(model.snapshot.shownResume.map(\.id)) == [allowed.identifier, restored.identifier])
        #expect(model.buildCount == builds + 1,
                "a relevant approval restoration rebuilds the unchanged episode projection once")

        #expect(await model.rebuild(
            key: "\(buildKey)|authority=3", buildKey: buildKey, identity: "kid|watchlist",
            watchlist: [], watched: [], resume: [], episodeCollections: episodes,
            isWatchedCollection: false, includesResume: true, includesWatched: false,
            query: "", filter: .all, sort: .recent,
            permittedEpisodeIDs: [allowed.identifier, restored.identifier]
        ))
        #expect(model.buildCount == builds + 1,
                "an unrelated approval restoration stamps authority without rebuilding unchanged episode rows")
    }

    @Test("Watchlist identity independently rearms Saved, Continue, and Watched windows")
    func watchlistIdentityRearmsEveryWindow() async {
        let saved = (1...90).map { record(10_000 + $0, .movie, "Saved \($0)") }
        let resume = (1...50).map { record(20_000 + $0, .movie, "Resume \($0)") }
        let watched = (1...90).map { record(30_000 + $0, .movie, "Watched \($0)") }
        let model = MobileLibraryPresentationModel()
        await model.rebuild(
            key: "owner-watchlist", identity: "profile-owner|watchlist",
            watchlist: saved, watched: watched, resume: resume,
            episodeCollections: nil, isWatchedCollection: false, includesResume: true, includesWatched: true,
            query: "", filter: .all, sort: .recent
        )
        model.setWindow(primary: 90, resume: 50, watched: 90)
        #expect(model.snapshot.shown.count == 90)
        #expect(model.snapshot.shownResume.count == 50)
        #expect(model.snapshot.shownWatched.count == 90)

        await model.rebuild(
            key: "kid-watchlist", identity: "profile-kid|watchlist",
            watchlist: saved, watched: watched, resume: resume,
            episodeCollections: nil, isWatchedCollection: false, includesResume: true, includesWatched: true,
            query: "", filter: .all, sort: .recent
        )
        #expect(model.snapshot.shown.count == MobileLibraryPresentationModel.initialPrimaryLimit)
        #expect(model.snapshot.shownResume.count == MobileLibraryPresentationModel.initialResumeLimit)
        #expect(model.snapshot.shownWatched.count == MobileLibraryPresentationModel.initialWatchedLimit)

        model.setWindow(primary: 90, resume: 50, watched: 90)
        await model.rebuild(
            key: "kid-watched", identity: "profile-kid|watched",
            watchlist: saved, watched: watched, resume: resume,
            episodeCollections: nil, isWatchedCollection: true, includesResume: true, includesWatched: true,
            query: "", filter: .all, sort: .recent
        )
        #expect(model.snapshot.shown.count == MobileLibraryPresentationModel.initialPrimaryLimit)
        #expect(model.snapshot.shownResume.count == MobileLibraryPresentationModel.initialResumeLimit)
        #expect(model.snapshot.shownWatched.count == MobileLibraryPresentationModel.initialWatchedLimit)
    }

    @Test("Watchlist cancels a superseded off-main build and only publishes the newest profile")
    func watchlistSupersededBuild() async {
        let model = MobileLibraryPresentationModel()
        let old = (1...8_000).map { record($0, .movie, "Old \($0)") }
        let newest = [record(99_999, .movie, "Newest")]
        let first = Task { @MainActor in
            await model.rebuild(
                key: "old", identity: "profile-old", watchlist: old, watched: [], resume: [],
                episodeCollections: nil, isWatchedCollection: false,
                includesResume: true, includesWatched: false, query: "", filter: .all, sort: .recent
            )
        }
        await Task.yield()
        await model.rebuild(
            key: "new", identity: "profile-new", watchlist: newest, watched: [], resume: [],
            episodeCollections: nil, isWatchedCollection: false,
            includesResume: true, includesWatched: false, query: "", filter: .all, sort: .recent
        )
        _ = await first.value
        #expect(model.snapshot.source.map(\.id) == newest.map(\.id))
        #expect(model.isReady)
    }

    @Test("Watchlist paints the saved list before the episode projection; a started series stays in it after")
    func watchlistEpisodeReadiness() async {
        let model = MobileLibraryPresentationModel()
        let series = MediaItem(
            identifier: MediaIdentifier(55_001, .tv), title: "Series", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let saved = record(55_001, .tv, "Series")
        await model.rebuild(
            key: "episode-revision-0", identity: "profile-a",
            watchlist: [saved], watched: [], resume: [], episodeCollections: nil,
            isWatchedCollection: false, includesResume: true, includesWatched: false,
            query: "", filter: .all, sort: .recent
        )
        #expect(model.isReady)
        #expect(model.snapshot.shown.map(\.id) == [saved.id], "the saved list does not wait for the episode projection")

        let episode = EpisodeContinueEntry(
            series: series,
            target: ContinueTarget(episode: EpisodeCoord(season: 1, episode: 2), resumeFraction: 0.4),
            updatedAt: Date(), seconds: 900
        )
        let projected = EpisodeLibraryCollections(
            continueRow: EpisodeContinueRow(series: [episode]), titleWatched: [], episodeHistory: []
        )
        await model.rebuild(
            key: "episode-revision-1", identity: "profile-a",
            watchlist: [saved], watched: [], resume: [], episodeCollections: projected,
            isWatchedCollection: false, includesResume: true, includesWatched: false,
            query: "", filter: .all, sort: .recent
        )
        #expect(model.isReady)
        #expect(model.snapshot.shownResume.map(\.id) == [series.identifier])
        #expect(model.snapshot.shown.map(\.id) == [saved.id], "a started series stays in the saved list, as on Apple TV")
    }

    @Test("Browse definitions and revision signatures stay stable until content changes")
    func browseDefinitionStability() {
        let item = MediaItem(
            identifier: MediaIdentifier(42, .movie), title: "Stable", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let first = MobileAtlasContent(
            featured: [item], shelves: [DiscoveryShelf(id: "genre-28-movie", title: "One", items: [item])],
            subgenres: ["Noir"], moods: ["Tense"]
        )
        let same = MobileAtlasContent(
            featured: [item], shelves: [DiscoveryShelf(id: "genre-28-movie", title: "One", items: [item])],
            subgenres: ["Noir"], moods: ["Tense"]
        )
        let changed = MobileAtlasContent(
            featured: [], shelves: first.shelves, subgenres: first.subgenres, moods: first.moods
        )

        #expect(MobileBrowseComposition.revisionSignature(first)
                == MobileBrowseComposition.revisionSignature(same))
        #expect(MobileBrowseComposition.revisionSignature(first)
                != MobileBrowseComposition.revisionSignature(changed))
        let rowsA = MobileBrowseComposition.categories(
            mediaType: .movie, records: [], atlas: first, minimumYear: nil, excluding: ["genre-28-movie"]
        )
        let rowsB = MobileBrowseComposition.categories(
            mediaType: .movie, records: [], atlas: same, minimumYear: nil, excluding: ["genre-28-movie"]
        )
        #expect(rowsA == rowsB)
        #expect(!rowsA.contains { $0.id == "genre-28-movie" })

        let firstLibrary = NSObject()
        let secondLibrary = NSObject()
        let ownerKey = MobileBrowseDefinitionKey(
            authority: "profile:owner", libraryIdentity: ObjectIdentifier(firstLibrary), kind: "Movies",
            contentRevision: 4, minimumYear: nil, shelfIDs: ["popular"], atlasRevision: 2
        )
        let kidKey = MobileBrowseDefinitionKey(
            authority: "profile:kid", libraryIdentity: ObjectIdentifier(firstLibrary), kind: "Movies",
            contentRevision: 4, minimumYear: nil, shelfIDs: ["popular"], atlasRevision: 2
        )
        let otherLibraryKey = MobileBrowseDefinitionKey(
            authority: "profile:owner", libraryIdentity: ObjectIdentifier(secondLibrary), kind: "Movies",
            contentRevision: 4, minimumYear: nil, shelfIDs: ["popular"], atlasRevision: 2
        )
        #expect(ownerKey != kidKey)
        #expect(ownerKey != otherLibraryKey)

        let firstWindow = MobileBrowseComposition.admittedRows(limit: 2, leading: 5, categories: 40)
        #expect(firstWindow.leading == 2)
        #expect(firstWindow.categories == 0)
        let laterWindow = MobileBrowseComposition.admittedRows(limit: 7, leading: 5, categories: 40)
        #expect(laterWindow.leading == 5)
        #expect(laterWindow.categories == 2)

        let second = MediaItem(
            identifier: MediaIdentifier(43, .movie), title: "Second", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let paged = MobileBrowsePaging.append(existing: [item], loaded: [item, second, second])
        #expect(paged.map(\.identifier) == [item.identifier, second.identifier],
                "paging preserves server order and drops both prior-page and same-page duplicates")

        let core = [DiscoveryShelf(id: "core", title: "Core", items: [item])]
        let atlas = [DiscoveryShelf(id: "atlas", title: "Atlas", items: [second])]
        #expect(MobileBrowseComposition.stableLeadingShelves(core: [], atlas: atlas, coreSettled: false).isEmpty,
                "Atlas returning first is retained but not inserted above the pending core lane")
        #expect(MobileBrowseComposition.stableLeadingShelves(core: core, atlas: atlas, coreSettled: true).map(\.id)
                == ["core", "atlas"])
    }

    @Test("Browse first content includes already-painted local rows and billboard")
    func browseFirstContentSources() {
        #expect(MobileBrowseFirstContent.source(
            featured: 1, continueWatching: 1, watchlist: 1, discoveryRows: 1
        ) == .billboard)
        #expect(MobileBrowseFirstContent.source(
            featured: 0, continueWatching: 1, watchlist: 1, discoveryRows: 1
        ) == .continueWatching)
        #expect(MobileBrowseFirstContent.source(
            featured: 0, continueWatching: 0, watchlist: 1, discoveryRows: 1
        ) == .watchlist)
        #expect(MobileBrowseFirstContent.source(
            featured: 0, continueWatching: 0, watchlist: 0, discoveryRows: 1
        ) == .discovery)
        #expect(MobileBrowseFirstContent.source(
            featured: 0, continueWatching: 0, watchlist: 0, discoveryRows: 0
        ) == nil)

        var lifecycle = MobileBrowseLifecycle()
        let emptyFirstContent = lifecycle.reportFirstContent(nil)
        #expect(!emptyFirstContent)
        let continueFirstContent = lifecycle.reportFirstContent(.continueWatching)
        #expect(continueFirstContent)
        let duplicateFirstContent = lifecycle.reportFirstContent(.billboard)
        #expect(!duplicateFirstContent, "first content reports exactly once per route lifetime")
        let firstSettled = lifecycle.reportSettled()
        #expect(firstSettled)
        let duplicateSettled = lifecycle.reportSettled()
        #expect(!duplicateSettled, "settled reports exactly once even when refresh completes again")
        #expect(lifecycle.visibleRowCount == 2)
        let admittedFour = lifecycle.admitRows(total: 9)
        #expect(admittedFour)
        #expect(lifecycle.visibleRowCount == 4)
        let admittedSix = lifecycle.admitRows(total: 9)
        #expect(admittedSix)
        #expect(lifecycle.visibleRowCount == 6)
        let admittedEight = lifecycle.admitRows(total: 9)
        #expect(admittedEight)
        #expect(lifecycle.visibleRowCount == 8)
        let admittedNine = lifecycle.admitRows(total: 9)
        #expect(admittedNine)
        #expect(lifecycle.visibleRowCount == 9)
        let admittedPastEnd = lifecycle.admitRows(total: 9)
        #expect(!admittedPastEnd, "the repeated sentinel stops only after every row is admitted")
        lifecycle.reset()
        #expect(lifecycle.visibleRowCount == 2)
        let watchlistFirstContent = lifecycle.reportFirstContent(.watchlist)
        #expect(watchlistFirstContent)
        let secondSettled = lifecycle.reportSettled()
        #expect(secondSettled)
    }

    @Test("Browse waits for category-only presentation before first content and settled")
    func browseCategoryOnlySettlementOrdering() async {
        let libraryIdentity = NSObject()
        let key = MobileBrowseDefinitionKey(
            authority: "category-only-\(UUID().uuidString)",
            libraryIdentity: ObjectIdentifier(libraryIdentity), kind: "Movies", contentRevision: 0,
            minimumYear: nil, shelfIDs: [], atlasRevision: 0
        )
        let presentation = MobileBrowsePresentationModel()
        var settlement = MobileBrowseSettlement()
        var lifecycle = MobileBrowseLifecycle()

        settlement.noteSourcesSettled() // Core and Atlas both answered empty.
        #expect(!settlement.isSettled)
        let emptyCategoryFirstContent = lifecycle.reportFirstContent(MobileBrowseFirstContent.source(
            featured: 0, continueWatching: 0, watchlist: 0, discoveryRows: 0
        ))
        #expect(!emptyCategoryFirstContent)
        #expect(!lifecycle.didReportSettled)

        #expect(await presentation.rebuild(
            key: key,
            input: MobileBrowsePresentationInput(
                mediaType: .movie, records: [], atlas: MobileAtlasContent(),
                minimumYear: nil, shelfIDs: []
            )
        ))
        #expect(!presentation.categories.isEmpty, "the category lane publishes even when Core and Atlas are empty")
        settlement.notePresentationSettled()
        #expect(settlement.isSettled)
        let source = MobileBrowseFirstContent.source(
            featured: 0, continueWatching: 0, watchlist: 0,
            discoveryRows: presentation.categories.count
        )
        #expect(source == .discovery)
        let categoryFirstContent = lifecycle.reportFirstContent(source)
        #expect(categoryFirstContent)
        let categorySettled = lifecycle.reportSettled()
        #expect(categorySettled)
        let duplicateCategoryFirstContent = lifecycle.reportFirstContent(source)
        #expect(!duplicateCategoryFirstContent)
        let duplicateCategorySettled = lifecycle.reportSettled()
        #expect(!duplicateCategorySettled)
    }

    @Test("Browse reset cancels an in-flight page and reliably rearms page one")
    func browseResetInFlight() async {
        let result = MediaItem(
            identifier: MediaIdentifier(44, .movie), title: "Fresh Page One", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let loader = ResettableBrowseLoader(result: result)
        let paging = MobileBrowsePageCoordinator()
        let first = Task { @MainActor in await paging.reset { await loader.load($0) } }
        for await _ in loader.started.stream { break }
        await paging.reset { await loader.load($0) }
        await first.value
        #expect(paging.page == 2)
        #expect(paging.items.map(\.identifier) == [result.identifier])
        #expect(!paging.isLoading)
    }

    @Test("Browse page-one failure retries the exact page and distinguishes authoritative empty")
    func browseFirstPageFailureRetry() async {
        let item = Self.moreLikeThisItem(41)
        let paging = MobileBrowsePageCoordinator()
        var requested: [Int] = []
        await paging.reset { page -> MobileMediaPageOutcome in
            requested.append(page)
            return .failed(.unavailable)
        }
        #expect(requested == [1])
        #expect(paging.page == 1)
        #expect(paging.failure != nil)
        #expect(!paging.finished)

        await paging.next { page -> MobileMediaPageOutcome in
            requested.append(page)
            return .data([item])
        }
        #expect(requested == [1, 1])
        #expect(paging.items == [item])
        #expect(paging.page == 2)
        #expect(paging.failure == nil)

        await paging.next { _ -> MobileMediaPageOutcome in .empty }
        #expect(paging.finished)
        #expect(paging.failure == nil, "an authoritative empty page stays quiet")
    }

    @Test("Browse append failure retains cards and retries page two without duplicates")
    func browseAppendFailureRetry() async {
        let first = Self.moreLikeThisItem(51)
        let second = Self.moreLikeThisItem(52)
        let paging = MobileBrowsePageCoordinator()
        var requested: [Int] = []
        await paging.reset { page -> MobileMediaPageOutcome in
            requested.append(page)
            return .data([first])
        }
        await paging.next { page -> MobileMediaPageOutcome in
            requested.append(page)
            return .failed(.unavailable)
        }
        #expect(paging.items == [first])
        #expect(paging.page == 2)
        #expect(paging.failure != nil)

        await paging.next { page -> MobileMediaPageOutcome in
            requested.append(page)
            return .data([first, second, second])
        }
        #expect(requested == [1, 2, 2])
        #expect(paging.items == [first, second])
        #expect(paging.page == 3)
        #expect(paging.failure == nil)
    }

    @Test("Browse cancellation is silent and cannot erase a retained failed cursor")
    func browseCancellationPreservesFailure() async {
        let first = Self.moreLikeThisItem(61)
        let paging = MobileBrowsePageCoordinator()
        await paging.reset { _ -> MobileMediaPageOutcome in .data([first]) }
        await paging.next { _ -> MobileMediaPageOutcome in .failed(.unavailable) }
        let retained = paging.failure
        await paging.next { _ -> MobileMediaPageOutcome in .cancelled }
        #expect(paging.items == [first])
        #expect(paging.page == 2)
        #expect(paging.failure == retained)
        #expect(!paging.finished)
    }

    @Test("Home resolves every saved service in the country it was picked from")
    func homeServicesDoNotDropCrossCountryPicks() {
        let countryCounts = ["FI": 5, "US": 4, "UY": 4]
        var nextID = 1
        var picks: [ServicePick] = []
        var catalogs: [String: ServiceCatalog] = [:]

        for country in countryCounts.keys.sorted() {
            var services: [WatchService] = []
            for _ in 0..<countryCounts[country, default: 0] {
                let id = nextID
                nextID += 1
                picks.append(ServicePick(serviceID: id, country: country)!)
                services.append(WatchService(
                    id: id, name: "Service \(id)", logoPath: nil, displayPriority: id,
                    mediaTypes: [.movie, .tv]
                ))
            }
            catalogs[country] = ServiceCatalog(region: country, services: services)
        }

        #expect(MobileHomeServicePresentation.countries(for: picks) == ["FI", "US", "UY"])
        let resolved = MobileHomeServicePresentation.resolve(picks: picks, catalogs: catalogs, home: "US")
        #expect(resolved.count == 13)
        #expect(Set(resolved.map(\.pick)) == Set(picks))
        #expect(resolved.prefix(4).allSatisfy { $0.country == "US" })
    }

    @Test("Home service failure retries only failed countries and recovers in place")
    func homeServicesFailureRetry() async throws {
        let usPick = try #require(ServicePick(serviceID: 8, country: "US"))
        let fiPick = try #require(ServicePick(serviceID: 9, country: "FI"))
        let fixture = MobileHomeServiceLoaderFixture([
            "FI": [.failed, .loaded(Self.serviceCatalog(fiPick))],
            "US": [.failed, .loaded(Self.serviceCatalog(usPick))],
        ])
        let model = MobileHomeServicesModel()
        let preferences = PairedPlaybackPreferences(watchRegion: "US", servicePicks: [usPick, fiPick])
        let client = TMDBClient(httpClient: MobileProductionSmokeHTTP(), apiKey: "")

        await model.load(client: client, preferences: preferences, authority: "profile-a") {
            try await fixture.load($0)
        }
        #expect(model.picked.isEmpty)
        #expect(model.failedCountries == ["FI", "US"])
        #expect(!model.isLoading)

        await model.load(
            client: client, preferences: preferences, authority: "profile-a", retryFailuresOnly: true
        ) { try await fixture.load($0) }
        #expect(model.picked.map(\.pick) == [usPick, fiPick])
        #expect(model.failedCountries.isEmpty)
        #expect(fixture.requestedCountries.sorted() == ["FI", "FI", "US", "US"])
    }

    @Test("Home production loader publishes a usable media half and retries without duplicate requests")
    func homeServicesProductionPartialRetry() async throws {
        let moviePick = try #require(ServicePick(serviceID: 8, country: "US"))
        let seriesPick = try #require(ServicePick(serviceID: 9, country: "US"))
        let http = MobileHomeServicePartialHTTP()
        let model = MobileHomeServicesModel()
        let preferences = PairedPlaybackPreferences(
            watchRegion: "US", servicePicks: [moviePick, seriesPick]
        )
        let client = TMDBClient(httpClient: http, apiKey: "test")

        await model.load(client: client, preferences: preferences, authority: "library-a:profile-a")
        #expect(model.picked.map(\.pick) == [moviePick])
        #expect(model.failedCountries == ["US"], "a useful half remains explicitly retryable")

        await model.load(
            client: client, preferences: preferences, authority: "library-a:profile-a",
            retryFailuresOnly: true
        )
        #expect(Set(model.picked.map(\.pick)) == Set([moviePick, seriesPick]))
        #expect(model.failedCountries.isEmpty)

        // A duplicate Retry delivery after recovery is a no-op, not another pair of TMDB calls.
        await model.load(
            client: client, preferences: preferences, authority: "library-a:profile-a",
            retryFailuresOnly: true
        )
        #expect(http.requests(ending: "/watch/providers/movie") == 2)
        #expect(http.requests(ending: "/watch/providers/tv") == 2)
    }

    @Test("Home service authority replaces the same viewer when the library instance changes")
    func homeServicesAuthorityIncludesLibraryIdentity() throws {
        let pick = try #require(ServicePick(serviceID: 8, country: "US"))
        let firstLibrary = NSObject()
        let secondLibrary = NSObject()
        let first = MobileHomeServicePresentation.authority(
            viewer: "profile-a", libraryIdentity: ObjectIdentifier(firstLibrary), region: "US", picks: [pick]
        )
        let replacement = MobileHomeServicePresentation.authority(
            viewer: "profile-a", libraryIdentity: ObjectIdentifier(secondLibrary), region: "US", picks: [pick]
        )
        #expect(first != replacement)
    }

    @Test("Home keeps a successful country while identifying and exactly retrying a failed country")
    func homeServicesPartialFailureRetry() async throws {
        let usPick = try #require(ServicePick(serviceID: 8, country: "US"))
        let fiPick = try #require(ServicePick(serviceID: 9, country: "FI"))
        let fixture = MobileHomeServiceLoaderFixture([
            "FI": [.failed, .loaded(Self.serviceCatalog(fiPick))],
            "US": [.loaded(Self.serviceCatalog(usPick))],
        ])
        let model = MobileHomeServicesModel()
        let preferences = PairedPlaybackPreferences(watchRegion: "US", servicePicks: [usPick, fiPick])
        let client = TMDBClient(httpClient: MobileProductionSmokeHTTP(), apiKey: "")

        await model.load(client: client, preferences: preferences, authority: "profile-a") {
            try await fixture.load($0)
        }
        #expect(model.picked.map(\.pick) == [usPick])
        #expect(model.failedCountries == ["FI"])

        await model.load(
            client: client, preferences: preferences, authority: "profile-a", retryFailuresOnly: true
        ) { try await fixture.load($0) }
        #expect(model.picked.map(\.pick) == [usPick, fiPick])
        #expect(model.failedCountries.isEmpty)
        #expect(fixture.requestedCountries.filter { $0 == "US" }.count == 1)
        #expect(fixture.requestedCountries.filter { $0 == "FI" }.count == 2)
    }

    @Test("Home coalesces a duplicate Retry while the exact failed-country request is active")
    func homeServicesCoalescesDuplicateRetry() async throws {
        let pick = try #require(ServicePick(serviceID: 8, country: "US"))
        let failed = MobileHomeServiceLoaderFixture(["US": [.failed]])
        let held = HeldMobileHomeServiceLoader()
        let model = MobileHomeServicesModel()
        let preferences = PairedPlaybackPreferences(watchRegion: "US", servicePicks: [pick])
        let client = TMDBClient(httpClient: MobileProductionSmokeHTTP(), apiKey: "")
        await model.load(client: client, preferences: preferences, authority: "profile-a") {
            try await failed.load($0)
        }

        let retry = Task { @MainActor in
            await model.load(
                client: client, preferences: preferences, authority: "profile-a", retryFailuresOnly: true
            ) { await held.load($0) }
        }
        while !(await held.waiting) { await Task.yield() }
        await model.load(
            client: client, preferences: preferences, authority: "profile-a", retryFailuresOnly: true
        ) { await held.load($0) }
        #expect(await held.requestCount == 1)

        await held.release(Self.serviceCatalog(pick))
        await retry.value
        #expect(model.picked.map(\.pick) == [pick])
        #expect(model.failedCountries.isEmpty)
    }

    @Test("Home distinguishes an authoritative empty service directory from failure")
    func homeServicesAuthoritativeEmpty() async throws {
        let pick = try #require(ServicePick(serviceID: 8, country: "US"))
        let fixture = MobileHomeServiceLoaderFixture([
            "US": [.loaded(ServiceCatalog(region: "US", services: []))],
        ])
        let model = MobileHomeServicesModel()
        let client = TMDBClient(httpClient: MobileProductionSmokeHTTP(), apiKey: "")

        await model.load(
            client: client,
            preferences: PairedPlaybackPreferences(watchRegion: "US", servicePicks: [pick]),
            authority: "profile-a"
        ) { try await fixture.load($0) }
        #expect(model.picked.isEmpty)
        #expect(model.failedCountries.isEmpty)
        #expect(fixture.requestedCountries == ["US"])
    }

    @Test("Home rejects a held service answer after same-viewer library replacement")
    func homeServicesHeldReplacement() async throws {
        let oldPick = try #require(ServicePick(serviceID: 8, country: "US"))
        let newPick = try #require(ServicePick(serviceID: 9, country: "FI"))
        let oldLibrary = NSObject()
        let newLibrary = NSObject()
        let oldAuthority = MobileHomeServicePresentation.authority(
            viewer: "profile-a", libraryIdentity: ObjectIdentifier(oldLibrary), region: "US", picks: [oldPick]
        )
        let newAuthority = MobileHomeServicePresentation.authority(
            viewer: "profile-a", libraryIdentity: ObjectIdentifier(newLibrary), region: "FI", picks: [newPick]
        )
        let held = HeldMobileHomeServiceLoader()
        let model = MobileHomeServicesModel()
        let client = TMDBClient(httpClient: MobileProductionSmokeHTTP(), apiKey: "")
        let oldLoad = Task { @MainActor in
            await model.load(
                client: client,
                preferences: PairedPlaybackPreferences(watchRegion: "US", servicePicks: [oldPick]),
                authority: oldAuthority
            ) { await held.load($0) }
        }
        while !(await held.waiting) { await Task.yield() }

        let newCatalog = Self.serviceCatalog(newPick)
        await model.load(
            client: client,
            preferences: PairedPlaybackPreferences(watchRegion: "FI", servicePicks: [newPick]),
            authority: newAuthority
        ) { _ in MobileHomeServiceCountryFetch(catalog: newCatalog) }
        #expect(model.picked.map(\.pick) == [newPick])

        await held.release(Self.serviceCatalog(oldPick))
        await oldLoad.value
        #expect(model.picked.map(\.pick) == [newPick])
        #expect(model.failedCountries.isEmpty)
    }

    @Test("Home disappearance cancellation rejects a completion that ignores cancellation")
    func homeServicesHeldPresentationInvalidation() async throws {
        let pick = try #require(ServicePick(serviceID: 8, country: "US"))
        let held = HeldMobileHomeServiceLoader()
        let model = MobileHomeServicesModel()
        let client = TMDBClient(httpClient: MobileProductionSmokeHTTP(), apiKey: "")
        let load = Task { @MainActor in
            await model.load(
                client: client,
                preferences: PairedPlaybackPreferences(watchRegion: "US", servicePicks: [pick]),
                authority: "profile-a"
            ) { await held.load($0) }
        }
        while !(await held.waiting) { await Task.yield() }

        load.cancel()
        model.invalidate()
        await held.release(Self.serviceCatalog(pick))
        await load.value
        #expect(model.picked.isEmpty)
        #expect(model.failedCountries.isEmpty)
        #expect(!model.isLoading)
    }

    private static func serviceCatalog(_ pick: ServicePick) -> ServiceCatalog {
        ServiceCatalog(region: pick.country, services: [WatchService(
            id: pick.serviceID, name: "Service \(pick.serviceID)", logoPath: nil,
            displayPriority: 1, mediaTypes: [.movie, .tv]
        )])
    }

    @Test("Home disambiguates the same service picked in multiple countries")
    func homeServicesLabelDuplicateCountries() {
        let fi = ServicePick(serviceID: 8, country: "FI")!
        let us = ServicePick(serviceID: 8, country: "US")!
        let service = WatchService(
            id: 8, name: "Shared Service", logoPath: nil, displayPriority: 1,
            mediaTypes: [.movie, .tv]
        )
        let resolved = MobileHomeServicePresentation.resolve(
            picks: [fi, us],
            catalogs: [
                "FI": ServiceCatalog(region: "FI", services: [service]),
                "US": ServiceCatalog(region: "US", services: [service]),
            ],
            home: "US"
        )

        #expect(resolved.map(\.country) == ["US", "FI"])
        #expect(MobileHomeServicePresentation.ambiguousServiceIDs(resolved) == [8])
    }

    @Test("Service pages billboard the service's country-scoped leading row")
    func servicePageBillboardUsesLeadingServiceRow() {
        let categories = DiscoveryCatalog.serviceCategories(
            serviceID: 8, mediaTypes: [.movie, .tv], currentYear: 2026, country: "FI"
        )
        let hero = MobileServiceChannelPresentation.heroCategory(categories)
        let seriesHero = MobileServiceChannelPresentation.heroCategory(categories, filter: .series)

        #expect(hero?.id == DiscoveryCatalog.serviceRowID(
            serviceID: 8, mediaType: .movie, sort: .popular
        ))
        guard case .discover(let query) = hero?.source else {
            Issue.record("Service billboard did not use a discover row")
            return
        }
        #expect(query.watchProviders == [8])
        #expect(query.watchRegion == "FI")
        #expect(query.monetization == [DiscoverQuery.Monetization.flatrate])
        #expect(seriesHero?.id == DiscoveryCatalog.serviceRowID(
            serviceID: 8, mediaType: .tv, sort: .popular
        ))
        #expect(MobileServiceChannelPresentation.heroCategory([]) == nil)
    }

    @Test("Service pages choose an add-on hero matching the active media filter")
    func servicePageAddonHeroMatchesMediaFilter() {
        let movie = heroItem(901, type: .movie)
        let hiddenMovie = heroItem(902, type: .movie)
        let series = heroItem(903, type: .tv)
        let rows = [
            MobileServiceAddonRow(
                id: "atlas:movie", sourceTitle: "Popular Movies", mediaType: .movie,
                items: [hiddenMovie], order: 0, pageSize: 20, canLoadMore: true
            ),
            MobileServiceAddonRow(
                id: "atlas:movie-visible", sourceTitle: "Acclaimed Movies", mediaType: .movie,
                items: [movie], order: 1, pageSize: 20, canLoadMore: true
            ),
            MobileServiceAddonRow(
                id: "atlas:series", sourceTitle: "Popular Series", mediaType: .tv,
                items: [series], order: 2, pageSize: 20, canLoadMore: true
            ),
        ]
        let admit: ([MediaItem]) -> [MediaItem] = { items in
            items.filter { $0.identifier != hiddenMovie.identifier }
        }

        #expect(MobileServiceChannelPresentation.heroAddonItems(
            rows, filter: .all, admit: admit
        ) == [movie])
        #expect(MobileServiceChannelPresentation.heroAddonItems(
            rows, filter: .movies, admit: admit
        ) == [movie])
        #expect(MobileServiceChannelPresentation.heroAddonItems(
            rows, filter: .series, admit: admit
        ) == [series])
    }

    @Test("Service billboard retires the visible title immediately when authority changes")
    func serviceBillboardAuthorityReplacementIsImmediate() {
        let oldMovie = heroItem(910, type: .movie)
        let series = heroItem(911, type: .tv)

        let retained = MobileServiceHeroResult(
            authority: "movies", items: [oldMovie], completed: true, failure: nil
        )
        #expect(retained.owned(by: "series") == nil,
                "authority changes before replacement state and must hide the retained result immediately")
        let empty = MobileServiceHeroResult(
            authority: "series", items: [], completed: true, failure: nil
        )
        #expect(empty.owned(by: "series")?.items.isEmpty == true)
        let failed = MobileServiceHeroResult(
            authority: "series", items: [], completed: true, failure: .unavailable
        )
        #expect(failed.owned(by: "series")?.failure == .unavailable,
                "an empty or failed replacement cannot fall back to the retired title")

        let replaced = MobileBillboardAuthorityUpdate.applying(
            [series], to: [oldMovie], selection: 0, authorityChanged: true
        )
        #expect(replaced.shown == [series])
        #expect(replaced.selection == 0)
        #expect(replaced.staged == nil)
        #expect(MobileBillboardAuthorityUpdate.applying(
            [], to: [oldMovie], selection: 0, authorityChanged: true
        ).shown.isEmpty, "a retired authority cannot retain its slide when the replacement is empty")

        let sameAuthority = MobileBillboardAuthorityUpdate.applying(
            [series], to: [oldMovie], selection: 0, authorityChanged: false
        )
        #expect(sameAuthority.shown.first == oldMovie,
                "taste refresh keeps the currently painted slide until rotation")
        #expect(sameAuthority.staged == [series])
    }

    @Test("Service pages include folded provider variants and replace duplicate TMDB rows")
    func servicePageMergesAddonChartsWithoutDuplicateJobs() {
        let categories = DiscoveryCatalog.serviceCategories(
            serviceID: 8, mediaTypes: [.movie], currentYear: 2026, country: "FI",
            providerIDs: [1796]
        )
        guard case .discover(let query) = categories.first?.source else {
            Issue.record("Service leading row was not discover-backed")
            return
        }
        #expect(query.watchProviders == [8, 1796])

        let addons = [
            MobileServiceAddonRow(
                id: "atlas:popular", sourceTitle: "Popular on Netflix", mediaType: .movie,
                items: [], order: 0, pageSize: 20, canLoadMore: true
            ),
            MobileServiceAddonRow(
                id: "atlas:new", sourceTitle: "New on Netflix", mediaType: .movie,
                items: [], order: 1, pageSize: 20, canLoadMore: true
            ),
        ]
        let settled = MobileServiceChannelPresentation.categories(
            categories, replacingWith: addons, serviceID: 8
        )

        #expect(!settled.contains { $0.id == DiscoveryCatalog.serviceRowID(
            serviceID: 8, mediaType: .movie, sort: .popular
        ) })
        #expect(!settled.contains { $0.id == DiscoveryCatalog.serviceRowID(
            serviceID: 8, mediaType: .movie, sort: .newReleases
        ) })
        #expect(settled.contains { $0.id == DiscoveryCatalog.serviceRowID(
            serviceID: 8, mediaType: .movie, sort: .acclaimed
        ) })
        let addon = MobileServiceAddonRow(
            id: "atlas:popular", sourceTitle: "Popular on Netflix", heading: ShelfHeading(
                id: "atlas.catalog.popular_on", arguments: ["service": "Netflix"],
                fallback: "Popular on Netflix"
            ), mediaType: .movie, items: [], order: 0, pageSize: 20, canLoadMore: true
        )
        #expect(MobileServiceChannelPresentation.addonTitle(
            addon, type: .movie, namesType: true
        ).fallback == "Popular Movies")
    }

    @Test("Service media tabs select matching rows and hero sources")
    func serviceMediaTabs() {
        #expect(MobileServiceMediaFilter.all.includes(.movie))
        #expect(MobileServiceMediaFilter.all.includes(.tv))
        #expect(MobileServiceMediaFilter.movies.includes(.movie))
        #expect(!MobileServiceMediaFilter.movies.includes(.tv))
        #expect(MobileServiceMediaFilter.series.includes(.tv))
        #expect(!MobileServiceMediaFilter.series.includes(.movie))
    }

    @Test("Tapping selected Home requests the root and resets only its vertical position")
    func selectedHomePopsToRoot() {
        let router = MobileRouter()
        #expect(router.homeRootRequest == 0)

        router.rememberSettledScrollOffset(
            CGPoint(x: 0, y: 720), for: "home:owner-profile:vertical"
        )
        router.rememberSettledScrollOffset(
            CGPoint(x: 480, y: 0), for: "home:owner-profile:rail:continue"
        )

        router.showHome()
        #expect(router.compactSelection == .home)
        #expect(router.homeRootRequest == 1)
        #expect(router.settledScrollOffset(for: "home:owner-profile:vertical") == nil)
        #expect(router.settledScrollOffset(for: "home:owner-profile:rail:continue")?.x == 480)

        router.compactSelection = .movies
        router.showHome()
        #expect(router.compactSelection == .home)
        #expect(router.homeRootRequest == 1)

        router.showHome()
        #expect(router.homeRootRequest == 2)
    }

    @Test("Search defers keyboard mounting until after the tab transition")
    func searchPresentationDefersInitialFocus() {
        #expect(MobileSearchPresentation.initialFocusDelay == .milliseconds(120))
    }

    @Test("Movie detail header matches Web's inline metadata contract")
    func movieDetailHeaderMetadataParity() {
        let identifier = MediaIdentifier(10_774, .movie)
        let releaseDate = Calendar(identifier: .gregorian).date(
            from: DateComponents(year: 1976, month: 11, day: 14)
        )!
        let item = MediaItem(
            identifier: identifier, title: "Network", overview: "", posterPath: nil,
            backdropPath: nil, voteAverage: 8.1, releaseDate: releaseDate, voteCount: 176_000
        )
        let detail = MediaDetail(
            identifier: identifier, title: "Network", overview: "", tagline: "Prepare yourself.",
            posterPath: nil, backdropPath: nil, voteAverage: 8.1, releaseDate: releaseDate,
            genres: [], runtime: 122, status: "Released", homepage: nil, seasons: [],
            voteCount: 176_000, certification: "R"
        )
        let ratings = MobileDetailMetadataPresentation.ratings(
            item: item,
            enrichment: Ratings(
                imdb: 8.1, imdbVotes: 176_000, rottenTomatoes: 92, metacritic: 83
            ),
            enabledSources: Set(RatingSource.allCases)
        )

        #expect(MobileDetailMetadataPresentation.facts(item: item, detail: detail) == [
            "1976", "122 min", "Movie",
        ])
        #expect(!MobileDetailMetadataPresentation.facts(item: item, detail: detail).contains("R"),
                "the certification is a separate bordered label, as it is on Web")
        #expect(ratings.map(\.source) == [.imdb, .tmdb, .rottenTomatoes, .metacritic])
        #expect(ratings.first?.isPrimary == true)
        #expect(ratings.first?.votes == "176K")
    }

    @Test("Detail trailer double tap opens the correct fullscreen destination")
    func detailTrailerDoubleTap() {
        let direct = URL(string: "https://trailers.example/direct.mp4")!
        #expect(MobileDetailTrailerInteraction.doubleTapAction(
            resolved: .inline([direct]), hasInlinePlayer: true
        ) == .fullscreen)
        #expect(MobileDetailTrailerInteraction.doubleTapAction(
            resolved: .inline([direct]), hasInlinePlayer: false
        ) == .prepareFullscreen)
        #expect(MobileDetailTrailerInteraction.doubleTapAction(
            resolved: .youtube("trailer-key"), hasInlinePlayer: false
        ) == .openYouTube("trailer-key"))
        #expect(MobileDetailTrailerInteraction.doubleTapAction(
            resolved: .none, hasInlinePlayer: false
        ) == .none)
    }

    @Test("billboard trailers loop while detail trailers reveal their artwork")
    func trailerEndPolicy() {
        #expect(MobileTrailerPlaybackPolicy.endAction(repeats: true, wantsPlayback: true) == .restart)
        #expect(MobileTrailerPlaybackPolicy.endAction(repeats: true, wantsPlayback: false) == .revealArtwork)
        #expect(MobileTrailerPlaybackPolicy.endAction(repeats: false, wantsPlayback: true) == .revealArtwork)
    }

    @Test("remote resume alternatives preserve the live episode")
    func remoteResumeEpisode() {
        #expect(MobileDetailPlaybackPresentation.remoteEpisode(season: 2, episode: 3)
            == EpisodeCoord(season: 2, episode: 3))
        #expect(MobileDetailPlaybackPresentation.remoteEpisode(season: nil, episode: nil) == nil)
    }

    @Test("Continue Watching dismissal preserves episode progress")
    func dismissalPreservesProgress() async throws {
        try await withRetiredEpisodeFixture(
            prefix: "den-mobile-dismiss", deviceID: "dismiss000000001"
        ) { episodes in
            let series = MediaItem(
                identifier: MediaIdentifier(3, .tv), title: "Underway", overview: "",
                posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
            )
            _ = try await episodes.record(
                series: series, season: 1, episode: 2, progress: 0.4, seconds: 600
            )
            #expect(await episodes.continueWatching(library: [record(3, .tv, "Underway")]).count == 1)

            #expect(try await episodes.dismissFromContinueWatching(series.identifier))

            let remaining = await episodes.continueWatching(library: [record(3, .tv, "Underway")])
            #expect(remaining.isEmpty)
            let selections = await episodes.selections(for: series.identifier)
            #expect(selections.contains {
                $0.coord == EpisodeCoord(season: 1, episode: 2) && $0.progress == 0.4
            })
        }
    }

    private func record(_ id: Int, _ type: MediaType, _ title: String) -> LibraryRecord {
        LibraryRecord(
            id: MediaIdentifier(id, type), status: .watchlist,
            addedAt: Date(timeIntervalSince1970: Double(id)), title: title, at: Date()
        )
    }

    private func heroItem(_ id: Int, type: MediaType) -> MediaItem {
        MediaItem(
            identifier: MediaIdentifier(id, type), title: "Hero \(id)", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
    }

    private func contrast(_ first: UIColor, _ second: UIColor) -> Double {
        let bright = max(luminance(first), luminance(second))
        let dark = min(luminance(first), luminance(second))
        return (bright + 0.05) / (dark + 0.05)
    }

    private func luminance(_ color: UIColor) -> Double {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: nil)
        func linear(_ value: CGFloat) -> Double {
            let channel = Double(value)
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
}

@MainActor
private final class MountedMobileSearch {
    private let window: UIWindow
    private let recorder = MobileSearchPresentationRecorder()
    var snapshot: MobileSearchPresentation.Snapshot? { recorder.snapshot }

    init(state: MobileAppState, library: LibraryModel, model: MobileSearchModel) throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        let recorder = recorder
        window.rootViewController = UIHostingController(rootView: MobileSearchView(
            state: state, library: library, focusRequest: 0, route: nil, model: model,
            presentationObserver: { [weak recorder] snapshot in recorder?.snapshot = snapshot }
        ))
        window.makeKeyAndVisible()
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }

    /// Waits for SwiftUI to publish the state, however long a loaded machine takes to render it. There is no
    /// deadline of its own: a fixed wall-clock budget here is what made these tests flake under load, and a
    /// transition that never happens is caught by the owning test's `.timeLimit`, which cancels this loop.
    func waitUntil(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        while !condition() {
            guard !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

}

@MainActor
private final class MobileSearchPresentationRecorder {
    var snapshot: MobileSearchPresentation.Snapshot?
}
