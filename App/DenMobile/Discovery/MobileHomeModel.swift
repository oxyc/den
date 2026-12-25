import DenKit
import DenLibraryClient
import Foundation
import Observation

/// Process-wide launch milestone ownership. Home models are scene/profile local, so replacements share this owner:
/// a stale model can publish nothing, and the first authoritative model reaching each milestone reports it once.
@MainActor
final class MobileLaunchTelemetry {
    static let shared = MobileLaunchTelemetry(reportPayload: { stage, route in
        PerformanceAudit.report(journey: .launch, stage: stage, route: route,
                                durationMs: Perf.sinceProcessStart)
    })

    private var reported: Set<PerformanceAudit.Stage> = []
    private let reporter: (PerformanceAudit.Stage, PerformanceAudit.Route) -> Void

    init(reporter: @escaping (PerformanceAudit.Stage) -> Void) {
        self.reporter = { stage, _ in reporter(stage) }
    }

    init(reportPayload: @escaping (PerformanceAudit.Stage, PerformanceAudit.Route) -> Void) {
        reporter = reportPayload
    }

    func report(_ stage: PerformanceAudit.Stage, route: PerformanceAudit.Route = .home) {
        // A pairing/recovery gate can settle launch before Home exists. Content reached after that is a later user
        // action and must not produce an impossible settled-before-content launch payload pair.
        guard stage != .content || !reported.contains(.settled) else { return }
        guard reported.insert(stage).inserted else { return }
        reporter(stage, route)
    }
}

/// Home's first-content and settled signposts for one load. Movies and Series time their loads in `MobileBrowseView`,
/// so a browse load opens neither; a refresh with rows already on screen has no first content to wait for.
@MainActor
struct HomeLoadSignposts {
    private let home: Bool
    private var firstContent: Perf.Span?
    private var settled: Perf.Span?

    init(home: Bool, showing: Bool) {
        self.home = home
        firstContent = home && !showing ? Perf.begin("home: first content") : nil
        settled = home ? Perf.begin("home: settled") : nil
    }

    /// Content reached the screen, described by `detail`; nil when this step showed none.
    mutating func contentShown(_ detail: String?) {
        guard let detail else { return }
        if home { ScreenMetrics.completeTransition(for: .home, detail: detail) }
        guard let span = firstContent else { return }
        Perf.end(span, detail)
        firstContent = nil
    }

    /// The load has published its last answer.
    mutating func settle(_ detail: String) {
        contentShown(detail)
        guard let span = settled else { return }
        Perf.end(span, detail)
        settled = nil
    }

    /// Discards whatever a superseded or cancelled load left open.
    mutating func finish() {
        firstContent.map(Perf.discard)
        firstContent = nil
        settled.map(Perf.discard)
        settled = nil
    }
}

/// A scene-local discovery load. The generation fence prevents a response for one profile/library authority from
/// appearing after the shell has switched to another.
@MainActor
@Observable
final class MobileHomeModel {
    private struct LoadAuthority {
        let reportsLaunch: Bool
        let isCurrent: @MainActor () -> Bool
    }

    enum Phase {
        case idle
        case loading
        case loaded([DiscoveryShelf])
        case restricted
        case failed(DenErrorCause)
    }

    private(set) var phase: Phase = .idle
    private(set) var publicationRevision = 0
    /// The services each Coming Soon title is coming to (`HomeReleases.comingSoon`), for its card's line.
    private(set) var comingServices: [MediaIdentifier: [String]] = [:]
    private var generation: UInt64 = 0
    private let launchTelemetry: MobileLaunchTelemetry

    init(launchTelemetry: MobileLaunchTelemetry = .shared) {
        self.launchTelemetry = launchTelemetry
    }

    var isLoaded: Bool {
        if case .loaded = phase { return true }
        return false
    }

    private func reportLaunchComplete(_ authority: LoadAuthority) {
        guard authority.reportsLaunch else { return }
        launchTelemetry.report(.content)
        launchTelemetry.report(.settled)
    }

