#if DEBUG
import DenKit
import DenLibraryClient
import Foundation
import Observation
import SwiftUI
// The deterministic fixture intentionally keeps every launch mode in one auditable, non-production file.
// swiftlint:disable file_length

/// A deterministic launch path through the real `MobileRootView` and `MobileShell` hierarchy. The protocol
/// fixture below remains useful for exhaustive state-transition checks, while this lane catches production
/// navigation, adaptive-layout and accessibility regressions that a parallel test UI cannot see.
enum MobileProductionSmokeFixture {
    enum Layout: String { case compact, regular }
    enum DiscoveryFault: String {
        case categoryEmpty = "category-empty"
        case categoryPageOne = "category-page-one"
        case categoryPageTwo = "category-page-two"
        case curatedPageTwo = "curated-page-two"
        case detailProviders = "detail-providers"
        case detailProvidersEmpty = "detail-providers-empty"
        case detailMetadataEmpty = "detail-metadata-empty"
        case detailRecommendationsPageTwo = "detail-recommendations-page-two"

        var isCategory: Bool {
            self == .categoryEmpty || self == .categoryPageOne || self == .categoryPageTwo
        }
    }

    static func requested(process: ProcessInfo = .processInfo) -> Layout? {
        guard process.environment["DEN_MOBILE_UI_TESTING"] == "1",
              let marker = process.arguments.firstIndex(of: "--mobile-production-smoke"),
              process.arguments.indices.contains(marker + 1)
        else { return nil }
        return Layout(rawValue: process.arguments[marker + 1])
    }

    static func interfaceLanguage(process: ProcessInfo = .processInfo) -> InterfaceLanguage? {
        guard process.environment["DEN_MOBILE_UI_TESTING"] == "1",
              let marker = process.arguments.firstIndex(of: "--mobile-smoke-language"),
              process.arguments.indices.contains(marker + 1)
        else { return nil }
        return InterfaceLanguage(rawValue: process.arguments[marker + 1])
    }

    static func incomingURL(process: ProcessInfo = .processInfo) -> URL? {
        guard process.environment["DEN_MOBILE_UI_TESTING"] == "1",
              let marker = process.arguments.firstIndex(of: "--mobile-open-url"),
              process.arguments.indices.contains(marker + 1)
        else { return nil }
        return URL(string: process.arguments[marker + 1])
    }

    static func refusesFirstTitleMenuWrite(process: ProcessInfo = .processInfo) -> Bool {
        process.environment["DEN_MOBILE_UI_TESTING"] == "1"
            && process.arguments.contains("--mobile-title-menu-refusal")
    }

    static func browseRetryPolicy(process: ProcessInfo = .processInfo) -> String? {
        guard process.environment["DEN_MOBILE_UI_TESTING"] == "1",
              let marker = process.arguments.firstIndex(of: "--mobile-browse-retry-policy"),
              process.arguments.indices.contains(marker + 1)
        else { return nil }
        return process.arguments[marker + 1]
    }

    static func policyReplacement(process: ProcessInfo = .processInfo) -> Bool {
        process.environment["DEN_MOBILE_UI_TESTING"] == "1"
            && process.arguments.contains("--mobile-policy-replacement")
    }

    static func discoveryFault(process: ProcessInfo = .processInfo) -> DiscoveryFault? {
        guard process.environment["DEN_MOBILE_UI_TESTING"] == "1",
              let marker = process.arguments.firstIndex(of: "--mobile-discovery-fault"),
              process.arguments.indices.contains(marker + 1)
        else { return nil }
        return DiscoveryFault(rawValue: process.arguments[marker + 1])
    }

    static func discoveryRunID(process: ProcessInfo = .processInfo) -> String? {
        guard process.environment["DEN_MOBILE_UI_TESTING"] == "1",
              let marker = process.arguments.firstIndex(of: "--mobile-discovery-run"),
              process.arguments.indices.contains(marker + 1)
        else { return nil }
        return process.arguments[marker + 1]
    }

    static func initialSection(process: ProcessInfo = .processInfo) -> MobileSection {
        guard process.environment["DEN_MOBILE_UI_TESTING"] == "1",
              let marker = process.arguments.firstIndex(of: "--mobile-start-section"),
              process.arguments.indices.contains(marker + 1),
              let section = MobileSection(rawValue: process.arguments[marker + 1])
        else { return .home }
        return section
    }
}

enum MobileRecoverySmokeFixture {
    static func requested(process: ProcessInfo = .processInfo) -> Bool {
        process.environment["DEN_MOBILE_UI_TESTING"] == "1"
            && process.arguments.contains("--mobile-recovery-smoke")
    }
}

struct MobileServiceHeroLoadingSmokeFixture {
    let serviceName: String
    let locale: Locale

    static func requested(process: ProcessInfo = .processInfo) -> Self? {
        guard process.environment["DEN_MOBILE_UI_TESTING"] == "1",
              let marker = process.arguments.firstIndex(of: "--mobile-service-hero-loading-smoke"),
              process.arguments.indices.contains(marker + 2)
        else { return nil }
        return Self(
            serviceName: process.arguments[marker + 1],
            locale: Locale(identifier: process.arguments[marker + 2])
        )
    }
}

