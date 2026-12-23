import CryptoKit
import DenKit
import DenLibraryClient
import Foundation
import Synchronization

// Source resolution stays in one auditable capability boundary. Atlas and trailer projections intentionally reuse
// it instead of exposing add-on URLs to views.
// swiftlint:disable file_length

/// Mobile add-ons use the same route table and Access-aware transport as Apple TV. The first add-on request waits
/// only for the small authenticated routes document, preventing an early Access login page from being cached as a
/// broken manifest while profile/library startup continues independently.
struct PreparedMobileAddonHTTPClient: HTTPClient {
    let inner: any HTTPClient
    let preparation: MobileAddonRoutePreparation

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        await preparation.wait()
        return try await inner.data(for: request)
    }

    func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        await preparation.wait()
        return try await inner.boundedData(for: request, maxBytes: maxBytes)
    }

    func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int {
        await preparation.wait()
        return try await inner.download(request, to: fileURL, maxBytes: maxBytes)
    }
}

/// Starts route discovery only when an add-on request actually needs it, and gives every waiter the same task.
actor MobileAddonRoutePreparation {
    private let operation: @Sendable () async -> Void
    private var task: Task<Void, Never>?

    init(operation: @escaping @Sendable () async -> Void) {
        self.operation = operation
    }

    func wait() async {
        let task: Task<Void, Never>
        if let existing = self.task {
            task = existing
        } else {
            let created = Task { await operation() }
            self.task = created
            task = created
        }
        await task.value
    }
}

/// Exact authority for source capabilities and their plain-address cache warm. This is intentionally separate
/// from `MobileContentContext`: add-on or Kid-policy changes must retire network work without rebuilding the
/// viewer's navigation stack.
struct MobilePlaybackSourceAuthority: Hashable, Sendable, CustomStringConvertible {
    let rawValue: String

    static let unavailable = Self(rawValue: "unavailable")
    static let unscoped = Self(rawValue: "unscoped")

    static func local(navigation: String, addonRevision: Int) -> Self {
        Self(rawValue: "\(navigation):source-addons:\(addonRevision)")
    }

    static func paired(navigation: String, policy: String, policyRevision: Int, addonRevision: Int) -> Self {
        Self(rawValue: "\(navigation):source-policy:\(policyRevision):\(policy):source-addons:\(addonRevision)")
    }

    var description: String { rawValue }
}

struct MobilePlaybackSourceRequest: Sendable, Equatable {
    let identifier: MediaIdentifier
    let title: String
    let season: Int?
    let episode: Int?
    let originalLanguage: String?
    /// Populated only by the paired session's authorization fence. Local playback deliberately leaves this nil.
    private(set) var preferredAudioLanguage: String?
    /// Exact interface locale sent to source-presentation and playback-sessions-v1.
    private(set) var interfaceLocale: String
    /// Opaque binge grouping echoed across neutral episode sessions.
    let hearthContinuityID: String?
    /// Asked past the addon's caches (den-scout `?fresh=1`): "Check for sources again".
    let fresh: Bool
    /// A viewer is waiting on this list, so Hearth may return a useful list before every indexer has answered.
    /// Availability, downloads and background admission deliberately leave this false and wait for full coverage.
    let earlyAnswer: Bool
    let allowCinemaRecordings: Bool
    /// Automatic Play delegates selection to Hearth; a picker tap is explicit.
    let automaticSelection: Bool
    /// Exact profile/library authority that may own an admitted cache warm. It is never sent to an addon.
    let authority: MobilePlaybackSourceAuthority
    /// Where the episode stands against its air date; a confirmed empty before it says when it airs.
    let airWindow: AirWindow

    init(item: MediaItem, episode: EpisodeCoord?, fresh: Bool = false, earlyAnswer: Bool = false,
         allowCinemaRecordings: Bool = false, automaticSelection: Bool = false,
         hearthContinuityID: String? = nil,
         authority: MobilePlaybackSourceAuthority = .unscoped, airWindow: AirWindow = .aired) {
        self.airWindow = airWindow
        self.fresh = fresh
        self.earlyAnswer = earlyAnswer
        self.allowCinemaRecordings = allowCinemaRecordings
        self.automaticSelection = automaticSelection
        self.hearthContinuityID = hearthContinuityID
        self.authority = authority
        identifier = item.identifier
        title = item.title
        season = item.mediaType == .tv ? episode?.season : nil
        self.episode = item.mediaType == .tv ? episode?.episode : nil
        originalLanguage = item.originalLanguage
        preferredAudioLanguage = nil
        interfaceLocale = Locale.current.identifier
    }

    func authorized(preferredAudioLanguage: String?, interfaceLocale: String? = nil) -> Self {
        var authorized = self
        authorized.preferredAudioLanguage = preferredAudioLanguage
        if let interfaceLocale, !interfaceLocale.isEmpty { authorized.interfaceLocale = interfaceLocale }
        return authorized
    }

    var hasExactCoordinates: Bool {
        switch identifier.mediaType {
        case .movie: season == nil && episode == nil
        case .tv: season.map { $0 >= 0 } == true && episode.map { $0 > 0 } == true
        case .person: false
        }
    }
}

/// The only source shape SwiftUI may observe. It contains no URL, headers, manifest address, or token.
struct MobilePlaybackSource: Sendable, Equatable, Identifiable {
    struct Facts: Sendable, Equatable {
        let quality: [String]
        let sizeBytes: Int?
        let packSizeBytes: Int?
        let container: String?
        let videoCodec: String?
        let audioLanguages: [String]
        let subtitleLanguages: [String]
        let measuredFrameRate: Double?
        let readiness: SourceListReadiness
        /// The producer's availability tier (`SourceControl.availabilityTier`); nil when it reported none.
        let availabilityTier: SourceAvailabilityTier?
        /// The release's resolution, kept so the next episode can match the quality being watched.
        let resolution: Resolution

        init(quality: [String] = [], sizeBytes: Int? = nil, packSizeBytes: Int? = nil,
             container: String? = nil,
             videoCodec: String? = nil, audioLanguages: [String] = [], subtitleLanguages: [String] = [],
             measuredFrameRate: Double? = nil, readiness: SourceListReadiness = .unknown,
             availabilityTier: SourceAvailabilityTier? = nil, resolution: Resolution = .unknown) {
            self.availabilityTier = availabilityTier
            self.resolution = resolution
            self.quality = quality
            self.sizeBytes = sizeBytes
            self.packSizeBytes = packSizeBytes
            self.container = container
            self.videoCodec = videoCodec
            self.audioLanguages = audioLanguages
            self.subtitleLanguages = subtitleLanguages
            self.measuredFrameRate = measuredFrameRate
            self.readiness = readiness
        }
    }

    let id: String
    let label: String
    let detail: String?
    let facts: Facts
    /// The source-presentation action advertised for this exact opaque source. Legacy rows leave it nil.
    let primaryAction: SourceAction?
    /// Source-presentation display fields are rendered exactly as supplied, without synthesized fallback detail.
    let usesSourcePresentation: Bool
    /// The release this movie was last played from on this device (`MovieReleaseMemory`). Play resumes on it; the
    /// list keeps its ranked order, as on Apple TV.
    let lastPlayed: Bool

    init(id: String, label: String, detail: String? = nil, facts: Facts = Facts(),
         primaryAction: SourceAction? = nil,
         usesSourcePresentation: Bool = false, lastPlayed: Bool = false) {
        self.id = id
        self.label = label
        self.detail = detail
        self.facts = facts
        self.primaryAction = primaryAction
        self.usesSourcePresentation = usesSourcePresentation
        self.lastPlayed = lastPlayed
    }

    var canPlay: Bool { !usesSourcePresentation || primaryAction == .play }

    /// What the list said about this source, as the Play button reads it (`SourceAvailability.playButton`).
    var availability: SourceAvailability.Readiness {
        SourceAvailability.Readiness(readiness: facts.readiness, actions: primaryAction.map { [$0] } ?? [])
    }
}

struct MobileExternalSubtitle: Sendable, Equatable, Identifiable {
    let id: String
    let language: String
    let detail: String?
    let isPartial: Bool
    let hashMatch: Bool

    init(id: String, language: String, detail: String?, isPartial: Bool = false, hashMatch: Bool = false) {
        self.id = id
        self.language = language
        self.detail = detail
        self.isPartial = isPartial
        self.hashMatch = hashMatch
    }
}