    func load(client: TMDBClient, allowsDiscovery: Bool,
              preferences: PairedPlaybackPreferences? = nil,
              hidingWatchedWith library: LibraryModel? = nil,
              browseMediaType: MediaType? = nil,
              saved: SavedShelfStore? = nil,
              reportsLaunch: Bool = false,
              providerIDs: [Int] = [],
              releases: (@Sendable () async -> HomeReleases.Releases)? = nil,
              arrivals: (@Sendable () async -> [MediaItem])? = nil,
              coming: (@Sendable () async -> [PooledTitle])? = nil,
              isCurrent: @MainActor @escaping () -> Bool = { true },
              fetch: (@MainActor @Sendable () async throws -> [DiscoveryShelf])? = nil) async {
        generation &+= 1
        let expected = generation
        let authority = LoadAuthority(reportsLaunch: reportsLaunch, isCurrent: isCurrent)
        var signposts = HomeLoadSignposts(home: browseMediaType == nil, showing: isLoaded)
        defer { signposts.finish() }
        guard allowsDiscovery else {
            publishRestricted(authority)
            signposts.settle("restricted")
            return
        }
        let catalog = HomeDiscoveryCatalog(client: client, providerIDs: providerIDs)
        guard await showSaved(saved, generation: expected, preferences: preferences, library: library,
                              authority: authority) else { return }
        signposts.contentShown(isLoaded ? "saved rows" : nil)
        let hadSavedOnScreen = isLoaded
        let fetchOperation: @MainActor @Sendable () async throws -> [DiscoveryShelf] = fetch ?? {
            try await Self.shelves(catalog, browseMediaType)
        }
        async let fetched = fetchOperation()
        async let fetchedReleases = Self.releases(releases: releases, arrivals: arrivals, coming: coming)
        do {
            let shelves = try await fetched
            guard generation == expected, !Task.isCancelled, isCurrent() else { return }
            if !hadSavedOnScreen {
                // First cold load with nothing saved: paint the spine immediately while service releases finish.
                publishLoaded(Self.visible(shelves, preferences: preferences, library: library))
                reportLaunchComplete(authority)
                signposts.contentShown("fresh rows")
            }
            let resolved = await fetchedReleases
            guard generation == expected, !Task.isCancelled, isCurrent() else { return }
            let kept = HomeReleases.placingComingSoon(
                resolved.coming.map(\.item), in: HomeReleases.merged(into: shelves, arrivals: resolved.arrivals)
            )
            comingServices = Dictionary(resolved.coming.map { ($0.item.identifier, $0.services) }) { first, _ in first }
            publishLoaded(Self.visible(kept, preferences: preferences, library: library))
            reportLaunchComplete(authority)
            signposts.settle("\(kept.count) row(s)")
            await saved?.save(kept, heroShelfID: kept.first?.id)
        } catch is CancellationError {
            // A profile switch or navigation pop owns cancellation; its replacement load decides the next phase.
        } catch {
            guard generation == expected, !Task.isCancelled, isCurrent() else { return }
            // A failed reconciliation must not erase the complete saved page already on screen.
            if case .loaded = phase {} else {
                phase = .failed(DenErrorCopy.listPageCause(of: error))
                publicationRevision &+= 1
            }
            if authority.reportsLaunch { launchTelemetry.report(.settled) }
            signposts.settle("failed")
        }
    }

    func invalidate() {
        generation &+= 1
    }

    private func publishLoaded(_ visible: [DiscoveryShelf]) {
        // Saved Home was already the exact fresh answer: do not dirty the complete SwiftUI graph merely because
        // reconciliation proved that nothing changed.
        if case .loaded(let current) = phase, !Self.requiresPublication(current: current, fresh: visible) { return }
        phase = .loaded(visible)
        publicationRevision &+= 1
    }