struct MobileServiceHeroLoadingSmokeRoot: View {
    let fixture: MobileServiceHeroLoadingSmokeFixture

    var body: some View {
        MobileServiceHeroLoadingView(serviceName: fixture.serviceName)
            .environment(\.locale, fixture.locale)
            .preferredColorScheme(.dark)
    }
}

struct MobilePlaybackRecoverySmokeFixture {
    enum Mode: String {
        case authorityLost
        case superseded
        case finalReceiptFailure
        case nextEpisodeFailure
        case caughtUp
        case continueEpisode
        case stillWatching
        case playingElsewhere
    }

    let mode: Mode
    let language: InterfaceLanguage

    static func requested(process: ProcessInfo = .processInfo) -> Self? {
        guard process.environment["DEN_MOBILE_UI_TESTING"] == "1",
              let marker = process.arguments.firstIndex(of: "--mobile-playback-recovery"),
              process.arguments.indices.contains(marker + 2),
              let mode = Mode(rawValue: process.arguments[marker + 1]),
              let language = InterfaceLanguage(rawValue: process.arguments[marker + 2])
        else { return nil }
        return Self(mode: mode, language: language)
    }

    var presentation: MobilePlaybackRecoveryPresentation {
        switch mode {
        case .authorityLost: .authorityLost
        case .superseded: .superseded
        case .finalReceiptFailure:
            .finalReceiptFailure(
                "Your progress couldn’t be saved. Try again before continuing.", retryAvailable: true
            )
        case .nextEpisodeFailure:
            .handoffFailure(
                "Den couldn’t verify whether another episode follows. Try again.", retryAvailable: true
            )
        case .caughtUp: .finished(hasNext: false)
        case .continueEpisode: .finished(hasNext: true)
        case .stillWatching: .stillWatching
        case .playingElsewhere: .playingElsewhere(.named("Living Room TV"))
        }
    }
}

struct MobilePlaybackRecoverySmokeRoot: View {
    let fixture: MobilePlaybackRecoverySmokeFixture
    @State private var presentation: MobilePlaybackRecoveryPresentation?

    init(fixture: MobilePlaybackRecoverySmokeFixture) {
        self.fixture = fixture
        _presentation = State(initialValue: fixture.presentation)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let presentation {
                MobilePlaybackRecoveryOverlay(
                    presentation: presentation,
                    onDone: { self.presentation = nil },
                    onRetry: { self.presentation = .finished(hasNext: true) },
                    onContinue: { self.presentation = .finished(hasNext: false) }
                )
            } else {
                Text(verbatim: "Recovery dismissed").accessibilityIdentifier("mobile_recovery_dismissed")
            }
        }
        .environment(\.locale, Locale(identifier: fixture.language.localeIdentifier))
        .preferredColorScheme(.dark)
    }
}

@MainActor
struct MobileRecoverySmokeRoot: View {
    @State private var state = MobileAppState(
        secure: InMemorySecureStore(),
        http: MobileProductionSmokeHTTP()
    )

    var body: some View { MobileRootView(state: state) }
}

@MainActor
struct MobileProductionSmokeRoot: View {
    let layout: MobileProductionSmokeFixture.Layout
    @State private var state: MobileAppState
    @State private var router: MobileRouter
    @State private var policyResolver = PairedTitleMetadataResolver()

    init(layout: MobileProductionSmokeFixture.Layout) {
        self.layout = layout
        let refusingStore = MobileProductionSmokeFixture.refusesFirstTitleMenuWrite()
            ? MobileOneShotRefusingLibraryStore(Self.seed) : nil
        let edgeURL = MobileProductionSmokeFixture.discoveryFault().map { fault in
            let run = MobileProductionSmokeFixture.discoveryRunID() ?? "default"
            return URL(string: "https://\(fault.rawValue)-\(run).mobile-smoke.invalid")!
        } ?? MobileAppState.defaultEdgeURL
        let router = MobileRouter()
        router.compactSelection = MobileProductionSmokeFixture.initialSection()
        _router = State(initialValue: router)
        _state = State(initialValue: MobileAppState(
            secure: InMemorySecureStore(),
            http: MobileProductionSmokeHTTP(),
            edgeURL: edgeURL,
            testingLibrarySeed: refusingStore == nil ? Self.seed : nil,
            testingLibraryStore: refusingStore
        ))
    }