actor MobileSubtitleCapability {
    private let urls: [String: URL]
    private let http: any HTTPClient

    init(subtitles: [AddonSubtitle], http: any HTTPClient) {
        urls = Dictionary(uniqueKeysWithValues: subtitles.enumerated().map { index, subtitle in
            ("external-subtitle-\(index)", subtitle.url)
        })
        self.http = http
    }

    func load(_ id: String) async -> [TextSubtitleCue]? {
        guard let url = urls[id], AddonClient.acceptsAddonURL(url) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("text/vtt, application/x-subrip, text/plain", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await http.boundedData(for: request, maxBytes: 4 * 1_024 * 1_024),
              (200...299).contains(response.statusCode) else { return nil }
        let cues = TextSubtitleParser.parse(data)
        return cues.isEmpty ? nil : cues
    }
}

/// A short-lived handoff to AVPlayer. It is never stored in an observable property.
struct MobilePlaybackPlan: Sendable {
    struct Candidate: Sendable {
        let stream: StreamCandidate
        /// What the source list said (`SourceAvailability.Readiness`); only `ready` counts as ready.
        let readiness: SourceAvailability.Readiness
        var isReady: Bool { readiness == .ready }
        /// Stable release-family identity, kept off every observable source/display shape.
        let bingeGroup: String?
        /// Neutral Hearth locators; nil keeps ordinary direct-HTTP add-ons on unknown readiness.
        let hearthPlaybackSource: HearthPlaybackSource?
        let measurementNeedsPreparation: Bool?
        /// The release's file size, for its bitrate: what a startup delivery measurement is compared with.
        let sizeBytes: Int?
        /// The release identity (`DeadStreamStore.identity`) the device's playback memories are keyed by.
        let identity: String?
        /// The release's file name (`behaviorHints.filename`): what an untagged own subtitle track is read as.
        let filename: String?

        /// `readiness` wins over `isReady`, which says only "known ready" or "known to need preparing".
        init(stream: StreamCandidate, isReady: Bool = true, readiness: SourceAvailability.Readiness? = nil,
             bingeGroup: String? = nil,
             hearthPlaybackSource: HearthPlaybackSource? = nil,
             measurementNeedsPreparation: Bool? = nil,
             sizeBytes: Int? = nil, identity: String? = nil, filename: String? = nil) {
            self.filename = filename
            self.stream = stream
            self.readiness = readiness ?? (isReady ? .ready : .preparable)
            let normalized = bingeGroup?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.bingeGroup = normalized?.isEmpty == false ? normalized : nil
            self.hearthPlaybackSource = hearthPlaybackSource
            self.measurementNeedsPreparation = measurementNeedsPreparation
            self.sizeBytes = sizeBytes
            self.identity = identity
        }
    }

    let choice: MobilePlaybackSource
    let candidate: StreamCandidate
    let candidates: [Candidate]
    let externalSubtitles: [MobileExternalSubtitle]
    let subtitleCapability: MobileSubtitleCapability?
    /// One logical neutral session survives renewal, replacement and track selection across this plan.
    let hearthPlayback: HearthPlaybackSessionController?
    let hearthContinuityID: String?
    /// Namespaced addon video identity and callbacks for non-TMDB addon playback (`content-identity-v1`).
    let addonVideo: AddonVideoIdentity?
    let addonIsLive: Bool
    let onAddonProgress: (@MainActor @Sendable (AddonVideoIdentity, Double, Double) async -> Void)?
    let onAddonReceipt: (@MainActor @Sendable (AddonPlaybackReceipt) async -> Void)?

    init(choice: MobilePlaybackSource, candidate: StreamCandidate,
         externalSubtitles: [MobileExternalSubtitle] = [],
         subtitleCapability: MobileSubtitleCapability? = nil,
         hearthPlayback: HearthPlaybackSessionController? = nil,
         hearthContinuityID: String? = nil,
         addonVideo: AddonVideoIdentity? = nil,
         addonIsLive: Bool = false,
         onAddonProgress: (@MainActor @Sendable (AddonVideoIdentity, Double, Double) async -> Void)? = nil,
         onAddonReceipt: (@MainActor @Sendable (AddonPlaybackReceipt) async -> Void)? = nil) {
        self.init(choice: choice, candidates: [Candidate(stream: candidate)],
                  externalSubtitles: externalSubtitles, subtitleCapability: subtitleCapability,
                  hearthPlayback: hearthPlayback, hearthContinuityID: hearthContinuityID,
                  addonVideo: addonVideo, addonIsLive: addonIsLive,
                  onAddonProgress: onAddonProgress, onAddonReceipt: onAddonReceipt)
    }

    init(choice: MobilePlaybackSource, candidates: [Candidate],
         externalSubtitles: [MobileExternalSubtitle] = [],
         subtitleCapability: MobileSubtitleCapability? = nil,
         hearthPlayback: HearthPlaybackSessionController? = nil,
         hearthContinuityID: String? = nil,
         addonVideo: AddonVideoIdentity? = nil,
         addonIsLive: Bool = false,
         onAddonProgress: (@MainActor @Sendable (AddonVideoIdentity, Double, Double) async -> Void)? = nil,
         onAddonReceipt: (@MainActor @Sendable (AddonPlaybackReceipt) async -> Void)? = nil) {
        precondition(!candidates.isEmpty, "a playback plan requires its selected candidate")
        self.choice = choice
        candidate = candidates[0].stream
        self.candidates = candidates
        self.externalSubtitles = externalSubtitles
        self.subtitleCapability = subtitleCapability
        self.hearthPlayback = hearthPlayback
        self.hearthContinuityID = hearthContinuityID
        self.addonVideo = addonVideo
        self.addonIsLive = addonIsLive
        self.onAddonProgress = onAddonProgress
        self.onAddonReceipt = onAddonReceipt
    }
}

enum MobilePlaybackSourceResolution: Sendable, Equatable {
    case sources([MobilePlaybackSource], caveat: StreamListCaveat = .none)
    case onlyCinemaRecordings
    /// No authoritative negative verdict was possible. The existing list, if any, must remain intact.
    case unknown(String)
    /// The platform or current authority cannot perform this lookup; this is not a claim about the title.
    case unsupported(String)
    case limited(String)
    case unavailable(String)
    case failed(String)
}

enum MobileSourceNotice: Sendable, Equatable {
    case coverage(StreamListCaveat)
    case unknown(String)
    case unsupported(String)
    case limited(String)
    case unavailable(String)
    case failed(String)

    var message: String? {
        switch self {
        case .coverage: nil
        case .unknown(let message), .unsupported(let message), .limited(let message),
             .unavailable(let message), .failed(let message): message
        }
    }
}

enum MobileSourceMessages {
    static let noIMDb = "This title can’t be checked until its IMDb link is available."
    /// The lookup reached den-core's deadline and was stopped; Retry asks again.
    static let deadline = "Your sources didn’t answer in time. Try again."
    /// A lookup past den-core's "taking longer than usual" threshold. Names no cause: nothing has answered yet.
    static let slow = "Still checking your sources. This is taking longer than usual."
}

enum MobilePlaybackPlanResolution: Sendable {
    case plan(MobilePlaybackPlan)
    case unavailable(String)
    case failed(String)
}

protocol MobilePlaybackSourceResolving: Sendable {
    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution
    func prepare(choiceID: String, for request: MobilePlaybackSourceRequest) async -> MobilePlaybackPlanResolution
    /// Foreground continuation selection from the resolver's still-private batch, by `BingePlan`: exact stable
    /// family, then the quality being watched, then ordinary ranked order.
    @MainActor func continuationChoiceID(
        bingeGroup: String?, preferredResolution: Resolution?, for request: MobilePlaybackSourceRequest
    ) -> String?
    /// Cached display choices are reusable only while this resolver still owns their exact authority-bound batch.
    /// Resolvers that consume a batch during preparation must return false after that handoff.
    @MainActor func canPrepareCachedChoices(for request: MobilePlaybackSourceRequest) -> Bool
    /// Whether the title (or the series' episode) has a stream, for the poster fade — a stream list search and
    /// nothing more: no release is prepared and no play link is asked for.
    func availability(_ request: MobilePlaybackSourceRequest) async -> StreamAvailabilityState
}

struct MobileAtlasContent: Sendable, Equatable {
    var featured: [MediaItem] = []
    var shelves: [DiscoveryShelf] = []
    var subgenres: [String] = []
    var moods: [String] = []
}

/// Detail's retained Atlas rows plus the physical continuation consumed while producing More Like This. Keeping
/// them in one value means a cache reopen cannot redraw the cards while forgetting which upstream pages made them.
struct MobileDetailAtlasContent: Sendable, Equatable {
    var shelves: [DiscoveryShelf] = []
    var moreLikeThisCursor: MoreLikeThisPage.Cursor?
    var failures: [MobileDetailLaneFailure] = []
    var wasCancelled = false

    var isAuthoritative: Bool { failures.isEmpty && !wasCancelled }
}

struct MobileDetailLaneFailure: Sendable, Equatable, Identifiable {
    let id: String
    let cause: DenErrorCause
}

private struct MobileDetailBundleOutcome: Sendable {
    var bundle: TMDBDetailBundle?
    var failure: MobileDetailLaneFailure?
    var cancelled = false

    init(bundle: TMDBDetailBundle? = nil, failure: MobileDetailLaneFailure? = nil, cancelled: Bool = false) {
        self.bundle = bundle
        self.failure = failure
        self.cancelled = cancelled
    }
}

private enum MobileDetailValueOutcome<Value: Sendable>: Sendable {
    case value(Value)
    case failed(MobileDetailLaneFailure)
    case cancelled
}

private func mobileDetailValue<Value: Sendable>(
    lane: String, load: @escaping @Sendable () async throws -> Value
) async -> MobileDetailValueOutcome<Value> {
    do {
        return .value(try await load())
    } catch is CancellationError {
        return .cancelled
    } catch {
        return .failed(MobileDetailLaneFailure(
            id: lane, cause: MobileDiscoveryFailure.describing(error).cause
        ))
    }
}

struct MobileDiscoveryFailure: Sendable, Equatable {
    let cause: DenErrorCause

    static let unavailable = MobileDiscoveryFailure(cause: .discoveryUnavailable)

    static func describing(_ error: Error) -> MobileDiscoveryFailure {
        MobileDiscoveryFailure(cause: DenErrorCopy.cause(of: error))
    }

    func localized(locale: Locale) -> String { cause.message(locale: locale) }
}

enum MobileMediaPageOutcome: Sendable, Equatable {
    case data([MediaItem])
    case empty
    case cancelled
    case failed(MobileDiscoveryFailure)

    static func loading(_ operation: @Sendable () async throws -> [MediaItem]) async -> Self {
        do {
            let items = try await operation()
            return items.isEmpty ? .empty : .data(items)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed(MobileDiscoveryFailure(cause: DenErrorCopy.listPageCause(of: error)))
        }
    }
}

enum MobileMoreLikeThisPageOutcome: Sendable, Equatable {
    case value(MoreLikeThisPage.Outcome)
    case cancelled
    case failed(cursor: MoreLikeThisPage.Cursor, MobileDiscoveryFailure)
}

enum MobileAtlasArtwork {
    /// Identity-only Atlas cards must always receive a title before publication. Poster-only repair stays bounded
    /// to the visible strip because it is substantially more expensive and can continue on demand.
    nonisolated static func hydrationIDs(_ cards: [MediaItem], posterRepairLimit: Int = 8) -> [MediaIdentifier] {
        let missingTitles = cards.lazy.filter { $0.title.isEmpty }.map(\.identifier)
        let missingPosters = cards.lazy.filter { $0.posterPath == nil }.prefix(max(0, posterRepairLimit))
            .map(\.identifier)
        return (Array(missingTitles) + Array(missingPosters)).uniqued()
    }

    nonisolated static func merging(
        _ cards: [MediaItem], metadata: [MediaIdentifier: TitleMetadataCacheClient.Metadata]
    ) -> [MediaItem] {
        cards.map { card in
            guard let shared = metadata[card.identifier] else { return card }
            let source: RatingSource? = shared.ratingSource.map { $0 == .tmdb ? .tmdb : .imdb }
            return card.withPosterMetadata(
                rating: shared.rating, votes: shared.voteCount,
                source: source, poster: shared.posterPath
            )
        }
    }

    /// Artwork admission is allowed to be partial; it must never turn a complete Atlas row into the handful of
    /// title details admitted by the current hydration tranche. Keep every corpus card in its original order and
    /// replace only those for which TMDB metadata is already available.
    nonisolated static func merging(_ cards: [MediaItem], hydrated: [MediaItem]) -> [MediaItem] {
        let byID = Dictionary(hydrated.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        return cards.map { card in
            guard let full = byID[card.identifier] else { return card }
            return MediaItem(
                identifier: full.identifier, title: full.title, overview: full.overview,
                posterPath: full.posterPath, backdropPath: full.backdropPath,
                voteAverage: full.voteAverage, releaseDate: full.releaseDate ?? card.releaseDate,
                genreIDs: full.genreIDs.isEmpty ? card.genreIDs : full.genreIDs,
                originalLanguage: full.originalLanguage ?? card.originalLanguage,
                popularity: full.popularity, adult: full.adult, arrivesAt: full.arrivesAt,
                ratingSource: full.ratingSource, voteCount: full.voteCount,
                primaryGenre: card.primaryGenre ?? full.primaryGenre
            )
        }
    }
}

struct MobileServiceAddonRow: Sendable, Identifiable, Equatable {
    let id: String
    let sourceTitle: String
    // swiftlint:disable:next implicit_optional_initialization
    var heading: ShelfHeading? = nil
    let mediaType: MediaType
    let items: [MediaItem]
    let order: Int
    let pageSize: Int
    let canLoadMore: Bool
}

struct MobileAtlasHomeRequest: Sendable {
    let surface: BillboardSurface
    let hydrationScope: String
    let records: [LibraryRecord]
    let services: [ServicePick]
    let hide: RecommendRequest.Hide
    let personal: [HomePersonalRows.Seed]

    var library: [MediaIdentifier] { records.map(\.id).uniqued() }
}

/// Reuses a freshly authorized Atlas runtime and each category's stateful pager. Authorization is still checked
/// by `PairedAddonApprovalStore.perform` before every use; this cache contains no authority of its own.
actor MobileAtlasRuntimeCache {
    typealias Runtime = (AddonClient, AtlasIndex)
    private struct HydrationKey: Hashable { let scope: String; let id: MediaIdentifier }
    private struct Hydrated { let item: MediaItem; let expires: ContinuousClock.Instant? }
    private var runtimeTasks: [String: Task<Runtime?, Never>] = [:]
    private var feeds: [String: AtlasFilterFeed] = [:]
    private var hydrated: [HydrationKey: Hydrated] = [:]
    private var hydrationOrder: [HydrationKey] = []
    private struct HydrationTask { let token: UUID; let task: Task<MediaItem?, Never> }
    private var hydrationTasks: [HydrationKey: HydrationTask] = [:]
    private var hydrationRevision: UInt64 = 0
    private let hydrationLimit: Int
    private let hydrationConcurrency: Int
    private let hydrationDemandLimit: Int
    private let hydrationDemandWindow: Duration
    private var hydrationDemandWindowStarted: ContinuousClock.Instant?
    private var hydrationDemandAdmitted = 0
    /// Retain decoded title values for the exact profile/policy scope. HTTP freshness remains owned by
    /// CachingHTTPClient; an authority/client change invalidates the scope, while an optional lifetime exists only
    /// for deterministic expiry tests. Re-decoding the same fresh HTTP response every two seconds was pure work.
    private let hydrationResultLifetime: Duration?
    private struct DeferredHydration {
        var ids: [MediaIdentifier]
        let load: @Sendable (MediaIdentifier) async -> MediaItem?
    }
    private var deferredHydration: [String: DeferredHydration] = [:]
    private var deferredHydrationTasks: [String: Task<Void, Never>] = [:]
    private var hydrationOwners: [String: UUID] = [:]
    private var activeHydrations = 0
    private struct HydrationWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var hydrationWaiters: [HydrationWaiter] = []

    /// The active profile's policy, carried by every Atlas index this cache builds and read per request, so one
    /// cached index asks under whichever profile is active.
    nonisolated let policy: AtlasPolicyScope?

    init(hydrationLimit: Int = 600, hydrationConcurrency: Int = 4,
         hydrationDemandLimit: Int = 48, hydrationDemandWindow: Duration = .seconds(1),
         hydrationResultLifetime: Duration? = nil, policy: AtlasPolicyScope? = nil) {
        self.policy = policy
        self.hydrationLimit = max(1, hydrationLimit)
        self.hydrationConcurrency = max(1, hydrationConcurrency)
        self.hydrationDemandLimit = max(1, hydrationDemandLimit)
        self.hydrationDemandWindow = hydrationDemandWindow
        self.hydrationResultLifetime = hydrationResultLifetime
    }

    func claimHydration(scope: String, owner: UUID) {
        // A new Home view takes ownership without evicting this profile/policy's session cache. The owner still
        // fences late invalidation; distinct authority scopes cannot read one another and the global LRU is bounded.
        let retiredHomeScopes = hydrationOwners.keys.filter { $0.hasPrefix("home:") && $0 != scope }
        for retired in retiredHomeScopes { invalidateHydration(scope: retired) }
        hydrationOwners[scope] = owner
    }

    @discardableResult
    func invalidateHydration(scope: String, owner: UUID) -> Bool {
        guard hydrationOwners[scope] == owner else { return false }
        hydrationOwners[scope] = nil
        invalidateHydration(scope: scope)
        return true
    }

    func runtime(for key: String, load: @escaping @Sendable () async -> Runtime?) async -> Runtime? {
        if let task = runtimeTasks[key] { return await task.value }
        let task = Task { await load() }
        runtimeTasks[key] = task
        let value = await task.value
        if value == nil { runtimeTasks[key] = nil }
        return value
    }

    func feed(for key: String, make: @escaping @Sendable () -> AtlasFilterFeed) -> AtlasFilterFeed {
        if let feed = feeds[key] { return feed }
        let feed = make()
        feeds[key] = feed
        return feed
    }

    /// Match tvOS's session artwork hydrator: join duplicate work, retain results for the session and admit only
    /// a small tranche at once. An unbounded Home task group turns cached metadata into a disk/decode/UI storm.
    func hydrate(_ ids: [MediaIdentifier], with client: TMDBClient, scope: String = "default",
                 maximumConcurrent: Int = 4) async -> [MediaItem] {
        let clientScope = "\(scope)|client:\(UInt(bitPattern: ObjectIdentifier(client)))"
        return await hydrate(ids, scope: clientScope, maximumConcurrent: maximumConcurrent) { id in
            try? await client.item(id)
        }
    }

    func hydrate(_ ids: [MediaIdentifier], scope: String = "test", maximumConcurrent: Int = 4,
                 load: @escaping @Sendable (MediaIdentifier) async -> MediaItem?) async -> [MediaItem] {
        let demand = admitHydrationDemand(ids.uniqued(), scope: scope)
        let ordered = demand.admitted
        if !demand.deferred.isEmpty {
            deferHydration(demand.deferred, scope: scope, load: load)
        }
        guard !ordered.isEmpty else { return [] }
        let span = Perf.begin("atlas: hydrate tranche")
        let width = min(hydrationConcurrency, max(1, maximumConcurrent))
        // A sliding window: the next lookup starts as soon as one finishes. Fixed tranches of `width` held every
        // fast answer behind the tranche's slowest (one 2.7 s lookup stalled a 48-id Home row on the iPhone).
        let items = await orderedConcurrentMap(ordered, maxConcurrent: width) { [self] id in
            await item(id, scope: scope, load: load)
        }
        Perf.end(span, "\(ordered.count) id(s), max \(width)")
        return items
    }

    private func admitHydrationDemand(_ ids: [MediaIdentifier], scope: String)
        -> (admitted: [MediaIdentifier], deferred: [MediaIdentifier]) {
        let now = ContinuousClock.now
        if let started = hydrationDemandWindowStarted,
           started.duration(to: now) >= hydrationDemandWindow {
            hydrationDemandWindowStarted = now
            hydrationDemandAdmitted = 0
        } else if hydrationDemandWindowStarted == nil {
            hydrationDemandWindowStarted = now
        }
        var available = max(0, hydrationDemandLimit - hydrationDemandAdmitted)
        var newlyAdmitted = 0
        var deferred: [MediaIdentifier] = []
        let admitted = ids.filter { id in
            let key = HydrationKey(scope: scope, id: id)
            if hydrationTasks[key] != nil { return true }
            if let cached = hydrated[key], cached.expires.map({ $0 > now }) ?? true { return true }
            guard available > 0 else {
                deferred.append(id)
                return false
            }
            available -= 1
            newlyAdmitted += 1
            return true
        }
        hydrationDemandAdmitted += newlyAdmitted
        return (admitted, deferred)
    }

    private func deferHydration(
        _ ids: [MediaIdentifier], scope: String,
        load: @escaping @Sendable (MediaIdentifier) async -> MediaItem?
    ) {
        if var pending = deferredHydration[scope] {
            let known = Set(pending.ids)
            pending.ids.append(contentsOf: ids.filter { !known.contains($0) })
            deferredHydration[scope] = pending
        } else {
            deferredHydration[scope] = DeferredHydration(ids: ids, load: load)
        }
        guard deferredHydrationTasks[scope] == nil else { return }
        let delay = hydrationDemandWindow
        deferredHydrationTasks[scope] = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.drainDeferredHydration(scope: scope)
        }
    }

    private func drainDeferredHydration(scope: String) async {
        deferredHydrationTasks[scope] = nil
        guard !Task.isCancelled, let pending = deferredHydration.removeValue(forKey: scope) else { return }
        hydrationDemandWindowStarted = nil
        hydrationDemandAdmitted = 0
        _ = await hydrate(pending.ids, scope: scope, load: pending.load)
    }

    func invalidateHydration(scope: String) {
        let ownerScopes = hydrationOwners.keys.filter { $0 == scope || $0.hasPrefix(scope + "|") }
        for current in ownerScopes { hydrationOwners[current] = nil }
        // Home gives every Atlas lane the same exact profile/policy prefix. Retire not only artwork results but
        // also category pagers and an index still being constructed under the old authority.
        let runtimeKeys = runtimeTasks.keys.filter { $0 == scope || $0.hasPrefix(scope + "|") }
        for key in runtimeKeys { runtimeTasks.removeValue(forKey: key)?.cancel() }
        let feedKeys = feeds.keys.filter { $0 == scope || $0.hasPrefix(scope + "|") }
        for key in feedKeys { feeds[key] = nil }
        let matches: (HydrationKey) -> Bool = { $0.scope == scope || $0.scope.hasPrefix(scope + "|") }
        let keys = hydrated.keys.filter(matches)
        for key in keys { hydrated[key] = nil }
        hydrationOrder.removeAll(where: matches)
        let tasks = hydrationTasks.filter { matches($0.key) }
        for (key, owned) in tasks {
            owned.task.cancel()
            hydrationTasks[key] = nil
        }
        hydrationRevision &+= 1
        let deferredScopes = deferredHydration.keys.filter { $0 == scope || $0.hasPrefix(scope + "|") }
        for current in deferredScopes { deferredHydration[current] = nil }
        let deferredTaskScopes = deferredHydrationTasks.keys.filter { $0 == scope || $0.hasPrefix(scope + "|") }
        for current in deferredTaskScopes { deferredHydrationTasks.removeValue(forKey: current)?.cancel() }
    }

    private func item(_ id: MediaIdentifier, scope: String,
                      load: @escaping @Sendable (MediaIdentifier) async -> MediaItem?) async -> MediaItem? {
        let key = HydrationKey(scope: scope, id: id)
        if let cached = hydrated[key], cached.expires.map({ $0 > ContinuousClock.now }) ?? true {
            return cached.item
        }
        hydrated[key] = nil
        if let owned = hydrationTasks[key] { return await owned.task.value }
        let revision = hydrationRevision
        let token = UUID()
        let task = Task { [self] in await performLoad(id, load: load) }
        hydrationTasks[key] = HydrationTask(token: token, task: task)
        let item = await task.value
        if hydrationTasks[key]?.token == token { hydrationTasks[key] = nil }
        if let item, hydrationRevision == revision {
            let expires = hydrationResultLifetime.map { ContinuousClock.now.advanced(by: $0) }
            hydrated[key] = Hydrated(item: item, expires: expires)
            hydrationOrder.removeAll { $0 == key }
            hydrationOrder.append(key)
            while hydrationOrder.count > hydrationLimit {
                hydrated[hydrationOrder.removeFirst()] = nil
            }
        }
        return item
    }

    private func performLoad(_ id: MediaIdentifier,
                             load: @escaping @Sendable (MediaIdentifier) async -> MediaItem?) async -> MediaItem? {
        guard await acquireHydrationPermit() else { return nil }
        let value = await load(id)
        releaseHydrationPermit()
        return value
    }

    private func acquireHydrationPermit() async -> Bool {
        guard !Task.isCancelled else { return false }
        guard activeHydrations >= hydrationConcurrency else {
            activeHydrations += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    hydrationWaiters.append(HydrationWaiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelHydrationWaiter(id) }
        }
    }

    private func cancelHydrationWaiter(_ id: UUID) {
        guard let index = hydrationWaiters.firstIndex(where: { $0.id == id }) else { return }
        hydrationWaiters.remove(at: index).continuation.resume(returning: false)
    }

    private func releaseHydrationPermit() {
        if hydrationWaiters.isEmpty {
            activeHydrations -= 1
        } else {
            hydrationWaiters.removeFirst().continuation.resume(returning: true)
        }
    }
}

/// Search's fused answer depends on the exact approved add-on set. Keep the small in-session caches warm when
/// revisiting Search, but never replay one authority's Atlas result after approvals or profiles change.
actor MobileSearchCachePool {
    struct Entry: Sendable {
        let hydration = TitleHydrationCache()
        let results = SearchResultsCache()
    }

    private var entries: [String: Entry] = [:]

    func entry(for authority: String) -> Entry {
        if let entry = entries[authority] { return entry }
        let entry = Entry()
        entries[authority] = entry
        return entry
    }
}

extension MobilePlaybackSourceResolving {
    func prepare(choiceID: String, for request: MobilePlaybackSourceRequest) async -> MobilePlaybackPlanResolution {
        .unavailable("That release is no longer available. Choose it again.")
    }

    @MainActor func continuationChoiceID(
        bingeGroup: String?, preferredResolution: Resolution?, for request: MobilePlaybackSourceRequest
    ) -> String? { nil }

    @MainActor func canPrepareCachedChoices(for request: MobilePlaybackSourceRequest) -> Bool { false }

    /// Default: a resolver that can't say why it has nothing never dims a poster.
    func availability(_ request: MobilePlaybackSourceRequest) async -> StreamAvailabilityState { .unknown }
}

struct UnavailableMobilePlaybackSourceResolver: MobilePlaybackSourceResolving {
    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution {
        .unavailable("On-device sources aren’t available for this household yet. You can still play on a linked TV.")
    }
}

/// Capability-confined authority for mobile airing. Approved manifest URLs never leave the bridge; only a
/// monotonic revision and canonical selected base reach `AiringClient`. A membership replacement withdraws the
/// provider before manifest I/O, so an old client can neither serve memory nor publish a late response.
private final class MobileAiringAuthority: Sendable {
    struct Ticket: Sendable { let revision: UInt64 }

    private struct State {
        var revision: UInt64 = 0
        var membership: [String]?
        var externalAuthority = ""
        var provider: AiringProvider?
        var providerConfiguration: String?
    }
    private let state = Mutex(State())

    func begin(_ manifests: [URL]) -> (Ticket, changed: Bool) {
        let membership = manifests.map(\.absoluteString).sorted()
        return state.withLock { value in
            let changed = value.membership != membership
            if changed {
                value.revision &+= 1
                value.membership = membership
                value.provider = nil
                value.providerConfiguration = nil
            }
            return (Ticket(revision: value.revision), changed)
        }
    }

    func publish(_ base: URL, configuration: String, ticket: Ticket) -> (AiringProvider?, changed: Bool) {
        state.withLock { value in
            guard value.revision == ticket.revision else { return (nil, false) }
            let canonical = AiringProvider(baseURL: base)
            let signature = canonical.baseURL.absoluteString + "|" + configuration
            let changed = value.providerConfiguration != nil && value.providerConfiguration != signature
            if changed { value.revision &+= 1 }
            value.providerConfiguration = signature
            value.provider = AiringProvider(baseURL: canonical.baseURL, revision: value.revision)
            return (value.provider, changed)
        }
    }

    func clear(ticket: Ticket) -> Bool {
        state.withLock { value in
            guard value.revision == ticket.revision else { return false }
            let changed = value.provider != nil
            if changed { value.revision &+= 1 }
            value.provider = nil
            value.providerConfiguration = nil
            return changed
        }
    }

    func activate(_ authority: String) -> Bool {
        state.withLock { value in
            guard value.externalAuthority != authority else { return false }
            value.externalAuthority = authority
            value.revision &+= 1
            value.membership = nil
            value.provider = nil
            value.providerConfiguration = nil
            return true
        }
    }

    func current(for base: URL) -> AiringProvider? {
        let canonical = AiringProvider(baseURL: base).baseURL
        return state.withLock { $0.provider?.baseURL == canonical ? $0.provider : nil }
    }
}

// Shared add-on engines behind a mobile-only, capability-safe projection. Playback, trailers, and Atlas all
// cross this authorization boundary so no projection can bypass the fresh capability snapshot.
// swiftlint:disable:next type_body_length
final class MobileAddonCapabilityBridge: Sendable {
    struct ValidatedMaturityEvidence: Sendable, Equatable {
        let evidence: AtlasTitleMaturity
        /// Opaque digest of provider identity + dataset version. It contains no install URL.
        let revision: String
    }

    struct Batch: Sendable {
        let choices: [MobilePlaybackSource]
        /// Preserve the resolver verdict independently of the projected native choices. In particular, an
        /// admitted confirmed empty is authoritative while an undetermined failure is retryable.
        let outcome: ResolveOutcome
        let refreshAdmission: StreamRefreshAdmission
        let cacheWarm: AddonStreamCacheWarm?
        /// Distinguishes an unsupported configuration from an attempted lookup whose answer is unknown.
        let hasStreamAddons: Bool
        let sourcePresentationUpdateRequired: Bool
        fileprivate let candidates: [String: Candidate]
        fileprivate let manifests: Set<String>
        fileprivate let externalSubtitles: [MobileExternalSubtitle]
        fileprivate let subtitleCapability: MobileSubtitleCapability?
        fileprivate let interfaceLocale: String
        fileprivate let hearthContinuityID: String?
    }

    fileprivate struct Candidate: Sendable {
        let stream: StreamCandidate
        let bingeGroup: String?
        let hearthPlaybackSource: HearthPlaybackSource?
        /// The ranked release, so the next episode is chosen by DenKit's `BingePlan` as on Apple TV.
        let ranked: RankedStream
    }

    private let approvals: PairedAddonApprovalStore
    /// Live transport for stream, play and subtitle capabilities.
    private let http: any HTTPClient
    /// This profile session's add-on clients: streams and subtitles over `http`, stable add-on metadata, Atlas
    /// indexes/catalogs and trailers over the Cache-Control-aware transport, and `discoveryPolicy` on the
    /// purposes that carry it.
    private let clients: AddonClientFactory
    private let registry: AddonRegistry
    private let atlasCache: MobileAtlasRuntimeCache
    private let searchCachePool = MobileSearchCachePool()
    private let airingAuthority = MobileAiringAuthority()
    private let airingClients = Mutex<[URL: AiringClient]>([:])
    private let sourceCacheWarm = AddonStreamCacheWarmOwner(scope: "inactive")

    init(
        approvals: PairedAddonApprovalStore, http: any HTTPClient,
        metadataHTTP: (any HTTPClient)? = nil, manifestHTTP: (any HTTPClient)? = nil,
        discoveryPolicy: AtlasPolicyScope? = nil, routes: OriginRoutes = .shared
    ) {
        atlasCache = MobileAtlasRuntimeCache(policy: discoveryPolicy)
        self.approvals = approvals
        self.http = http
        var transports = AddonClientFactory.Transports(metadataHTTP ?? http)
        transports.manifest = manifestHTTP ?? http
        transports.streams = http
        transports.subtitles = http
        let clients = AddonClientFactory(transports, policy: discoveryPolicy)
        self.clients = clients
        registry = AddonRegistry(clients: clients, routes: routes)
    }

    /// Settings uses the same manifest registry as playback, so this bounded read is cached for later capability
    /// discovery instead of adding a second client, launch warm-up, or background poll.
    func localManifestHealth(
        _ manifestURL: URL, refresh: Bool = false
    ) async -> MobileLocalAddonStore.ManifestHealth {
        let answer = refresh ? await registry.refresh(manifestURL) : await registry.health(for: manifestURL)
        return switch answer {
        case .ok: .ready
        case .failed(.retiredDenAddon): .retired
        case .failed(.invalidManifest), .failed(.responseTooLarge), .failed(.decoding),
             .failed(.insecureScheme):
            .invalid
        case .failed(.http(let status)) where status == 404 || status == 410:
            .invalid
        case .failed(.http), .failed(.transport), .failed(.timedOut): .unavailable
        }
    }

    func trailer(_ id: MediaIdentifier, tmdbKey: String?, idSource: any ExternalIDSource) async
        -> TrailerAnswer? {
        let value: TrailerAnswer?? = await approvals.perform { [clients, registry] manifests in
            await Self.trailer(id, tmdbKey: tmdbKey, idSource: idSource,
                               manifests: manifests, clients: clients, registry: registry)
        }
        return value.flatMap { $0 }
    }

    func trailer(_ id: MediaIdentifier, tmdbKey: String?, idSource: any ExternalIDSource,
                 authorizedManifests: [URL]) async -> TrailerAnswer {
        await Self.trailer(id, tmdbKey: tmdbKey, idSource: idSource,
                           manifests: authorizedManifests, clients: clients, registry: registry)
    }

    // swiftlint:disable:next function_parameter_count
    private static func trailer(_ id: MediaIdentifier, tmdbKey: String?, idSource: any ExternalIDSource,
                                manifests: [URL], clients: AddonClientFactory, registry: AddonRegistry) async
        -> TrailerAnswer {
        let meta = await registry.trailerBaseURLs(manifests)
        let addons = meta.map { clients.trailers(base: $0) }
        return await TrailerResolver(addons: addons, idResolver: IDResolver(source: idSource))
            .answer(id, tmdbTrailerKey: tmdbKey)
    }

    func atlasHome(_ request: MobileAtlasHomeRequest, client: TMDBClient) async -> MobileAtlasContent? {
        let value: MobileAtlasContent?? = await approvals.perform { [clients, registry, atlasCache] manifests in
            await Self.atlasHome(
                request, client: client, manifests: manifests, clients: clients, registry: registry,
                cache: atlasCache
            )
        }
        return value.flatMap { $0 }
    }

    /// den-atlas's episode release dates for `refs` (`AiringClient`), asked of the approved dataset add-on. nil while
    /// the approval snapshot is not fresh.
    func airing(_ refs: [AiringRef]) async -> [TMDBID: SeriesAiring]? {
        await approvals.perform { [self] manifests in await airing(refs, authorizedManifests: manifests) }
    }

    func airing(_ refs: [AiringRef], authorizedManifests manifests: [URL]) async -> [TMDBID: SeriesAiring] {
        let selection = airingAuthority.begin(manifests)
        if selection.changed { await retireAiringProviders() }
        for manifestURL in manifests {
            guard let manifest = await registry.manifest(for: manifestURL), manifest.provides("dataset") else { continue }
            let base = manifestURL.deletingLastPathComponent()
            let published = airingAuthority.publish(
                base, configuration: "\(manifest.id)|\(manifest.version)", ticket: selection.0
            )
            guard published.0 != nil else { return [:] }
            if published.changed { await retireAiringProviders() }
            // One client per add-on, so its in-memory answers outlive a single lookup.
            let client = airingClients.withLock { byBase in
                if let known = byBase[base] { return known }
                let authority = airingAuthority
                let made = AiringClient(clients: clients, provider: { authority.current(for: base) })
                byBase[base] = made
                return made
            }
            await client.providerDidChange()
            return await client.airing(for: refs)
        }
        if airingAuthority.clear(ticket: selection.0) { await retireAiringProviders() }
        return [:]
    }

    private func retireAiringProviders() async {
        let clients = airingClients.withLock { Array($0.values) }
        for client in clients { await client.providerDidChange() }
    }

    func claimHomeHydration(scope: String, owner: UUID) async {
        await atlasCache.claimHydration(scope: scope, owner: owner)
    }

    func invalidateHomeHydration(scope: String, owner: UUID) async {
        await atlasCache.invalidateHydration(scope: scope, owner: owner)
    }

    func atlasHome(_ request: MobileAtlasHomeRequest, client: TMDBClient, authorizedManifests: [URL]) async
        -> MobileAtlasContent {
        await Self.atlasHome(
            request, client: client, manifests: authorizedManifests, clients: clients, registry: registry,
            cache: atlasCache
        )
    }

    func atlasDetail(_ id: MediaIdentifier, client: TMDBClient) async -> MobileDetailAtlasContent? {
        let value: MobileDetailAtlasContent?? = await approvals.perform { [clients, registry, atlasCache] manifests in
            await Self.atlasDetail(
                id, client: client, manifests: manifests, clients: clients, registry: registry,
                cache: atlasCache
            )
        }
        return value.flatMap { $0 }
    }

    func search(_ query: String, scope: TitleSearchScope, client: TMDBClient) async -> [SearchItem]? {
        let value: [SearchItem]?? = await approvals.perform { [clients, registry, atlasCache] manifests in
            await Self.search(query, scope: scope, client: client, manifests: manifests,
                              clients: clients, registry: registry, cache: atlasCache)
        }
        return value.flatMap { $0 }
    }

    /// One Atlas-aware progressive engine for the complete Search lifetime. Mobile previously painted a
    /// TMDB-only stream and then replaced it with a separately-ranked Atlas answer; the second answer could carry
    /// identity-only cards and visibly remove posters. Sharing this engine with every snapshot makes Atlas one of
    /// the lanes whose cards hydrate in place, exactly as on tvOS.
    func searchEngine(client: TMDBClient) async -> TitleSearchEngine? {
        let pool = searchCachePool
        let value: TitleSearchEngine?? = await approvals.perform { [clients, registry, atlasCache, pool] manifests in
            await Self.searchEngine(
                client: client, manifests: manifests, clients: clients, registry: registry, cache: atlasCache,
                searchCachePool: pool
            )
        }
        return value.flatMap { $0 }
    }

    func searchEngine(client: TMDBClient, authorizedManifests: [URL]) async -> TitleSearchEngine? {
        await Self.searchEngine(
            client: client, manifests: authorizedManifests, clients: clients, registry: registry,
            cache: atlasCache, searchCachePool: searchCachePool
        )
    }

    func search(_ query: String, scope: TitleSearchScope, client: TMDBClient,
                authorizedManifests: [URL]) async -> [SearchItem]? {
        await Self.search(query, scope: scope, client: client, manifests: authorizedManifests,
                          clients: clients, registry: registry, cache: atlasCache)
    }

    /// The approved Atlas index that pages Search's facet browse; nil when no dataset addon is approved.
    func searchFacetAtlas(client: TMDBClient) async -> AtlasIndex? {
        let value: AtlasIndex?? = await approvals.perform { [clients, registry, atlasCache] manifests in
            await Self.searchFacetAtlas(client: client, manifests: manifests, clients: clients,
                                        registry: registry, cache: atlasCache)
        }
        return value.flatMap { $0 }
    }

    func searchFacetAtlas(client: TMDBClient, authorizedManifests: [URL]) async -> AtlasIndex? {
        await Self.searchFacetAtlas(client: client, manifests: authorizedManifests, clients: clients,
                                    registry: registry, cache: atlasCache)
    }

    func atlasDetail(_ id: MediaIdentifier, client: TMDBClient, authorizedManifests: [URL]) async
        -> MobileDetailAtlasContent {
        await Self.atlasDetail(
            id, client: client, manifests: authorizedManifests, clients: clients, registry: registry,
            cache: atlasCache
        )
    }

    func atlasMoreLikeThisPage(
        _ id: MediaIdentifier, cursor: MoreLikeThisPage.Cursor, requestBudget: Int,
        client: TMDBClient
    ) async -> MobileMoreLikeThisPageOutcome {
        let value: MoreLikeThisPage.Outcome?? = await approvals.perform { [clients, registry, atlasCache] manifests in
            await Self.atlasMoreLikeThisPage(
                id, cursor: cursor, requestBudget: requestBudget, client: client,
                manifests: manifests, clients: clients, registry: registry, cache: atlasCache
            )
        }
        guard let approved = value else { return .cancelled }
        guard let outcome = approved else { return .failed(cursor: cursor, .unavailable) }
        if case .retry(let retryCursor) = outcome {
            return .failed(cursor: retryCursor, .unavailable)
        }
        return .value(outcome)
    }

    func atlasMoreLikeThisPage(
        _ id: MediaIdentifier, cursor: MoreLikeThisPage.Cursor, requestBudget: Int,
        client: TMDBClient, authorizedManifests: [URL]
    ) async -> MobileMoreLikeThisPageOutcome {
        let outcome = await Self.atlasMoreLikeThisPage(
            id, cursor: cursor, requestBudget: requestBudget, client: client,
            manifests: authorizedManifests, clients: clients, registry: registry, cache: atlasCache
        )
        guard let outcome else { return .failed(cursor: cursor, .unavailable) }
        if case .retry(let retryCursor) = outcome {
            return .failed(cursor: retryCursor, .unavailable)
        }
        return .value(outcome)
    }

    func atlasDetailPage(_ id: MediaIdentifier, rowID: String, page: Int, client: TMDBClient) async
        -> MobileMediaPageOutcome {
        let value: MobileMediaPageOutcome? = await approvals.perform { [clients, registry, atlasCache] manifests in
            await Self.atlasDetailPage(
                id, rowID: rowID, page: page, client: client, manifests: manifests,
                clients: clients, registry: registry, cache: atlasCache
            )
        }
        return value ?? .cancelled
    }

    func atlasDetailPage(_ id: MediaIdentifier, rowID: String, page: Int, client: TMDBClient,
                         authorizedManifests: [URL]) async -> MobileMediaPageOutcome {
        await Self.atlasDetailPage(
            id, rowID: rowID, page: page, client: client, manifests: authorizedManifests,
            clients: clients, registry: registry, cache: atlasCache
        )
    }

    func discoveryCategory(_ category: DiscoveryCategory, page: Int, client: TMDBClient,
                           hydrationScope: String? = nil) async
        -> MobileMediaPageOutcome {
        let value: MobileMediaPageOutcome? = await approvals.perform { [clients, registry, atlasCache] manifests in
            await Self.discoveryCategory(category, page: page, client: client, manifests: manifests,
                                         clients: clients, registry: registry, cache: atlasCache,
                                         hydrationScope: hydrationScope)
        }
        return value ?? .cancelled
    }

    func discoveryCategory(_ category: DiscoveryCategory, page: Int, client: TMDBClient,
                           authorizedManifests: [URL], hydrationScope: String? = nil) async -> MobileMediaPageOutcome {
        await Self.discoveryCategory(category, page: page, client: client, manifests: authorizedManifests,
                                     clients: clients, registry: registry, cache: atlasCache,
                                     hydrationScope: hydrationScope)
    }

    func serviceRows(serviceID: Int, mediaTypes: Set<MediaType>, country: String) async
        -> [MobileServiceAddonRow]? {
        let value: [MobileServiceAddonRow]?? = await approvals.perform { [clients, registry] manifests in
            await Self.serviceRows(
                serviceID: serviceID, mediaTypes: mediaTypes, country: country,
                manifests: manifests, clients: clients, registry: registry
            )
        }
        return value.flatMap { $0 }
    }

    func serviceRows(serviceID: Int, mediaTypes: Set<MediaType>, country: String,
                     authorizedManifests: [URL]) async -> [MobileServiceAddonRow] {
        await Self.serviceRows(
            serviceID: serviceID, mediaTypes: mediaTypes, country: country,
            manifests: authorizedManifests, clients: clients, registry: registry
        )
    }

    func serviceRowPage(rowID: String, page: Int, pageSize: Int, country: String) async
        -> [MediaItem]? {
        let value: [MediaItem]?? = await approvals.perform { [clients, registry] manifests in
            await Self.serviceRowPage(
                rowID: rowID, page: page, pageSize: pageSize, country: country,
                manifests: manifests, clients: clients, registry: registry
            )
        }
        return value.flatMap { $0 }
    }

    func serviceRowPage(rowID: String, page: Int, pageSize: Int, country: String,
                        authorizedManifests: [URL]) async -> [MediaItem] {
        await Self.serviceRowPage(
            rowID: rowID, page: page, pageSize: pageSize, country: country,
            manifests: authorizedManifests, clients: clients, registry: registry
        )
    }

    private static func serviceRows(
        serviceID: Int, mediaTypes: Set<MediaType>, country: String,
        manifests: [URL], clients: AddonClientFactory, registry: AddonRegistry
    ) async -> [MobileServiceAddonRow] {
        await withTaskGroup(of: [MobileServiceAddonRow].self) { group in
            for (addonIndex, manifestURL) in manifests.enumerated() {
                group.addTask {
                    guard let manifest = await registry.manifest(for: manifestURL),
                          manifest.provides("catalog") else { return [] }
                    let client = clients.unfilteredCatalog(manifestURL)
                    let matching = manifest.catalogs.enumerated().filter { _, catalog in
                        mediaTypes.contains(catalog.type) && catalog.covers(serviceID) && catalog.isBrowsable
                    }
                    return await withTaskGroup(of: MobileServiceAddonRow?.self) { catalogs in
                        for (catalogIndex, catalog) in matching {
                            catalogs.addTask {
                                let requestedCountry = catalog.supportsCountry ? country : nil
                                let raw: [AddonCatalogItem]
                                do {
                                    raw = try await client.catalog(
                                        type: catalog.type, id: catalog.catalogID, country: requestedCountry
                                    )
                                } catch {
                                    // A down add-on contributes no row; this line is the only place that shows.
                                    // A request the screen cancelled on leaving is not a failure.
                                    if !Task.isCancelled {
                                        DenLog.shared.error(
                                            .addon, "catalog \(catalog.id) from \(manifest.id) failed: \(error)"
                                        )
                                    }
                                    return nil
                                }
                                let items = raw.compactMap { $0.toMediaItem() }
                                guard !items.isEmpty else { return nil }
                                return MobileServiceAddonRow(
                                    id: "\(manifest.id):\(catalog.id)", sourceTitle: catalog.name,
                                    heading: catalog.heading,
                                    mediaType: catalog.type, items: items,
                                    order: addonIndex * 100 + catalogIndex,
                                    pageSize: raw.count, canLoadMore: catalog.supportsSkip
                                )
                            }
                        }
                        var rows: [MobileServiceAddonRow] = []
                        for await row in catalogs { if let row { rows.append(row) } }
                        return rows
                    }
                }
            }
            var rows: [MobileServiceAddonRow] = []
            for await answer in group { rows.append(contentsOf: answer) }
            return rows.sorted { $0.order < $1.order }
        }
    }

    private static func serviceRowPage(
        rowID: String, page: Int, pageSize: Int, country: String,
        manifests: [URL], clients: AddonClientFactory, registry: AddonRegistry
    ) async -> [MediaItem] {
        guard page > 1, pageSize > 0 else { return [] }
        for manifestURL in manifests {
            guard let manifest = await registry.manifest(for: manifestURL), manifest.provides("catalog"),
                  let catalog = manifest.catalogs.first(where: {
                      "\(manifest.id):\($0.id)" == rowID && $0.supportsSkip && $0.isBrowsable
                  }) else { continue }
            let client = clients.unfilteredCatalog(manifestURL)
            let requestedCountry = catalog.supportsCountry ? country : nil
            do {
                let raw = try await client.catalog(
                    type: catalog.type, id: catalog.catalogID, country: requestedCountry,
                    skip: pageSize * (page - 1)
                )
                return raw.compactMap { $0.toMediaItem() }
            } catch {
                if !Task.isCancelled {
                    DenLog.shared.error(
                        .addon, "catalog \(catalog.id) page \(page) from \(manifest.id) failed: \(error)"
                    )
                }
                return []
            }
        }
        return []
    }

    // Home's concurrent Atlas fan-out and deterministic row assembly mirror Apple TV's two-wave composition.
    // swiftlint:disable:next function_body_length
    private static func atlasHome(_ request: MobileAtlasHomeRequest, client: TMDBClient, manifests: [URL],
                                  clients: AddonClientFactory, registry: AddonRegistry,
                                  cache: MobileAtlasRuntimeCache) async -> MobileAtlasContent {
        // No approved atlas still gets the personal rows, from TMDB, as on the TV (`HomePersonalRows`); only the
        // billboard and the taxonomy need atlas.
        let runtime = await atlas(
            manifests: manifests, client: client, clients: clients, registry: registry, cache: cache,
            hydrationScope: request.hydrationScope
        )
        let addon = runtime?.0, atlas = runtime?.1
        let hydrationScope = request.hydrationScope + "|addons:"
            + manifests.map(\.absoluteString).sorted().joined(separator: "|")
        // Fan out all independent Home Atlas/TMDB branches concurrently instead of chaining them serially.
        let reco = RecoPipeline([TMDBRecoProvider(source: client)])
        let library = Set(request.library)
        async let featuredTask: [MediaItem] = {
            var featuredIDs: [MediaIdentifier] = []
            if let addon {
                do { featuredIDs = try await addon.billboard(request.surface, fresh: true).slides } catch {
                    DenLog.shared.warning(.addon, "mobile Atlas billboard failed: \(error)")
                }
            }
            let sharedFeatured = await cache.hydrate(featuredIDs, with: client, scope: hydrationScope)
            guard !request.records.isEmpty, !sharedFeatured.isEmpty, let addon else { return sharedFeatured }
            let body = RecommendRequest(
                surface: request.surface, now: Date(), fresh: true, services: request.services,
                records: request.records, hide: request.hide,
                lists: await BillboardCandidates.offered(surface: request.surface, from: .init(client: client))
            )
            if let ranked = try? await addon.recommend(body), !ranked.slides.isEmpty {
                return await cache.hydrate(ranked.slides, with: client, scope: hydrationScope)
            }
            return sharedFeatured
        }()
        async let pickedTask = HomePersonalRows.youMightAlsoLike(
            library: request.library, atlas: atlas,
            hydrate: { await cache.hydrate($0, with: client, scope: hydrationScope) }, fallback: reco)
        async let taxonomyTask = atlas?.taxonomy() ?? (subgenres: [], moods: [])
        async let seedRowsTask = HomePersonalRows.seedRows(
            request.personal, library: library, atlas: atlas, fallback: reco
        )
        async let personShelfTask: DiscoveryShelf? = {
            guard let seed = request.personal.first(where: { $0.reason == .watched }),
                  let detail = try? await client.fullDetail(seed.id) else { return nil }
            let person = detail.credits.director.map { ($0.id, "more_from", $0.name) }
                ?? detail.credits.topCast().first.map { ($0.id, "starring", $0.name) }
            guard let person, let entries = try? await client.filmography(person.0) else { return nil }
            let items = entries.map(\.item).filter { !library.contains($0.identifier) }
                .uniqued(by: \.identifier)
            guard !items.isEmpty else { return nil }
            return DiscoveryShelf(id: "atlas-home-person-\(person.0.rawValue)",
                                  heading: .person(person.1, name: person.2, watchedTitle: seed.title), items: items)
        }()
        let featured = await featuredTask
        let picked = await pickedTask
        var personal = await seedRowsTask
        if let personShelf = await personShelfTask { personal.append(personShelf) }
        let labels = await taxonomyTask
        DenLog.shared.info(.addon, "mobile Atlas Home published \(picked.count) picked title(s), " +
                           "\(personal.count) seed row(s), \(labels.subgenres.count) subgenres")
        let watchedRows = personal.filter { $0.id.hasPrefix("byw-") }
        let watchlistRows = personal.filter { $0.id.hasPrefix("wl-") }
        let peopleRows = personal.filter { $0.id.hasPrefix("atlas-home-person-") }
        let watchedIDs = Set(watchedRows.flatMap { $0.items.map(\.identifier) })
        let pickedItems = picked.filter { !watchedIDs.contains($0.identifier) }
        let pickedRow = pickedItems.isEmpty ? [] : [DiscoveryShelf(
            id: "atlas-for-you", heading: .fixed("shelf.you_might_also_like", "You Might Also Like"),
            items: pickedItems
        )]
        return MobileAtlasContent(
            featured: featured,
            shelves: watchedRows + pickedRow + watchlistRows + peopleRows,
            subgenres: labels.subgenres,
            moods: labels.moods
        )
    }

    // The row fan-out is intentionally visible in one coordinator so ordering matches Apple TV.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private static func atlasDetail(_ id: MediaIdentifier, client: TMDBClient, manifests: [URL],
                                    clients: AddonClientFactory, registry: AddonRegistry,
                                    cache: MobileAtlasRuntimeCache) async -> MobileDetailAtlasContent {
        guard let (_, atlas) = await atlas(
            manifests: manifests, client: client, clients: clients, registry: registry, cache: cache
        )
        else {
            if Task.isCancelled { return MobileDetailAtlasContent(wasCancelled: true) }
            // The successful hot path already proved a usable dataset. Only inspect manifests after that probe
            // fails, where the distinction between genuinely unconfigured and configured-but-unavailable affects
            // whether Detail stays quiet or offers Retry. This avoids an extra serial registry pass before fan-out.
            var datasetConfigured = false
            for manifestURL in manifests {
                guard let manifest = await registry.manifest(for: manifestURL) else { continue }
                if manifest.provides("dataset") {
                    datasetConfigured = true
                    break
                }
            }
            // No configured dataset add-on is an honest unsupported state. A configured/probed dataset that could
            // not become usable is a retryable lane failure and must not become a 60-second empty success.
            guard datasetConfigured else { return MobileDetailAtlasContent() }
            return MobileDetailAtlasContent(failures: [MobileDetailLaneFailure(
                id: "atlas", cause: MobileDiscoveryFailure.unavailable.cause
            )])
        }
        async let bundleResult: MobileDetailBundleOutcome = {
            do { return MobileDetailBundleOutcome(bundle: try await client.fullDetail(id))
            } catch is CancellationError {
                return MobileDetailBundleOutcome(cancelled: true)
            } catch {
                return MobileDetailBundleOutcome(failure: MobileDetailLaneFailure(
                    id: "title-relationships", cause: MobileDiscoveryFailure.describing(error).cause
                ))
            }
        }()
        async let franchise = mobileDetailValue(lane: "atlas-franchise") {
            try await atlas.franchiseThrowing(for: id)
        }
        async let versions = mobileDetailValue(lane: "atlas-versions") {
            try await atlas.versionsThrowing(for: id)
        }
        async let studios = mobileDetailValue(lane: "atlas-studios") {
            try await atlas.studiosThrowing(for: id)
        }
        async let similar = MoreLikeThisPage.advance(
            neighbours: { try await atlas.similar(to: id, skip: $0, limit: $1) },
            recommendations: { try await client.recommendations(id, page: $0).items })
        async let suggestions = MobileMediaPageOutcome.loading {
            try await atlas.suggestions(for: id, limit: TitleRelatedRows.pageSize).titles
        }
        var rows: [DiscoveryShelf] = []
        var failures: [MobileDetailLaneFailure] = []
        var wasCancelled = false
        var franchiseIDs = Set<MediaIdentifier>()
        let bundleOutcome = await bundleResult
        let bundle = bundleOutcome.bundle
        wasCancelled = bundleOutcome.cancelled
        if let bundleFailure = bundleOutcome.failure { failures.append(bundleFailure) }
        let atlasFranchise: AtlasFranchise?
        switch await franchise {
        case .value(let value): atlasFranchise = value
        case .failed(let failure):
            atlasFranchise = nil
            failures.append(failure)
        case .cancelled:
            atlasFranchise = nil
            wasCancelled = true
        }
        if let members = atlasFranchise?.members.filter({ $0.identifier != id }), !members.isEmpty {
            franchiseIDs.formUnion(members.map(\.identifier))
            let heading = atlasFranchise.map { ShelfHeading.verbatim($0.name) }
                ?? .fixed("shelf.more_in_this_world", "More in This World")
            rows.append(DiscoveryShelf(id: "atlas-franchise", heading: heading, items: members))
        } else if let collectionID = bundle?.detail.collectionID {
            do {
                let collection = try await client.collection(collectionID)
                let items = collection.items.filter { $0.identifier != id }
                if !items.isEmpty {
                    franchiseIDs.formUnion(items.map(\.identifier))
                    rows.append(DiscoveryShelf(
                        id: "tmdb-collection", heading: .verbatim(collection.name), items: items
                    ))
                }
            } catch is CancellationError {
                // A superseded title/profile stays silent and cannot publish through the caller's fence.
                wasCancelled = true
            } catch {
                failures.append(MobileDetailLaneFailure(
                    id: "tmdb-collection", cause: MobileDiscoveryFailure.describing(error).cause
                ))
            }
        }
        let atlasVersions: [AtlasVersion]
        switch await versions {
        case .value(let value): atlasVersions = value
        case .failed(let failure):
            atlasVersions = []
            failures.append(failure)
        case .cancelled:
            atlasVersions = []
            wasCancelled = true
        }
        let keptVersions = atlasVersions.filter {
            $0.item.identifier != id && !franchiseIDs.contains($0.item.identifier)
        }
        let versionItems = keptVersions.map(\.item)
        if !versionItems.isEmpty {
            let notes = Dictionary(keptVersions.compactMap { version in
                version.note.map { (version.item.identifier, $0) }
            }) { first, _ in first }
            rows.append(DiscoveryShelf(id: "atlas-versions",
                                       heading: .fixed("shelf.other_versions", "Other Versions"),
                                       items: versionItems, versionNotes: notes))
        }
        let similarOutcome = await similar
        let similarPage = similarOutcome.page
        let moreLikeThisCursor: MoreLikeThisPage.Cursor? = switch similarOutcome {
        case .page(let page): page.next
        case .retry(let cursor): cursor
        case .budgetExhausted(let cursor): cursor
        }
        let neighbours = similarPage?.items ?? []
        if case .retry = similarOutcome {
            failures.append(MobileDetailLaneFailure(
                id: "more-like-this", cause: MobileDiscoveryFailure.unavailable.cause
            ))
        }
        // Keep an empty row whenever a continuation/retry exists. The UI pager owns client-side admission and must
        // still be instantiated when franchise or profile policy removes every card from this physical page.
        if !neighbours.isEmpty || moreLikeThisCursor != nil {
            rows.append(DiscoveryShelf(id: "atlas-similar",
                                       heading: .fixed("shelf.more_like_this", "More Like This"),
                                       items: neighbours))
        }
        let blockedFanPicks = TitleRelatedRows.fanPicksBlocked(
            title: id, franchise: franchiseIDs, versions: versionItems,
            moreLikeThisShown: Set(neighbours.map(\.identifier)))
        let suggestionsOutcome = await suggestions
        let suggestionItems: [MediaItem]
        switch suggestionsOutcome {
        case .data(let items): suggestionItems = items
        case .empty: suggestionItems = []
        case .cancelled:
            suggestionItems = []
            wasCancelled = true
        case .failed(let failure):
            suggestionItems = []
            failures.append(MobileDetailLaneFailure(id: "fan-picks", cause: failure.cause))
        }
        let fanPicks = suggestionItems.filter {
            $0.identifier != id && !blockedFanPicks.contains($0.identifier)
        }.uniqued(by: \.identifier)
        if !fanPicks.isEmpty {
            rows.append(DiscoveryShelf(id: "atlas-fan-picks",
                                       heading: .fixed("shelf.you_might_also_like", "You Might Also Like"),
                                       items: fanPicks))
        }
        let atlasStudios: [AtlasStudio]
        switch await studios {
        case .value(let value): atlasStudios = value
        case .failed(let failure):
            atlasStudios = []
            failures.append(failure)
        case .cancelled:
            atlasStudios = []
            wasCancelled = true
        }
        if let studio = atlasStudios.first {
            let feed = AtlasFilterFeed(allTypes: [AtlasFilterItem("studio", studio.id)], atlas: atlas)
            do {
                let items = try await feed.page(1)
                if !items.isEmpty {
                    rows.append(DiscoveryShelf(id: "atlas-studio:\(studio.id)",
                                               heading: .person("more_from", name: studio.name),
                                               items: items.filter {
                                                   $0.identifier != id && !franchiseIDs.contains($0.identifier)
                                               }))
                }
            } catch is CancellationError {
                // A superseded title/profile stays silent and is rejected by the caller's publication fence.
                wasCancelled = true
            } catch {
                failures.append(MobileDetailLaneFailure(
                    id: "atlas-studio:\(studio.id)", cause: MobileDiscoveryFailure.describing(error).cause
                ))
            }
        }
        if let detail = bundle {
            let people = TitleRelatedRows.personRows(credits: detail.credits, creators: detail.detail.creators)
            await withTaskGroup(of: (Int, DiscoveryShelf?, MobileDetailLaneFailure?, Bool).self) { group in
                for (offset, person) in people.enumerated() {
                    group.addTask {
                        do {
                            let entries = try await client.filmography(person.personID)
                            let items = entries.map(\.item).filter { $0.identifier != id }.uniqued(by: \.identifier)
                            return (offset, items.isEmpty ? nil : DiscoveryShelf(
                                id: person.rowID, heading: person.heading, items: items), nil, false)
                        } catch is CancellationError {
                            return (offset, nil, nil, true)
                        } catch {
                            return (offset, nil, MobileDetailLaneFailure(
                                id: person.rowID,
                                cause: MobileDiscoveryFailure.describing(error).cause
                            ), false)
                        }
                    }
                }
                var peopleRows: [(Int, DiscoveryShelf)] = []
                for await (offset, row, failure, cancelled) in group {
                    if let row { peopleRows.append((offset, row)) }
                    if let failure { failures.append(failure) }
                    if cancelled { wasCancelled = true }
                }
                rows += peopleRows.sorted { $0.0 < $1.0 }.map(\.1)
            }
        }
        DenLog.shared.info(.addon, "mobile Atlas Detail published \(rows.count) row(s)")
        return MobileDetailAtlasContent(
            shelves: rows, moreLikeThisCursor: moreLikeThisCursor,
            failures: failures.uniqued(by: \.id), wasCancelled: wasCancelled || Task.isCancelled
        )
    }

    // swiftlint:disable:next function_parameter_count
    private static func atlasMoreLikeThisPage(
        _ id: MediaIdentifier, cursor: MoreLikeThisPage.Cursor, requestBudget: Int,
        client: TMDBClient, manifests: [URL], clients: AddonClientFactory, registry: AddonRegistry,
        cache: MobileAtlasRuntimeCache
    ) async -> MoreLikeThisPage.Outcome? {
        let recommendations: MoreLikeThisPage.Recommendations = {
            try await client.recommendations(id, page: $0).items
        }
        switch cursor {
        case .recommendations:
            return await MoreLikeThisPage.advance(
                from: cursor, requestBudget: requestBudget,
                neighbours: nil, recommendations: recommendations
            )
        case .atlas:
            let authority = manifests.map(\.absoluteString).sorted().joined(separator: "|")
            guard let atlas = await cache.runtime(for: authority, load: {
                await atlas(
                    manifests: manifests, client: client, clients: clients, registry: registry, cache: cache
                )
            })?.1 else { return nil }
            return await MoreLikeThisPage.advance(
                from: cursor, requestBudget: requestBudget,
                neighbours: { try await atlas.similar(to: id, skip: $0, limit: $1) },
                recommendations: recommendations
            )
        }
    }

    // swiftlint:disable:next function_parameter_count
    private static func atlasDetailPage(
        _ id: MediaIdentifier, rowID: String, page: Int, client: TMDBClient,
        manifests: [URL], clients: AddonClientFactory, registry: AddonRegistry, cache: MobileAtlasRuntimeCache
    ) async -> MobileMediaPageOutcome {
        guard page > 1 else { return .empty }
        let recommendations: MoreLikeThisPage.Recommendations = { try await client.recommendations(id, page: $0).items }
        // No atlas: the row is TMDB's recommendations, paged on.
        if rowID == "tmdb-more-like-this" {
            return await MobileMediaPageOutcome.loading { try await recommendations(page) }
        }
        let authority = manifests.map(\.absoluteString).sorted().joined(separator: "|")
        guard let atlas = await cache.runtime(for: authority, load: {
            await atlas(manifests: manifests, client: client, clients: clients, registry: registry, cache: cache)
        })?.1 else { return .failed(.unavailable) }
        let skip = (page - 1) * AtlasFilter.pageSize
        if rowID == "atlas-similar" {
            let outcome = await MoreLikeThisPage.advance(
                from: .atlas(skip: skip), requestBudget: 1,
                neighbours: { try await atlas.similar(to: id, skip: $0, limit: $1) },
                recommendations: recommendations
            )
            switch outcome {
            case .page(let loaded): return loaded.items.isEmpty ? .empty : .data(loaded.items)
            case .retry: return .failed(.unavailable)
            case .budgetExhausted: return .empty
            }
        }
        if rowID == "atlas-fan-picks" {
            return await MobileMediaPageOutcome.loading { try await atlas.suggestions(
                for: id, skip: (page - 1) * TitleRelatedRows.pageSize, limit: TitleRelatedRows.pageSize
            ).titles }
        }
        if rowID.hasPrefix("atlas-studio:") {
            let studioID = String(rowID.dropFirst("atlas-studio:".count))
            return await MobileMediaPageOutcome.loading { try await atlas.filterTitles(
                nil, items: [AtlasFilterItem("studio", studioID)],
                skip: skip, limit: AtlasFilter.pageSize
            ).titles }
        }
        return .empty
    }

    // swiftlint:disable:next function_parameter_count
    private static func discoveryCategory(_ category: DiscoveryCategory, page: Int, client: TMDBClient,
                                          manifests: [URL], clients: AddonClientFactory,
                                          registry: AddonRegistry, cache: MobileAtlasRuntimeCache,
                                          hydrationScope: String? = nil) async
        -> MobileMediaPageOutcome {
        let addonAuthority = manifests.map(\.absoluteString).sorted().joined(separator: "|")
        let authority = hydrationScope.map { $0 + "|addons:" + addonAuthority } ?? addonAuthority
        let atlas = await cache.runtime(for: authority) {
            await atlas(
                manifests: manifests, client: client, clients: clients, registry: registry, cache: cache,
                hydrationScope: hydrationScope
            )
        }?.1
        func missingAtlasOutcome() async -> MobileMediaPageOutcome {
            for manifestURL in manifests {
                guard let manifest = await registry.manifest(for: manifestURL) else { continue }
                if manifest.provides("dataset") { return .failed(.unavailable) }
            }
            return .empty
        }
        switch category.source {
        case .discover(let query):
            let fallback: AtlasFilterFeed.Fallback = { try await client.discover($0, page: $1).items }
            let feed = await cache.feed(for: "\(authority)|\(category.id)") {
                if let recipe = category.recipe {
                    return AtlasFilterFeed(query: query,
                        items: AtlasFilter.items(forRecipe: recipe, mediaType: query.mediaType),
                        atlas: atlas, fallback: fallback)
                }
                return AtlasFilterFeed(query: query, atlas: atlas, fallback: fallback)
            }
            return await MobileMediaPageOutcome.loading { try await feed.page(page) }
        case .subgenre(let label):
            guard let atlas else { return await missingAtlasOutcome() }
            return await MobileMediaPageOutcome.loading {
                try await atlas.rowThrowing(
                    category.mediaType, constraints: [("subgenre", label)],
                    skip: max(0, page - 1) * 24, limit: 24
                ).titles
            }
        case .mood(let label):
            guard let atlas else { return await missingAtlasOutcome() }
            return await MobileMediaPageOutcome.loading {
                try await atlas.rowThrowing(
                    category.mediaType, constraints: [("mood", label)],
                    skip: max(0, page - 1) * 24, limit: 24
                ).titles
            }
        case .plotFacet(let axis, let value):
            guard let atlas else { return await missingAtlasOutcome() }
            return await MobileMediaPageOutcome.loading {
                try await atlas.rowThrowing(
                    category.mediaType, constraints: [(axis, value)],
                    skip: max(0, page - 1) * 24, limit: 24
                ).titles
            }
        }
    }

    private static func atlas(manifests: [URL], client: TMDBClient, clients: AddonClientFactory,
                              registry: AddonRegistry,
                              cache: MobileAtlasRuntimeCache,
                              hydrationScope requestedScope: String? = nil) async -> (AddonClient, AtlasIndex)? {
        let addonScope = manifests.map(\.absoluteString).sorted().joined(separator: "|")
        let hydrationScope = requestedScope.map { $0 + "|addons:" + addonScope } ?? addonScope
        DenLog.shared.info(.addon, "mobile Atlas probing \(manifests.count) approved plugin(s)")
        for manifestURL in manifests {
            guard let manifest = await registry.manifest(for: manifestURL) else {
                DenLog.shared.warning(.addon, "mobile Atlas could not load an approved plugin manifest")
                continue
            }
            guard manifest.provides("dataset") else { continue }
            let addon = clients.index(base: manifestURL.deletingLastPathComponent())
            let descriptor: DatasetDescriptor
            do { descriptor = try await addon.dataset() } catch {
                DenLog.shared.warning(.addon, "mobile Atlas dataset descriptor failed: \(error)")
                continue
            }
            guard descriptor.providesQueries else {
                DenLog.shared.warning(.addon, "mobile Atlas descriptor has no index-query capability")
                continue
            }
            DenLog.shared.info(.addon, "mobile Atlas dataset is ready")
            let index = AtlasIndex(client: addon, artwork: { items in
                // Web fills a complete Atlas page from one shared-metadata request before falling back to bounded
                // full-detail lookups. Do the same here: most rows now publish as one snapshot, without 24 card
                // tasks or one slow detail request holding titles whose artwork another linked device observed.
                let missing = items.lazy.filter { $0.posterPath == nil }.map(\.identifier).uniqued()
                let metadata = await client.cachedMetadata(for: missing)
                let shared = MobileAtlasArtwork.merging(items, metadata: metadata)
                // Every identity-only card needs its name before publication. Poster-only repair remains limited
                // to the visible strip, while the session cache joins duplicate detail work across rows.
                let leading = MobileAtlasArtwork.hydrationIDs(shared)
                let hydrated = await cache.hydrate(leading, with: client, scope: hydrationScope)
                return MobileAtlasArtwork.merging(shared, hydrated: hydrated)
            })
            return (addon, index)
        }
        DenLog.shared.warning(.addon, "mobile Atlas found no usable approved dataset plugin")
        return nil
    }

    private static func search(_ query: String, scope: TitleSearchScope, client: TMDBClient,
                               manifests: [URL], clients: AddonClientFactory, registry: AddonRegistry,
                               cache: MobileAtlasRuntimeCache) async -> [SearchItem]? {
        let authority = manifests.map(\.absoluteString).sorted().joined(separator: "|")
        guard let (_, index) = await cache.runtime(for: authority, load: {
            await atlas(manifests: manifests, client: client, clients: clients, registry: registry, cache: cache)
        }) else { return nil }
        return try? await TitleSearchService(client: client).searchItems(
            query, scope: scope, access: .remote, atlas: index
        )
    }

    private static func searchEngine(
        client: TMDBClient, manifests: [URL], clients: AddonClientFactory, registry: AddonRegistry,
        cache: MobileAtlasRuntimeCache, searchCachePool: MobileSearchCachePool
    ) async -> TitleSearchEngine? {
        let authority = manifests.map(\.absoluteString).sorted().joined(separator: "|")
        guard let (_, index) = await cache.runtime(for: authority, load: {
            await atlas(manifests: manifests, client: client, clients: clients, registry: registry, cache: cache)
        }) else { return nil }
        let searchCaches = await searchCachePool.entry(for: authority)
        return TitleSearchEngine.lanes(
            client: client, atlas: { index },
            catalogSearch: { query in
                await CatalogAddonSearch.search(query, manifests: manifests, registry: registry,
                                                clients: clients, metadataCache: nil)
            },
            hydrationCache: searchCaches.hydration, searchCache: searchCaches.results
        )
    }

    private static func searchFacetAtlas(client: TMDBClient, manifests: [URL], clients: AddonClientFactory,
                                         registry: AddonRegistry, cache: MobileAtlasRuntimeCache) async -> AtlasIndex? {
        let authority = manifests.map(\.absoluteString).sorted().joined(separator: "|")
        return await cache.runtime(for: authority, load: {
            await atlas(manifests: manifests, client: client, clients: clients, registry: registry, cache: cache)
        })?.1
    }

    func resolve(_ request: MobilePlaybackSourceRequest, idSource: any ExternalIDSource) async -> Batch? {
        guard request.hasExactCoordinates else { return nil }
        return await approvals.perform { [clients, registry] manifests in
            await Self.resolve(request, idSource: idSource, manifests: manifests,
                               clients: clients, registry: registry)
        }
    }

    func resolve(_ request: MobilePlaybackSourceRequest, idSource: any ExternalIDSource,
                 authorizedManifests: [URL]) async -> Batch? {
        guard request.hasExactCoordinates else { return nil }
        return await Self.resolve(request, idSource: idSource, manifests: authorizedManifests,
                                  clients: clients, registry: registry)
    }

    func ownCacheWarm(_ batch: Batch, authority: MobilePlaybackSourceAuthority) {
        sourceCacheWarm.start(batch.cacheWarm, scope: authority.rawValue)
    }

    func activateCacheWarmScope(_ authority: MobilePlaybackSourceAuthority) {
        sourceCacheWarm.activate(authority.rawValue)
        if airingAuthority.activate(authority.rawValue) {
            Task { [self] in await retireAiringProviders() }
        }
    }
    func cancelCacheWarm() { sourceCacheWarm.cancel() }

    /// The poster fade's verdict from the authorized stream add-ons' lists, as Apple TV gives it
    /// (`StreamAvailabilityState`): only every add-on answering with nothing is "unavailable".
    func availability(_ request: MobilePlaybackSourceRequest, idSource: any ExternalIDSource,
                      authorizedManifests manifests: [URL]) async -> StreamAvailabilityState {
        guard request.hasExactCoordinates else { return .unknown }
        let streamManifests = await registry.urls(manifests, providing: "stream")
        guard !streamManifests.isEmpty else { return .unknown }
        let addons = streamManifests.map(clients.availability)
        return StreamAvailabilityState(await AddonResolver(addons: addons, idResolver: IDResolver(source: idSource))
            .resolveOutcome(request.identifier, season: request.season, episode: request.episode))
    }

    // Stream and subtitle capabilities are minted from the same exact authorized manifest snapshot.
    // swiftlint:disable:next function_body_length
    private static func resolve(_ request: MobilePlaybackSourceRequest, idSource: any ExternalIDSource,
                                manifests: [URL], clients: AddonClientFactory, registry: AddonRegistry) async -> Batch {
            let streamInstallations = await registry.streamInstallations(manifests)
            let streamManifests = streamInstallations.map(\.manifestURL)
            DenLog.shared.info(.player, "mobile stream routes: "
                + streamManifests.map(Self.safeRouteShape).joined(separator: ", "))
            let addons = streamInstallations.map { clients.streams($0, interfaceLocale: request.interfaceLocale) }
            var candidates: [String: Candidate] = [:]
            var choices: [MobilePlaybackSource] = []
            var rejectedURL = 0
            var rejectedContainer = 0
            // Listing is presentation-only. A Hearth source carries opaque neutral locators into the later play
            // handoff; listing never prepares a source and direct-HTTP add-ons remain ordinary candidates.
            let result = await AddonResolver(addons: addons, idResolver: IDResolver(source: idSource))
                .resolveResult(request.identifier, season: request.season, episode: request.episode,
                               fresh: request.fresh, earlyAnswer: request.earlyAnswer,
                               allowCinemaRecordings: request.allowCinemaRecordings)
            guard case .streams(let ranked, _) = result.outcome else {
                return Batch(choices: [], outcome: result.outcome,
                             refreshAdmission: result.refreshAdmission, cacheWarm: result.cacheWarm,
                             hasStreamAddons: !streamManifests.isEmpty,
                             sourcePresentationUpdateRequired: result.sourcePresentationUpdateRequired,
                             candidates: [:], manifests: Set(manifests.map(\.absoluteString)),
                             externalSubtitles: [], subtitleCapability: nil,
                             interfaceLocale: request.interfaceLocale,
                             hearthContinuityID: request.hearthContinuityID)
            }
            let ordered = Self.pickOrder(ranked, for: request, dead: await Self.deadReleases())
            let lastPlayed = request.season == nil
                ? MovieReleaseMemory.standard.chosenStream(for: request.identifier) : nil
            for (index, ranked) in ordered.enumerated() {
                guard AddonClient.acceptsAddonURL(ranked.stream.url) else { rejectedURL += 1; continue }
                let token = "release-\(index)"
                let container = Self.container(metadata: ranked.metadata, stream: ranked.stream)
                let candidate = StreamCandidate(
                    id: token, origin: .addon, url: ranked.stream.url, title: ranked.stream.title,
                    container: container, videoCodec: ranked.metadata.videoCodec,
                    headers: ranked.stream.behaviorHints.proxyHeaders
                )
                guard Self.isMobilePlayable(candidate) else { rejectedContainer += 1; continue }
                let facts = Self.facts(ranked)
                let structuredDetail = facts.quality.isEmpty ? nil : facts.quality.joined(separator: " · ")
                let label = ranked.stream.presentation.map { $0.name ?? $0.legacyTitle ?? "" }
                    ?? Self.displayLabel(
                        title: ranked.stream.title, filename: ranked.stream.behaviorHints.filename,
                        detail: structuredDetail, index: index
                    )
                let detail = ranked.stream.presentation?.description
                    ?? (ranked.stream.presentation == nil ? structuredDetail : nil)
                let sourceControl = ranked.stream.sourceControl?.gatedForPreparationJobs(owned: false)
                let choice = MobilePlaybackSource(
                    id: token, label: label, detail: detail, facts: facts,
                    primaryAction: sourceControl?.primaryAction,
                    usesSourcePresentation: ranked.stream.presentation != nil,
                    lastPlayed: lastPlayed != nil && DeadStreamStore.identity(ranked) == lastPlayed
                )
                choices.append(choice)
                candidates[token] = Candidate(
                    stream: candidate,
                    bingeGroup: ranked.stream.behaviorHints.bingeGroup,
                    hearthPlaybackSource: ranked.hearthPlaybackSource,
                    ranked: ranked
                )
            }
            let containers = Dictionary(grouping: ordered) {
                Self.container(metadata: $0.metadata, stream: $0.stream).rawValue
            }.map { "\($0.key)=\($0.value.count)" }.sorted().joined(separator: ",")
            DenLog.shared.info(.player,
                "mobile sources resolved=\(ordered.count) offered=\(choices.count) "
                    + "rejected(url=\(rejectedURL),container=\(rejectedContainer)) containers=[\(containers)]")
            let subtitleManifests = await registry.urls(manifests, providing: "subtitles")
            let subtitleClients = subtitleManifests.map(clients.subtitles)
            let resolvedSubtitles = await SubtitleResolver(
                addons: subtitleClients, idResolver: IDResolver(source: idSource)
            ).resolve(request.identifier, season: request.season, episode: request.episode)
            let displaySubtitles = resolvedSubtitles.enumerated().map { index, subtitle in
                MobileExternalSubtitle(
                    id: "external-subtitle-\(index)",
                    language: LanguageCatalog.renditionIdentifier(subtitle.language),
                    detail: Self.safeSubtitleDetail(subtitle.release),
                    isPartial: subtitle.foreignPartsOnly, hashMatch: subtitle.hashMatch
                )
            }.enumerated().sorted { lhs, rhs in
                let left = TrackSelection.externalSubtitleRank(
                    isPartial: lhs.element.isPartial, hashMatch: lhs.element.hashMatch
                )
                let right = TrackSelection.externalSubtitleRank(
                    isPartial: rhs.element.isPartial, hashMatch: rhs.element.hashMatch
                )
                return left == right ? lhs.offset < rhs.offset : left > right
            }.map(\.element)
            return Batch(
                choices: choices, outcome: result.outcome,
                refreshAdmission: result.refreshAdmission, cacheWarm: result.cacheWarm,
                hasStreamAddons: !streamManifests.isEmpty,
                sourcePresentationUpdateRequired: result.sourcePresentationUpdateRequired,
                candidates: candidates,
                manifests: Set(manifests.map(\.absoluteString)),
                externalSubtitles: displaySubtitles,
                subtitleCapability: resolvedSubtitles.isEmpty ? nil
                    : MobileSubtitleCapability(subtitles: resolvedSubtitles, http: clients.transports.subtitles),
                interfaceLocale: request.interfaceLocale,
                hearthContinuityID: request.hearthContinuityID
            )
    }

    func plan(from batch: Batch, choiceID: String) async -> MobilePlaybackPlan? {
        let value: MobilePlaybackPlan?? = await approvals.perform { manifests -> MobilePlaybackPlan? in
            guard Set(manifests.map(\.absoluteString)) == batch.manifests,
                  let candidate = batch.candidates[choiceID], Self.isMobilePlayable(candidate.stream),
                  let choiceIndex = batch.choices.firstIndex(where: { $0.id == choiceID }) else { return nil }
            let choice = batch.choices[choiceIndex]
            let candidates = Self.playbackCandidates(in: batch, startingAt: choiceIndex)
            guard choice.canPlay, !candidates.isEmpty else { return nil }
            return MobilePlaybackPlan(
                choice: choice, candidates: candidates,
                externalSubtitles: batch.externalSubtitles, subtitleCapability: batch.subtitleCapability,
                hearthPlayback: hearthController(for: batch),
                hearthContinuityID: batch.hearthContinuityID
            )
        }
        return value.flatMap { $0 }
    }

    func plan(from batch: Batch, choiceID: String, authorizedManifests: [URL]) -> MobilePlaybackPlan? {
        guard Set(authorizedManifests.map(\.absoluteString)) == batch.manifests,
              let candidate = batch.candidates[choiceID], Self.isMobilePlayable(candidate.stream),
              let choiceIndex = batch.choices.firstIndex(where: { $0.id == choiceID }) else { return nil }
        let choice = batch.choices[choiceIndex]
        let candidates = Self.playbackCandidates(in: batch, startingAt: choiceIndex)
        guard choice.canPlay, !candidates.isEmpty else { return nil }
        return MobilePlaybackPlan(
            choice: choice, candidates: candidates,
            externalSubtitles: batch.externalSubtitles, subtitleCapability: batch.subtitleCapability,
            hearthPlayback: hearthController(for: batch),
            hearthContinuityID: batch.hearthContinuityID
        )
    }

    private func hearthController(for batch: Batch) -> HearthPlaybackSessionController? {
        guard batch.candidates.values.contains(where: { $0.hearthPlaybackSource != nil }) else { return nil }
        return HearthPlaybackSessionController(
            http: http, product: .appleMobile, interfaceLocale: batch.interfaceLocale,
            delivery: OriginRoutes.shared.reachesHome ? .lan : .remote, capabilityChecks: .shared
        )
    }

    /// The same decision Apple TV makes: `BingePlan.continuationSource` over the offered releases in ranked order.
    func continuationChoiceID(in batch: Batch, bingeGroup: String?, preferredResolution: Resolution?) -> String? {
        let offered = batch.choices.filter(\.canPlay).compactMap { choice in
            batch.candidates[choice.id].map { (id: choice.id, ranked: $0.ranked) }
        }
        let pick = BingePlan.continuationSource(
            from: offered.map(\.ranked), bingeGroup: bingeGroup, preferredResolution: preferredResolution
        )
        return offered.first { $0.ranked.stream.url == pick?.stream.url }?.id
    }

    /// The deliberately selected release leads. Automatic recovery only walks through the same ranked,
    /// authorization-bound snapshot (`fallbackOrder`); it never exposes or re-resolves a capability after the handoff.
    private static func playbackCandidates(in batch: Batch, startingAt index: Int) -> [MobilePlaybackPlan.Candidate] {
        fallbackOrder(batch.choices, startingAt: index).compactMap { choice in
            guard choice.canPlay, let candidate = batch.candidates[choice.id],
                  Self.isMobilePlayable(candidate.stream) else { return nil }
            let readiness = candidate.ranked.stream.sourceControl?.readiness
            return MobilePlaybackPlan.Candidate(
                stream: candidate.stream,
                // Only a source listed ready counts as one; a source that reported nothing is unknown.
                readiness: SourceAvailability.Readiness(candidate.ranked.stream.sourceControl),
                bingeGroup: candidate.bingeGroup,
                hearthPlaybackSource: candidate.hearthPlaybackSource,
                measurementNeedsPreparation: candidate.hearthPlaybackSource.flatMap { _ in
                    switch readiness {
                    case .preparing, .unavailable: true
                    case .ready: false
                    case .unknown, nil: nil
                    }
                },
                sizeBytes: candidate.ranked.metadata.sizeBytes,
                identity: DeadStreamStore.identity(candidate.ranked),
                filename: candidate.ranked.stream.behaviorHints.filename
            )
        }
    }

    /// The releases a play tries, in order. A release picked further down walks forward from itself. The movie's
    /// last-played release is a resume, not a ranking: when it fails, playback falls back from the top of the list,
    /// as Apple TV's `MovieReleaseMemory.resumeOrder` does.
    static func fallbackOrder(_ choices: [MobilePlaybackSource], startingAt index: Int) -> [MobilePlaybackSource] {
        guard choices[index].lastPlayed else { return Array(choices[index...]) }
        return [choices[index]] + choices.enumerated().filter { $0.offset != index }.map(\.element)
    }

    /// Atlas must be explicitly approved, identify itself exactly, and publish a live descriptor that declares
    /// policy-aware index queries before its direct-title maturity answer is trusted.
    func maturity(_ id: MediaIdentifier, policy: PairedTitleMetadataResolver.Policy) async -> AtlasTitleMaturity? {
        await validatedMaturity(id, policy: policy)?.evidence
    }

    /// What Detail presents about a title's official classification: nothing to ask (no approved Atlas, or one from
    /// before the title route), the answer, or a failure it can offer Retry for. Presentation only; authorization
    /// stays on `validatedMaturity`, which never turns a failure into an answer either.
    enum MaturityPresentationLookup: Sendable, Equatable {
        case absent
        case failed
        case available(AtlasTitleMaturity)
    }

    func maturityPresentation(_ id: MediaIdentifier, policy: PairedTitleMetadataResolver.Policy) async
        -> MaturityPresentationLookup {
        typealias Lookup = MaturityPresentationLookup
        let value: Lookup?? = await approvals.performTrustedDatasets { [clients, registry] providers -> Lookup? in
            for (manifestURL, publicKey) in providers {
                guard let manifest = await registry.manifest(for: manifestURL),
                      manifest.supports(.dataset), manifest.provides("dataset") else { continue }
                let base = manifestURL.deletingLastPathComponent()
                guard let descriptor = try? await clients.descriptor(base: base).dataset(), descriptor.providesQueries,
                      DatasetSignature.verify(descriptor, publicKey: publicKey) == .valid else { continue }
                var scoped = clients
                scoped.policy = AtlasPolicyScope(policy.atlasAccessPolicy)
                let atlas = AtlasIndex(client: scoped.index(base: base))
                do {
                    switch try await atlas.maturityLookup(for: id) {
                    case .unsupported: return .absent
                    case .available(let answer): return .available(answer)
                    }
                } catch is CancellationError {
                    return .absent
                } catch {
                    return .failed
                }
            }
            return .absent
        }
        return value.flatMap { $0 } ?? .absent
    }

    /// The revision-bearing form for metadata authorization. Paired profile authority consumes both fields; the
    /// evidence-only wrapper above is reserved for non-authorizing maturity presentation.
    func validatedMaturity(_ id: MediaIdentifier, policy: PairedTitleMetadataResolver.Policy) async
        -> ValidatedMaturityEvidence? {
        let value: ValidatedMaturityEvidence?? = await approvals.performTrustedDatasets { [clients, registry] providers -> ValidatedMaturityEvidence? in
            for (manifestURL, publicKey) in providers {
                guard let manifest = await registry.manifest(for: manifestURL),
                      manifest.supports(.dataset), manifest.provides("dataset") else { continue }
                let base = manifestURL.deletingLastPathComponent()
                guard let descriptor = try? await clients.descriptor(base: base).dataset(), descriptor.providesQueries,
                      DatasetSignature.verify(descriptor, publicKey: publicKey) == .valid else { continue }
                var scoped = clients
                scoped.policy = AtlasPolicyScope(policy.atlasAccessPolicy)
                guard let evidence = await AtlasIndex(client: scoped.index(base: base)).maturityEvidence(for: id)
                else { return nil }
                let revisionInput = manifest.id + "\n" + base.absoluteString + "\n" + descriptor.datasetVersion
                let revision = SHA256.hash(data: Data(revisionInput.utf8))
                    .map { String(format: "%02x", $0) }.joined()
                return ValidatedMaturityEvidence(evidence: evidence, revision: revision)
            }
            return nil
        }
        return value.flatMap { $0 }
    }

    private static func facts(_ ranked: RankedStream) -> MobilePlaybackSource.Facts {
        let metadata = ranked.metadata
        var parts = metadata.displayTags
        if let source = safeDisplayText(metadata.sourceLabel, maximum: 40) {
            parts.insert(source, at: metadata.resolutionTag == nil ? 0 : 1)
        }
        if let codec = metadata.videoCodec { parts.append(codec.rawValue.uppercased()) }
        if let audio = safeDisplayText(metadata.deliveredAudio(), maximum: 24) { parts.append(audio) }
        return MobilePlaybackSource.Facts(
            quality: parts.uniqued(), sizeBytes: metadata.sizeBytes, packSizeBytes: metadata.packSizeBytes,
            container: metadata.container, videoCodec: metadata.videoCodec?.rawValue,
            audioLanguages: metadata.audioLanguages, subtitleLanguages: metadata.subtitleLanguages,
            measuredFrameRate: metadata.frameRate,
            readiness: ranked.stream.sourceControl?.readiness ?? .unknown,
            availabilityTier: ranked.stream.sourceControl?.availabilityTier,
            resolution: metadata.resolution
        )
    }

    /// A release name is presentation metadata, not evidence that its URL is playable. Some perfectly valid
    /// add-ons publish only structured metadata or a behavior-hint filename; keep those capabilities and give the
    /// picker a stable, non-secret label instead of discarding the release.
    static func displayLabel(title: String, filename: String?, detail: String?, index: Int) -> String {
        if let title = safeDisplayText(title, maximum: 240) { return title }
        if let filename = safeDisplayText(filename, maximum: 240) { return filename }
        if let detail = safeDisplayText(detail, maximum: 160) { return detail }
        return "Source \(index + 1)"
    }

    private static func safeDisplayText(_ value: String?, maximum: Int) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximum,
              !trimmed.contains("://"), !trimmed.contains("?"), !trimmed.contains("@"),
              !trimmed.contains("\n"), !trimmed.contains("\r") else { return nil }
        return trimmed
    }

    /// Add-on release names are display metadata, never capabilities. Drop URL-shaped or multiline values so a
    /// provider cannot accidentally publish a signed sidecar URL through observable picker state.
    static func safeSubtitleDetail(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 160,
              !trimmed.contains("://"), !trimmed.contains("?"),
              !trimmed.contains("\n"), !trimmed.contains("\r") else { return nil }
        return trimmed
    }

    static func container(metadata: StreamMetadata, stream: AddonStream) -> MediaContainer {
        if let hint = metadata.container {
            let container = MediaContainer.from(pathExtension: hint)
            if container != .unknown { return container }
        }
        if let filename = stream.behaviorHints.filename {
            let container = MediaContainer.from(pathExtension: URL(fileURLWithPath: filename).pathExtension)
            if container != .unknown { return container }
        }
        return .from(url: stream.url)
    }

    /// Signed debrid URLs frequently have no extension even when their response is native HLS/MP4. tvOS can
    /// probe those through Aether; on touch devices AVPlayer gets the same chance instead of rejecting them from
    /// filename metadata alone. Explicit universal containers remain excluded.
    static func isMobilePlayable(_ candidate: StreamCandidate) -> Bool {
        // iPhone/iPad now share Apple TV's AetherEngine core, so every HTTP(S) container the resolver
        // recognized is playable here too. URL scheme safety was already enforced before this point.
        true
    }

    /// A credential-free description of an install route for physical-device diagnostics. Config segments can be
    /// bearer capabilities, so this records only their kind and length—never their bytes.
    private static func safeRouteShape(_ manifest: URL) -> String {
        let parts = manifest.path(percentEncoded: true).split(separator: "/").map(String.init)
        let install = parts.dropLast()
        let mount = install.first.map { "/\($0)" } ?? "/"
        let config = install.dropFirst().first
        let kind: String
        if config?.hasPrefix("~") == true { kind = "shared" }
        else if config == nil { kind = "bare" }
        else { kind = "sealed" }
        let encoded = manifest.absoluteString.contains("%") ? "encoded" : "plain"
        return "\(manifest.host ?? "?")\(mount) \(kind) segments=\(install.count) "
            + "configLength=\(config?.count ?? 0) \(encoded)"
    }

    /// Applies this device's playback memories while preserving server/addon order.
    static func pickOrder(_ streams: [RankedStream], for request: MobilePlaybackSourceRequest,
                          dead: Set<String>) -> [RankedStream] {
        let content = DeadStreamStore.contentKey(request.identifier, season: request.season, episode: request.episode)
        return DeadStreamStore.applyingMemories(streams, content: content, dead: dead)
    }

    /// The device's dead-release marks, read where the store lives.
    static func deadReleases() async -> Set<String> {
        await MainActor.run { DeadStreamStore.standard.liveIdentities() }
    }
}