    /// The arrivals and Coming Soon pools, asked together; a source not given answers nothing.
    private nonisolated static func releases(
        releases: (@Sendable () async -> HomeReleases.Releases)?,
        arrivals: (@Sendable () async -> [MediaItem])?, coming: (@Sendable () async -> [PooledTitle])?
    ) async -> (arrivals: [MediaItem], coming: [PooledTitle]) {
        if let releases {
            let both = await releases()
            return (both.arrivals, both.comingSoon)
        }
        async let landed = arrivals?() ?? []
        async let upcoming = coming?() ?? []
        return await (landed, upcoming)
    }

    func seed(_ shelves: [DiscoveryShelf]) {
        guard !shelves.isEmpty else { return }
        if case .loaded = phase { return }
        phase = .loaded(shelves)
        publicationRevision &+= 1
    }

    private func publishRestricted(_ authority: LoadAuthority) {
        guard authority.isCurrent() else { return }
        phase = .restricted
        publicationRevision &+= 1
        if authority.reportsLaunch { launchTelemetry.report(.settled) }
    }

    private func showSaved(_ saved: SavedShelfStore?, generation expected: UInt64,
                           preferences: PairedPlaybackPreferences?, library: LibraryModel?,
                           authority: LoadAuthority) async -> Bool {
        if case .loaded = phase { return true }
        let span = Perf.begin("home: saved rows decode")
        guard let kept = await saved?.load(), !kept.isEmpty else {
            Perf.end(span, "miss")
            guard generation == expected, !Task.isCancelled, authority.isCurrent() else { return false }
            phase = .loading
            publicationRevision &+= 1
            return true
        }
        Perf.end(span, "\(kept.count) row(s)")
        guard generation == expected, !Task.isCancelled, authority.isCurrent() else { return false }
        phase = .loaded(Self.visible(kept, preferences: preferences, library: library))
        publicationRevision &+= 1
        if authority.reportsLaunch { launchTelemetry.report(.content) }
        return true
    }

    private nonisolated static func shelves(_ catalog: HomeDiscoveryCatalog,
                                            _ mediaType: MediaType?) async throws -> [DiscoveryShelf] {
        if let mediaType { return try await catalog.shelves(for: mediaType) }
        return try await catalog.shelves()
    }

    static func visible(_ shelves: [DiscoveryShelf], preferences: PairedPlaybackPreferences?,
                        library: LibraryModel?) -> [DiscoveryShelf] {
        let filter = preferences?.discovery ?? ContentDiscoveryPreferences()
        let isWatched = library.map { library in { library.isWatched($0) } }
        return shelves.compactMap { shelf in
            let items = filter.visible(shelf.items, isWatched: isWatched)
            return items.isEmpty ? nil : DiscoveryShelf(id: shelf.id, heading: shelf.heading, items: items)
        }
    }

    static func requiresPublication(current: [DiscoveryShelf], fresh: [DiscoveryShelf]) -> Bool {
        current != fresh
    }

}

/// The same first-paint contract as Web/tvOS: a fresh personal ranking opens the next visit before network work
/// can replace it. Presentation snapshots are profile-scoped and never retained for a restricted profile.
enum MobileBillboardRetention {
    private struct Snapshot: Codable {
        let at: Date
        let slides: [Slide]
    }

    private struct Slide: Codable {
        let identifier: MediaIdentifier
        let title: String
        let overview: String
        let posterPath: String?
        let backdropPath: String?
        let voteAverage: Double
        let ratingSource: String
        let voteCount: Int?
        let releaseDate: Date?
        let genreIDs: [Int]
        let originalLanguage: String?
        let popularity: Double
        let adult: Bool

        init(_ item: MediaItem) {
            identifier = item.identifier; title = item.title; overview = item.overview
            posterPath = item.posterPath; backdropPath = item.backdropPath
            voteAverage = item.ratingSource == .tmdb ? 0 : item.voteAverage
            ratingSource = item.ratingSource.rawValue; voteCount = item.voteCount
            releaseDate = item.releaseDate; genreIDs = item.genreIDs
            originalLanguage = item.originalLanguage; popularity = item.popularity; adult = item.adult
        }