    var body: some View {
        MobileRootView(state: state, router: router)
            .environment(\.horizontalSizeClass, layout == .regular ? .regular : .compact)
            .task {
                if let url = MobileProductionSmokeFixture.incomingURL() {
                    MobileAppRuntime.shared.route(url)
                }
                await state.library?.refresh(waitForDisplay: true)
                guard MobileProductionSmokeFixture.policyReplacement(),
                      let library = state.library else { return }
                _ = policyResolver.activateUnrestricted(identity: "production-smoke")
                if let authorization = policyResolver.presentationAuthorization() {
                    library.authorizePresentation(authorization)
                }
            }
            .overlay(alignment: .topTrailing) {
                if MobileProductionSmokeFixture.policyReplacement() {
                    HStack {
                        Button("Restrict") { replacePolicy(restricted: true) }
                            .accessibilityIdentifier("mobile_policy_restrict")
                        Button("Allow") { replacePolicy(restricted: false) }
                            .accessibilityIdentifier("mobile_policy_allow")
                    }
                    .padding(.top, 48).padding(.trailing, 8)
                }
            }
    }

    private func replacePolicy(restricted: Bool) {
        guard let library = state.library else { return }
        if restricted {
            _ = policyResolver.activateKid(
                identity: "production-smoke",
                policy: .init(maximumAge: 5, unknownRatings: .block), approved: []
            )
        } else {
            _ = policyResolver.activateUnrestricted(identity: "production-smoke")
        }
        if let authorization = policyResolver.presentationAuthorization() {
            library.authorizePresentation(authorization)
        }
    }

    private static let seed: [LibraryRecord] = {
        let timestamp = Date(timeIntervalSince1970: 1_735_689_600)
        var records = (550...553).map { id in
            let orderedAt = timestamp.addingTimeInterval(Double(553 - id))
            return LibraryRecord(
                id: MediaIdentifier(id: TMDBID(id), mediaType: .movie),
                status: .watchlist,
                addedAt: orderedAt,
                title: "Production Fixture Movie \(id - 549)",
                posterPath: "/production-fixture-\(id).jpg",
                year: 1999 + id - 550,
                voteAverage: 8.2,
                at: orderedAt
            )
        }
        records.append(LibraryRecord(
            id: MediaIdentifier(id: TMDBID(554), mediaType: .movie),
            status: .inProgress, progress: 0.42, timeSeconds: 2_400,
            addedAt: timestamp, title: "Production Fixture Continue Watching",
            posterPath: "/production-fixture-554.jpg", year: 2003, voteAverage: 7.8,
            at: timestamp.addingTimeInterval(1)
        ))
        return records
    }()
}

/// The production title-card view needs one deterministic persistence refusal so UI automation can prove the
/// actual context-menu action presents its alert and that the alert's Retry invokes the original desired state.
private actor MobileOneShotRefusingLibraryStore: RuntimeFencedLibraryStore {
    private let base: InMemoryLibraryStore
    private var shouldRefuseUserCommit = true

    init(_ seed: [LibraryRecord]) { base = InMemoryLibraryStore(seed) }

    func item(_ id: MediaIdentifier) async -> LibraryRecord? { await base.item(id) }
    func allActive() async -> [LibraryRecord] { await base.allActive() }
    func activeRecords(unlessAt revision: Int?) async -> LibraryActiveRead {
        await base.activeRecords(unlessAt: revision)
    }
    func revision() async -> Int? { await base.revision() }
    func durableRevision() async -> Int? { await base.durableRevision() }
    func allIncludingTombstones() async -> [LibraryRecord] { await base.allIncludingTombstones() }
    func watchlist() async -> [LibraryRecord] { await base.watchlist() }
    func continueWatching() async -> [LibraryRecord] { await base.continueWatching() }
    func trackerEvents() async throws -> [TrackerEvent] { try await base.trackerEvents() }

    func upsert(_ item: LibraryRecord) async throws { try await base.upsert(item) }
    func upsert(_ item: LibraryRecord, ifViewing expectedViewing: Int) async throws -> Bool {
        try await base.upsert(item, ifViewing: expectedViewing)
    }
    func upsertAll(_ items: [LibraryRecord]) async throws -> Int { try await base.upsertAll(items) }
    func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws {
        try refuseUserCommitIfNeeded(events)
        try await base.commit(item, events: events)
    }

    func upsert(_ item: LibraryRecord, fence: LibraryRuntimeWriteFence,
                token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        try await base.upsert(item, fence: fence, token: token)
    }
    func upsert(_ item: LibraryRecord, ifViewing expectedViewing: Int,
                fence: LibraryRuntimeWriteFence, token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        try await base.upsert(item, ifViewing: expectedViewing, fence: fence, token: token)
    }
    func upsertAll(_ items: [LibraryRecord], fence: LibraryRuntimeWriteFence,
                   token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        try await base.upsertAll(items, fence: fence, token: token)
    }
    func commit(_ item: LibraryRecord, events: [TrackerEvent], fence: LibraryRuntimeWriteFence,
                token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        try refuseUserCommitIfNeeded(events)
        return try await base.commit(item, events: events, fence: fence, token: token)
    }

    private func refuseUserCommitIfNeeded(_ events: [TrackerEvent]) throws {
        guard shouldRefuseUserCommit, !events.isEmpty else { return }
        shouldRefuseUserCommit = false
        throw LibraryStoreError()
    }
}