/// One authority-bound resolver. Its private batch is the only place a candidate URL exists between resolution
/// and selection, and each handoff re-enters the session's profile/generation fence.
@MainActor
final class ProductionMobilePlaybackSourceResolver: MobilePlaybackSourceResolving {
    private let session: PairedLibrarySession
    private let library: LibraryModel
    private let bridge: MobileAddonCapabilityBridge
    private let idSource: any ExternalIDSource
    private let currentAuthority: @MainActor () -> MobilePlaybackSourceAuthority
    private var request: MobilePlaybackSourceRequest?
    private var batch: MobileAddonCapabilityBridge.Batch?
    private var presentation: LibraryModel.PresentationLease?
    private var generation: UInt64 = 0

    init(session: PairedLibrarySession, library: LibraryModel, bridge: MobileAddonCapabilityBridge,
         idSource: any ExternalIDSource,
         currentAuthority: @escaping @MainActor () -> MobilePlaybackSourceAuthority = { .unscoped }) {
        self.session = session
        self.library = library
        self.bridge = bridge
        self.idSource = idSource
        self.currentAuthority = currentAuthority
    }

    // Each AddonResolver outcome is a distinct user-visible availability contract.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution {
        generation &+= 1
        let expected = generation
        self.request = nil
        batch = nil
        presentation = nil
        guard request.hasExactCoordinates else { return .unavailable("Select an exact episode before playing.") }
        guard request.authority == currentAuthority(),
              let presentation = library.presentationLease(for: request.identifier) else {
            return .unavailable("The source capability changed. Try again.")
        }
        let interfaceLocale = session.playbackPreferences?.interfaceLanguage.rawValue
        let value = await session.withApprovedPlaybackAddons(
            for: request.identifier, from: library
        ) { [bridge, idSource] manifests, preferredAudioLanguage in
            await bridge.resolve(
                request.authorized(
                    preferredAudioLanguage: preferredAudioLanguage,
                    interfaceLocale: interfaceLocale
                ), idSource: idSource,
                authorizedManifests: manifests
            )
        }
        guard generation == expected, !Task.isCancelled,
              request.authority == currentAuthority(), library.permitsPresentation(presentation),
              let authorized = value, let resolved = authorized else {
            return .unavailable("Sources are unavailable until this profile and its approved plugins are freshly synced.")
        }
        if resolved.refreshAdmission == .limited {
            return .limited(SourcesNotice.limited)
        }
        if resolved.sourcePresentationUpdateRequired {
            return .failed(SourcesNotice.updateRequired)
        }
        bridge.ownCacheWarm(resolved, authority: request.authority)
        switch resolved.outcome {
        case .confirmedEmpty:
            if let airs = SourcesNotice.confirmedEmpty(airWindow: request.airWindow) { return .unavailable(airs) }
            return .sources([])
        case .onlyCinemaRecordings:
            return .onlyCinemaRecordings
        case .undetermined:
            return resolved.hasStreamAddons
                ? .unknown(SourcesNotice.unknown)
                : .unsupported(SourcesNotice.unsupported)
        case .sourcesUnanswered:
            return .unknown(SourcesNotice.unanswered)
        case .degraded(let scope):
            return .failed(SourcesNotice.degraded(scope))
        case .noIMDb:
            return .unsupported(MobileSourceMessages.noIMDb)
        case .streams(_, let caveat):
            guard !resolved.choices.isEmpty else {
                return .unavailable("Releases were found, but none can play on this device.")
            }
            self.request = request
            batch = resolved
            self.presentation = presentation
            return .sources(resolved.choices, caveat: caveat)
        case .refreshLimited:
            return .limited(SourcesNotice.limited)
        }
    }

    func availability(_ request: MobilePlaybackSourceRequest) async -> StreamAvailabilityState {
        guard request.authority == currentAuthority() else { return .unknown }
        let value = await session.withApprovedPlaybackAddons(
            for: request.identifier, from: library
        ) { [bridge, idSource] manifests, _ in
            await bridge.availability(request, idSource: idSource, authorizedManifests: manifests)
        }
        guard request.authority == currentAuthority() else { return .unknown }
        return value ?? .unknown
    }

    func canPrepareCachedChoices(for request: MobilePlaybackSourceRequest) -> Bool {
        request.authority == currentAuthority() && self.request == request && batch != nil
            && presentation.map { library.permitsPresentation($0, for: request.identifier) } == true
    }

    func continuationChoiceID(
        bingeGroup: String?, preferredResolution: Resolution?, for request: MobilePlaybackSourceRequest
    ) -> String? {
        guard request.authority == currentAuthority(), self.request == request, let batch,
              let presentation, library.permitsPresentation(presentation, for: request.identifier) else { return nil }
        return bridge.continuationChoiceID(
            in: batch, bingeGroup: bingeGroup, preferredResolution: preferredResolution
        )
    }

    func prepare(choiceID: String, for request: MobilePlaybackSourceRequest) async -> MobilePlaybackPlanResolution {
        guard request.authority == currentAuthority(), self.request == request, let batch,
              let presentation, library.permitsPresentation(presentation, for: request.identifier) else {
            return .unavailable("That release expired. Choose it again.")
        }
        let value = await session.withApprovedPlaybackAddons(
            for: request.identifier, from: library
        ) { [bridge] manifests, _ in
            bridge.plan(from: batch, choiceID: choiceID, authorizedManifests: manifests)
        }
        guard request.authority == currentAuthority(),
              library.permitsPresentation(presentation, for: request.identifier),
              let authorized = value, let plan = authorized else {
            return .unavailable("That release is no longer authorized. Choose it again.")
        }
        return .plan(plan)
    }

}