        var item: MediaItem {
            let source = RatingSource(rawValue: ratingSource) ?? .tmdb
            return MediaItem(
                identifier: identifier, title: title, overview: overview,
                posterPath: posterPath, backdropPath: backdropPath,
                voteAverage: source == .tmdb ? 0 : voteAverage, releaseDate: releaseDate,
                genreIDs: genreIDs, originalLanguage: originalLanguage, popularity: popularity, adult: adult,
                ratingSource: source, voteCount: voteCount
            )
        }
    }

    private static func key(_ authority: String, policy: String) -> String {
        let safe = Data("\(authority)\u{0}\(policy)".utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
        return "den.mobile.billboard.personal.v2.\(safe)"
    }

    static func opening(authority: String, policy: String = "", now: Date = Date(),
                        defaults: UserDefaults = TestRunEdgeGuard.retentionDefaults) -> [MediaItem] {
        guard let data = defaults.data(forKey: key(authority, policy: policy)),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              BillboardTaste.isFresh(snapshot.at, now: now) else { return [] }
        return snapshot.slides.map(\.item)
    }

    static func keep(_ items: [MediaItem], authority: String, policy: String = "", now: Date = Date(),
                     defaults: UserDefaults = TestRunEdgeGuard.retentionDefaults) {
        guard !items.isEmpty,
              let data = try? JSONEncoder().encode(Snapshot(at: now, slides: items.map(Slide.init))) else { return }
        defaults.set(data, forKey: key(authority, policy: policy))
    }
}

enum MobileAtlasTaxonomyRetention {
    private struct Snapshot: Codable { let at: Date; let subgenres: [String]; let moods: [String] }

    private static func key(authority: String, policy: String) -> String {
        Data("\(authority)\u{0}\(policy)".utf8).base64EncodedString()
    }

    static func opening(authority: String, policy: String, now: Date = Date(),
                        defaults: UserDefaults = TestRunEdgeGuard.retentionDefaults) -> (subgenres: [String], moods: [String]) {
        guard let data = defaults.data(forKey: "den.mobile.atlas.taxonomy.v1.\(key(authority: authority, policy: policy))"),
              let value = try? JSONDecoder().decode(Snapshot.self, from: data),
              BillboardTaste.isFresh(value.at, now: now) else { return ([], []) }
        return (value.subgenres, value.moods)
    }

    static func keep(subgenres: [String], moods: [String], authority: String, policy: String,
                     now: Date = Date(),
                     defaults: UserDefaults = TestRunEdgeGuard.retentionDefaults) {
        guard let data = try? JSONEncoder().encode(Snapshot(at: now, subgenres: subgenres, moods: moods)) else { return }
        defaults.set(data, forKey: "den.mobile.atlas.taxonomy.v1.\(key(authority: authority, policy: policy))")
    }
}

enum MobileHomeDiscoveryPolicyRetention {
    private static func key(authority: String, metadataPolicy: String) -> String {
        let value = Data("\(authority)\u{0}\(metadataPolicy)".utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
        return "den.mobile.home.discovery-policy.v1.\(value)"
    }

    static func opening(authority: String, metadataPolicy: String,
                        defaults: UserDefaults = TestRunEdgeGuard.retentionDefaults) -> String? {
        defaults.string(forKey: key(authority: authority, metadataPolicy: metadataPolicy))
    }

    static func keep(_ policy: String, authority: String, metadataPolicy: String,
                     defaults: UserDefaults = TestRunEdgeGuard.retentionDefaults) {
        defaults.set(policy, forKey: key(authority: authority, metadataPolicy: metadataPolicy))
    }
}

struct MobileHomeOpeningSnapshot: Sendable, Equatable {
    struct Identity: Sendable, Equatable {
        let authority: String
        let discoveryPolicy: String
        var key: String { authority + ":" + discoveryPolicy }
    }
    let authority: String
    let discoveryPolicy: String
    let shelves: [DiscoveryShelf]
    let atlasShelves: [DiscoveryShelf]
    let continuing: SavedContinueWatching?
    let billboard: [MediaItem]