/// Production-root smoke tests exercise real failure/loading presentation without depending on the public network.
/// The seeded library remains available, which makes navigation and mutations deterministic on every simulator.
private actor MobileProductionSmokeFaultCounter {
    static let shared = MobileProductionSmokeFaultCounter()
    private var failedKeys: Set<String> = []

    func shouldFailOnce(_ key: String) -> Bool { failedKeys.insert(key).inserted }
}

struct MobileProductionSmokeHTTP: HTTPClient {
    // JSON fixtures are kept beside their routing conditions so a new endpoint cannot silently hit the network.
    // swiftlint:disable:next function_body_length cyclomatic_complexity
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let fault = MobileProductionSmokeFixture.discoveryFault()
        let path = request.url?.path ?? ""
        if fault == .curatedPageTwo, path.contains("/trending/movie/") {
            let page = Self.page(in: request)
            if page == 2,
               await MobileProductionSmokeFaultCounter.shared.shouldFailOnce("curated-trending-page-2") {
                return Self.response(request, status: 404, body: #"{"status_message":"Fixture page unavailable"}"#)
            }
            let ids = page == 1 ? [701, 702] : page == 2 ? [702, 703] : []
            return Self.discoveryResponse(request, page: page, ids: ids)
        }
        if let fault, fault.isCategory, path.hasSuffix("/discover/movie") {
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let page = Int(query.first(where: { $0.name == "page" })?.value ?? "1") ?? 1
            // Only the plain genre row is the fixture's category. A recipe row (e.g. Martial Arts) also filters by
            // genre 28 but adds keywords; it must not consume the one-shot fault or publish the category's cards.
            let genre = query.contains(where: { $0.name == "with_keywords" })
                ? nil : query.first(where: { $0.name == "with_genres" })?.value
            let targetPage = fault == .categoryPageTwo ? 2 : 1
            if fault != .categoryEmpty, genre == "28", page == targetPage,
               await MobileProductionSmokeFaultCounter.shared.shouldFailOnce("genre-28-page-\(page)") {
                return Self.response(request, status: 404, body: #"{"status_message":"Fixture page unavailable"}"#)
            }
            if genre == "28" {
                let ids = fault == .categoryEmpty ? [] : page == 1 ? [701, 702] : page == 2 ? [702, 703] : []
                return Self.discoveryResponse(request, page: page, ids: ids)
            }
            if fault == .categoryEmpty, genre == "35" {
                return Self.discoveryResponse(request, page: page, ids: page == 1 ? [710] : [])
            }
            return Self.discoveryResponse(request, page: page, ids: [])
        }
        if fault == .categoryEmpty || fault == .categoryPageOne || fault == .categoryPageTwo,
           path.contains("/trending/movie/") || path.contains("/movie/top_rated")
            || path.contains("/movie/upcoming") {
            return Self.discoveryResponse(request, page: 1, ids: [])
        }
        if fault == .detailRecommendationsPageTwo,
           path.contains("/movie/550/recommendations") {
            let page = Self.page(in: request)
            if page == 2,
               await MobileProductionSmokeFaultCounter.shared.shouldFailOnce("recommendations-550-page-2") {
                return Self.response(request, status: 404, body: #"{"status_message":"Fixture page unavailable"}"#)
            }
            return Self.discoveryResponse(request, page: page, ids: page == 2 ? [702, 703] : [])
        }
        if fault == .detailProviders, path.hasSuffix("/movie/550/watch/providers") {
            let body = #"""
            {"results":{
              "US":{"flatrate":[{"provider_id":8,"provider_name":"FixtureFlix","logo_path":"/fixtureflix.jpg"}]},
              "UY":{"flatrate":[{"provider_id":8,"provider_name":"FixtureFlix","logo_path":"/fixtureflix.jpg"}]}
            }}
            """#
            return Self.response(
                request, status: 200, body: body
            )
        }
        if ProcessInfo.processInfo.arguments.contains("--mobile-browse-retry-delay"),
           path.contains("/trending/movie/") || path.contains("/discover/movie")
            || path.contains("/movie/top_rated") || path.contains("/movie/upcoming") {
            try await Task.sleep(for: .milliseconds(600))
        }
        if request.url?.path.contains("/search/multi") == true {
            let body = Data(#"""
            {
              "page": 1,
              "total_pages": 1,
              "total_results": 1,
              "results": [{
                "id": 550,
                "media_type": "movie",
                "title": "Production Fixture Movie 1",
                "overview": "The deterministic Search navigation result.",
                "poster_path": "/production-fixture-550.jpg",
                "backdrop_path": "/production-fixture-backdrop.jpg",
                "vote_average": 8.4,
                "vote_count": 42000,
                "release_date": "1999-10-15",
                "genre_ids": [18, 53],
                "original_language": "en",
                "adult": false,
                "popularity": 100
              }]
            }
            """#.utf8)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
            )!
            return (body, response)
        }
        if path.contains("/movie/550") {
            // Keep loading visible long enough for the UI regression test to observe both phases. The loaded
            // copy is deliberately wide: the former ViewThatFits fallback dropped the poster only after this
            // metadata arrived and made the title column too large for its first proposal.
            try await Task.sleep(for: .milliseconds(350))
            let recommendations = fault == .detailRecommendationsPageTwo ? #"""
            {"page": 1, "total_pages": 2, "results": [{
              "id": 701,
              "title": "Fixture Recommendation 701",
              "overview": "Retained while the next page retries.",
              "poster_path": "/fixture-recommendation-701.jpg",
              "backdrop_path": null,
              "vote_average": 7.5,
              "vote_count": 100,
              "release_date": "2001-01-01",
              "genre_ids": [28],
              "original_language": "en",
              "adult": false,
              "popularity": 10
            }]}
            """# : #"{"page": 1, "total_pages": 1, "results": []}"#
            let providers = fault == .detailProviders ? ""
                : fault == .detailProvidersEmpty || fault == .detailMetadataEmpty ? #"""
              "watch/providers": {"results": {"US": {"flatrate": []}}},
            """# : #"""
              "watch/providers": {"results": {
                "US": {"flatrate": [
                  {"provider_id": 8, "provider_name": "FixtureFlix", "logo_path": "/fixtureflix.jpg", "display_priority": 1},
                  {"provider_id": 1796, "provider_name": "FixtureFlix Standard with Ads", "logo_path": "/fixtureflix-ads.jpg", "display_priority": 9}
                ]},
                "UY": {"flatrate": [{"provider_id": 8, "provider_name": "FixtureFlix", "logo_path": "/fixtureflix.jpg"}]},
                "FI": {"flatrate": [{"provider_id": 337, "provider_name": "FixtureFlix FI", "logo_path": "/fixtureflix-fi.jpg"}]}
              }},
            """#
            var body = Data(#"""
            {
              "id": 550,
              "imdb_id": "tt0137523",
              "title": "Production Fixture Movie 1 With Loaded Metadata",
              "overview": "The deterministic loaded detail used by the mobile layout regression test.",
              "tagline": "Loaded detail metadata",
              "poster_path": "/production-fixture-550.jpg",
              "backdrop_path": "/production-fixture-backdrop.jpg",
              "vote_average": 8.4,
              "vote_count": 42000,
              "release_date": "1999-10-15",
              "genres": [{"id": 18, "name": "Drama"}, {"id": 53, "name": "Thriller"}],
              "production_countries": [{"iso_3166_1": "US", "name": "United States"}],
              "runtime": 139,
              "status": "Released",
              "homepage": "",
              "original_language": "en",
              "spoken_languages": [{"english_name": "English", "iso_639_1": "en", "name": "English"}],
              "production_companies": [{"name": "Fixture Studio"}],
              "budget": 63000000,
              "revenue": 100000000,
              "release_dates": {"results": [{"iso_3166_1": "US", "release_dates": [{"certification": "R"}]}]},
              \#(providers)
              "belongs_to_collection": null,
              "adult": false,
              "credits": {"cast": [], "crew": [{
                "id": 99, "name": "Fixture Director", "job": "Director",
                "department": "Directing", "profile_path": null
              }]},
              "recommendations": \#(recommendations),
              "videos": {"results": []}
            }
            """#.utf8)
            if fault == .detailMetadataEmpty,
               var object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                object["production_countries"] = []
                object["spoken_languages"] = []
                object["production_companies"] = []
                object["budget"] = 0
                object["revenue"] = 0
                object["credits"] = ["cast": [], "crew": []]
                body = (try? JSONSerialization.data(withJSONObject: object)) ?? body
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json", "Cache-Control": "public, max-age=3600"]
            )!
            return (body, response)
        }
        // A deterministic HTTP miss keeps unrelated production-root requests fail-closed without teaching the
        // resilience layer that the entire fixture origin is offline and opening its circuit before Detail loads.
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
        )!
        return (Data(#"{"status_message":"Not found"}"#.utf8), response)
    }

    private static func page(in request: URLRequest) -> Int {
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Int(query.first(where: { $0.name == "page" })?.value ?? "1") ?? 1
    }

    private static func discoveryResponse(_ request: URLRequest, page: Int, ids: [Int])
        -> (Data, HTTPURLResponse) {
        let results = ids.map { id in
            #"""
            {"id":\#(id),"title":"Fixture Discovery \#(id)",
            "overview":"Deterministic discovery card.",
            "poster_path":"/fixture-discovery-\#(id).jpg","backdrop_path":null,
            "vote_average":7.5,"vote_count":100,"release_date":"2001-01-01",
            "genre_ids":[28],"original_language":"en","adult":false,"popularity":10}
            """#
        }.joined(separator: ",")
        return response(
            request, status: 200,
            body: #"{"page":\#(page),"total_pages":3,"total_results":3,"results":[\#(results)]}"#
        )
    }

    private static func response(_ request: URLRequest, status: Int, body: String)
        -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
        )!
        return (Data(body.utf8), response)
    }
}

/// Deterministic, non-secret state used only by the DenMobile UI-test process.
///
/// This harness never constructs a household session, opens Keychain, or sends a network request. It therefore
/// cannot grant access to a production capability even if a developer launches the Debug app with these arguments.
enum MobileSmokeFixture: String, CaseIterable {
    case local
    case owner
    case kid
    case playback

    static func requested(process: ProcessInfo = .processInfo) -> Self? {
        requested(arguments: process.arguments, environment: process.environment)
    }

    static func requested(arguments: [String], environment: [String: String]) -> Self? {
        guard environment["DEN_MOBILE_UI_TESTING"] == "1",
              let marker = arguments.firstIndex(of: "--mobile-smoke-fixture"),
              arguments.indices.contains(marker + 1)
        else { return nil }
        return Self(rawValue: arguments[marker + 1])
    }
}

@MainActor
@Observable
final class MobileSmokeFixtureModel {
    enum Authority: String {
        case local = "Local only"
        case owner = "Owner"
        case kid = "Kids"
    }

    private static let episodeCount = 3
    private static let targets = ["Living Room TV", "Bedroom TV"]

    var authority: Authority
    var searchQuery = ""
    private(set) var searchResults: [String] = []
    var presentedTitle: String?
    private(set) var isWatchlisted = false
    private(set) var selectedEpisode = 1
    private(set) var episodePlaybackStatus = "Not playing"
    private(set) var watchedEpisodes: Set<Int> = []
    private(set) var playbackAuthorized: Bool
    private(set) var playbackTarget: String?
    private(set) var playbackStatus = "Ready"
    private(set) var lastPlaybackTarget: String?
    private(set) var nativeSource = "Not selected"
    private(set) var nativePlaybackStatus = "Ready at 18:42"
    private(set) var nativeAudioTrack = "English"
    private(set) var nativeSubtitleTrack = "Automatic"
    let nativePlaybackAvailable: Bool

    init(fixture: MobileSmokeFixture) {
        authority = switch fixture {
        case .local: .local
        case .owner, .playback: .owner
        case .kid: .kid
        }
        playbackAuthorized = fixture != .local
        playbackTarget = fixture == .local ? nil : Self.targets[0]
        nativePlaybackAvailable = fixture == .playback
    }

    var canControlPlayback: Bool { authority != .local && playbackAuthorized && playbackTarget != nil }
    var canAdministerDevices: Bool { authority == .owner }
    var selectedEpisodeLabel: String { "Season 1, Episode \(selectedEpisode)" }
    var watchedSummary: String { "\(watchedEpisodes.count) of \(Self.episodeCount) seen" }
    var availableTargetSummary: String { canControlPlayback ? "2 available" : "None" }

    func search() {
        searchResults = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? [] : ["Fixture Result"]
    }

    func toggleWatchlist() {
        isWatchlisted.toggle()
    }

    func selectEpisode(_ episode: Int) {
        guard (1...Self.episodeCount).contains(episode) else { return }
        selectedEpisode = episode
    }

    func playEpisode(_ episode: Int) {
        selectEpisode(episode)
        episodePlaybackStatus = "Playing Season 1, Episode \(selectedEpisode)"
    }

    func markSelectedEpisodeSeen() {
        watchedEpisodes.insert(selectedEpisode)
    }

    func markSeriesSeen() {
        watchedEpisodes = Set(1...Self.episodeCount)
    }

    func unwatchSeries() {
        watchedEpisodes = []
    }

    func controlPlayback(_ command: String) {
        guard canControlPlayback, let playbackTarget else { return }
        playbackStatus = command
        lastPlaybackTarget = playbackTarget
    }

    func switchPlaybackTarget() {
        guard canControlPlayback, let playbackTarget,
              let index = Self.targets.firstIndex(of: playbackTarget) else { return }
        self.playbackTarget = Self.targets[(index + 1) % Self.targets.count]
        controlPlayback("Playing")
    }

    func selectNativeSource(_ source: String) {
        guard nativePlaybackAvailable else { return }
        nativeSource = source
        nativePlaybackStatus = "Ready at 18:42"
    }

    func toggleNativePlayback() {
        guard nativePlaybackAvailable, nativeSource != "Not selected" else { return }
        nativePlaybackStatus = nativePlaybackStatus == "Playing" ? "Paused at 18:42" : "Playing"
    }

    func toggleNativeSubtitles() {
        guard nativePlaybackAvailable else { return }
        nativeSubtitleTrack = nativeSubtitleTrack == "Off" ? "Automatic" : "Off"
    }

    func switchAuthority(to replacement: Authority) {
        guard replacement != authority else { return }
        authority = replacement
        searchQuery = ""
        searchResults = []
        presentedTitle = nil
        // A profile transition must not retain the prior session's capability or playback receipt.
        playbackAuthorized = false
        playbackTarget = nil
        playbackStatus = "Unavailable"
        lastPlaybackTarget = nil
    }
}

struct MobileSmokeFixtureRoot: View {
    private enum Tab: String, CaseIterable {
        case home, search, settings

        var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
        var image: String {
            switch self {
            case .home: "house"
            case .search: "magnifyingglass"
            case .settings: "gearshape"
            }
        }
    }

    @State private var model: MobileSmokeFixtureModel
    @State private var selectedTab = Tab.home
    @State private var confirmsUnwatchAll = false
    @State private var showsNativeSources = false
    @State private var showsNativePlayer = false

    init(fixture: MobileSmokeFixture) {
        _model = State(initialValue: MobileSmokeFixtureModel(fixture: fixture))
    }

    var body: some View {
        ZStack {
            NavigationStack { home }
                .opacity(selectedTab == .home ? 1 : 0)
                .allowsHitTesting(selectedTab == .home)
                .accessibilityHidden(selectedTab != .home)
            NavigationStack { search }
                .opacity(selectedTab == .search ? 1 : 0)
                .allowsHitTesting(selectedTab == .search)
                .accessibilityHidden(selectedTab != .search)
            NavigationStack { settings }
                .opacity(selectedTab == .settings ? 1 : 0)
                .allowsHitTesting(selectedTab == .settings)
                .accessibilityHidden(selectedTab != .settings)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { fixtureNavigation }
        .tint(MobileTheme.accent)
        .preferredColorScheme(.dark)
        .sheet(isPresented: detailPresented) { detail }
        .sheet(isPresented: $showsNativeSources) { nativeSourcePicker }
        .fullScreenCover(isPresented: $showsNativePlayer) { nativePlayer }
        .alert("Mark every episode unwatched?", isPresented: $confirmsUnwatchAll) {
            Button("Unwatch All Episodes", role: .destructive) { model.unwatchSeries() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This fixture clears all three episode results.")
        }
    }

    private var fixtureNavigation: some View {
        HStack(spacing: 0) {
            ForEach(Tab.allCases, id: \.self) { tab in
                Button { selectedTab = tab } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.image)
                        Text(tab.title).font(.caption2)
                    }
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(selectedTab == tab ? MobileTheme.accent : .secondary)
                .accessibilityIdentifier("smoke_tab_\(tab.rawValue)")
                .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
        .background(.bar)
    }

    private var home: some View {
        List {
            Section("Library") {
                LabeledContent("Authority", value: model.authority.rawValue)
                    .accessibilityIdentifier("smoke_authority_value")
                Button("Open Fixture Detail") { model.presentedTitle = "Fixture Series" }
                    .accessibilityIdentifier("smoke_open_detail")
                Button(model.isWatchlisted ? "Remove from Watchlist" : "Add to Watchlist") {
                    model.toggleWatchlist()
                }
                .accessibilityIdentifier("smoke_watchlist_action")
            }
            episodeSection
            if model.canControlPlayback { playbackSection }
            if model.nativePlaybackAvailable { nativePlaybackSection }
        }
        .navigationTitle("Home")
    }

    private var episodeSection: some View {
        Section("Episodes") {
            LabeledContent("Selected", value: model.selectedEpisodeLabel)
                .accessibilityIdentifier("smoke_selected_episode")
            ForEach(1...3, id: \.self) { episode in
                Button("Play Episode \(episode)") { model.playEpisode(episode) }
                    .accessibilityIdentifier("smoke_play_episode_\(episode)")
            }
            Text(model.episodePlaybackStatus).accessibilityIdentifier("smoke_episode_playback_status")
            Button("Mark Seen") { model.markSelectedEpisodeSeen() }
                .accessibilityIdentifier("smoke_mark_episode_seen")
            Button("Mark Series Seen") { model.markSeriesSeen() }
                .accessibilityIdentifier("smoke_mark_series_seen")
            Button("Unwatch All", role: .destructive) { confirmsUnwatchAll = true }
                .accessibilityIdentifier("smoke_unwatch_all")
            Text(model.watchedSummary).accessibilityIdentifier("smoke_episode_status")
        }
    }

    private var playbackSection: some View {
        Section("Playback") {
            LabeledContent("Controlling", value: model.playbackTarget ?? "None")
                .accessibilityIdentifier("smoke_playback_target")
            Button("Play") { model.controlPlayback("Playing") }
                .accessibilityIdentifier("smoke_play")
            Button("Pause") { model.controlPlayback("Paused") }
                .accessibilityIdentifier("smoke_pause")
            Button("Skip back 15 seconds") { model.controlPlayback("Skipped back 15 seconds") }
                .accessibilityIdentifier("smoke_skip_back_15")
            Button("Skip ahead 30 seconds") { model.controlPlayback("Skipped ahead 30 seconds") }
                .accessibilityIdentifier("smoke_skip_ahead_30")
            Button("Switch TV") { model.switchPlaybackTarget() }
                .accessibilityIdentifier("smoke_switch_target")
            Text(model.playbackStatus).accessibilityIdentifier("smoke_playback_status")
        }
    }

    private var nativePlaybackSection: some View {
        Section("On This Device") {
            LabeledContent("Resume", value: "18:42")
                .accessibilityIdentifier("smoke_native_resume")
            LabeledContent("Source", value: model.nativeSource)
                .accessibilityIdentifier("smoke_native_source")
            Button("Choose Source") { showsNativeSources = true }
                .accessibilityIdentifier("smoke_native_choose_source")
            Button("Open Player") { showsNativePlayer = true }
                .disabled(model.nativeSource == "Not selected")
                .accessibilityIdentifier("smoke_native_open_player")
        }
    }

    private var nativeSourcePicker: some View {
        NavigationStack {
            List {
                Button("1080p · Direct") {
                    model.selectNativeSource("1080p · Direct")
                    showsNativeSources = false
                }
                .accessibilityIdentifier("smoke_native_source_1080p")
                Button("720p · Direct") {
                    model.selectNativeSource("720p · Direct")
                    showsNativeSources = false
                }
                .accessibilityIdentifier("smoke_native_source_720p")
            }
            .navigationTitle("Choose Source")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showsNativeSources = false }
                }
            }
        }
    }

    private var nativePlayer: some View {
        NavigationStack {
            List {
                LabeledContent("Source", value: model.nativeSource)
                    .accessibilityIdentifier("smoke_native_player_source")
                LabeledContent("Status", value: model.nativePlaybackStatus)
                    .accessibilityIdentifier("smoke_native_player_status")
                LabeledContent("Audio", value: model.nativeAudioTrack)
                    .accessibilityIdentifier("smoke_native_audio")
                LabeledContent("Subtitles", value: model.nativeSubtitleTrack)
                    .accessibilityIdentifier("smoke_native_subtitles")
                Button("Play or Pause") { model.toggleNativePlayback() }
                    .accessibilityIdentifier("smoke_native_play_pause")
                Button("Toggle Subtitles") { model.toggleNativeSubtitles() }
                    .accessibilityIdentifier("smoke_native_toggle_subtitles")
                Text("PiP, AirPlay routes, decoder compatibility, and background playback require a physical-device check.")
                    .font(.footnote)
            }
            .navigationTitle("Fixture Player")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showsNativePlayer = false }
                        .accessibilityIdentifier("smoke_native_done")
                }
            }
        }
    }

    private var search: some View {
        List {
            TextField("Search Den", text: $model.searchQuery)
                .accessibilityIdentifier("smoke_search_field")
            Button("Search") { model.search() }.accessibilityIdentifier("smoke_search_action")
            ForEach(model.searchResults, id: \.self) { result in
                Text(result).accessibilityIdentifier("smoke_search_result")
            }
        }
        .navigationTitle("Search")
    }

    private var settings: some View {
        List {
            Section("Profiles") {
                Button("Use Owner") { model.switchAuthority(to: .owner) }
                    .accessibilityIdentifier("smoke_use_owner")
                Button("Use Kids") { model.switchAuthority(to: .kid) }
                    .accessibilityIdentifier("smoke_use_kid")
            }
            if model.canAdministerDevices {
                Section("Devices") {
                    Button("Manage linked devices") {}
                        .accessibilityIdentifier("smoke_manage_devices")
                }
                Section("Household administration") {
                    // The fixture shows the links whether or not this build names a Den Web.
                    let origin = DenWeb.origin ?? URL(string: "https://den.example")!
                    MobileCredentialHandoffs(presentation: MobileCredentialHandoffPresentation(
                        metadataURL: DenWeb.settings("connections", origin: origin)!,
                        appleTVAccessURL: DenWeb.settings("advanced", origin: origin)!
                    ))
                }
            }
            Section("Remote Playback") {
                LabeledContent("Available TVs", value: model.availableTargetSummary)
                    .accessibilityIdentifier("settings_playback_targets")
                if let target = model.lastPlaybackTarget {
                    LabeledContent("Last Play command", value: target)
                        .accessibilityIdentifier("settings_last_play_target")
                }
            }
            Section("About") {
                NavigationLink { MobileTermsView() } label: {
                    Label("Terms of Use", systemImage: "doc.text")
                }
                .accessibilityIdentifier("smoke_terms_link")
            }
        }
        .navigationTitle("Settings")
    }

    private var detail: some View {
        NavigationStack {
            List {
                Text(model.presentedTitle ?? "").accessibilityIdentifier("smoke_detail_title")
                if model.canControlPlayback {
                    Button("Play on \(model.playbackTarget ?? "TV")") { model.controlPlayback("Playing") }
                        .accessibilityIdentifier("smoke_detail_play_on_tv")
                }
                Button("Switch to Kids") { model.switchAuthority(to: .kid) }
                    .accessibilityIdentifier("smoke_detail_use_kid")
            }
            .navigationTitle("Details")
        }
    }

    private var detailPresented: Binding<Bool> {
        Binding(
            get: { model.presentedTitle != nil },
            set: { if !$0 { model.presentedTitle = nil } }
        )
    }
}
#endif