    var key: String { authority + ":" + discoveryPolicy }

    @MainActor
    static func identity(session: PairedLibrarySession) -> Identity? {
        let profile = session.activeProfile
        let authority = if let profile {
            "household:\(session.namespaceID):profile:\(profile.id.rawValue):\(profile.role.rawValue)"
        } else {
            "household:\(session.namespaceID):legacy"
        }
        let policy = profile?.policy
        let continuePolicy = "scope=\(session.metadataPresentationCacheScope)"
            + "&age=\(policy?.maximumAge.map(String.init) ?? "-")"
            + "&unknown=\(policy?.unknownRatings.rawValue ?? "allow")"
        let discoveryPolicy = MobileHomeDiscoveryPolicyRetention.opening(
            authority: authority, metadataPolicy: continuePolicy
        ) ?? continuePolicy + ":preferences-pending"
        return Identity(authority: authority, discoveryPolicy: discoveryPolicy)
    }

    @MainActor
    static func load(session: PairedLibrarySession) async -> Self? {
        guard let identity = identity(session: session) else { return nil }
        let authority = identity.authority
        let discoveryPolicy = identity.discoveryPolicy
        let policy = session.activeProfile?.policy
        let continuePolicy = "scope=\(session.metadataPresentationCacheScope)"
            + "&age=\(policy?.maximumAge.map(String.init) ?? "-")"
            + "&unknown=\(policy?.unknownRatings.rawValue ?? "allow")"
        let profileKey = "mobile:" + authority
        let rows = SavedShelfStore(
            profile: profileKey, surface: .home, policy: discoveryPolicy,
            currentPolicy: { discoveryPolicy }
        )
        let atlas = SavedShelfStore(
            profile: profileKey, surface: .homeAtlas, policy: discoveryPolicy,
            currentPolicy: { discoveryPolicy }
        )
        let continuing = SavedContinueWatchingStore(
            profile: profileKey, policy: continuePolicy, currentPolicy: { continuePolicy }
        )
        async let savedRows = rows.load()
        async let savedAtlas = atlas.load()
        async let savedContinuing = continuing.load()
        async let billboard = Task.detached(priority: .userInitiated) {
            MobileBillboardRetention.opening(authority: authority, policy: discoveryPolicy)
        }.value
        return await Self(
            authority: authority, discoveryPolicy: discoveryPolicy,
            shelves: savedRows ?? [], atlasShelves: savedAtlas ?? [],
            continuing: savedContinuing, billboard: billboard
        )
    }
}

struct MobileContentContext: Hashable {
    let library: ObjectIdentifier
    let authority: String

    /// Captures both the activity store and the authenticated viewer that may use it. A profile's role is part of
    /// the authority so a directory change cannot leave Owner discovery visible after that profile becomes a Kid.
    @MainActor
    init(state: MobileAppState, library: LibraryModel) {
        self.library = ObjectIdentifier(library)
        if state.isContinuingLocally {
            authority = "local"
        } else if let session = state.pairedLibrarySession {
            if let profile = session.activeProfile {
                authority = "household:\(session.namespaceID):profile:\(profile.id.rawValue):\(profile.role.rawValue)"
            } else {
                authority = "household:\(session.namespaceID):legacy"
            }
        } else {
            authority = "unavailable"
        }
    }

    /// Destinations retain their captured library by design. Require the root state to still publish that exact
    /// instance as well as the same viewer authority before displaying metadata or accepting a write.
    @MainActor
    func isCurrent(in state: MobileAppState, library capturedLibrary: LibraryModel) -> Bool {
        guard let liveLibrary = state.library, liveLibrary === capturedLibrary else { return false }
        return self == Self(state: state, library: capturedLibrary)
    }
}
