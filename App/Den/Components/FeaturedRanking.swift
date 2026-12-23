import DenKit
import Foundation

/// A featured billboard as den-atlas ranks it; the TV ranks nothing itself. Everyone reads atlas's shared pool for the
/// surface and UTC day (`GET /recommend/<scope>.json`), of only new titles on Home, Movies and Series. A member — a TV
/// whose library holds anything — then asks atlas to rank that pool against the library's last six months
/// (`POST /recommend`), and the answer takes every slide after the one on screen. Den Web does the same
/// (den-edge `Library.svelte` `buildRecommended`).
///
/// Both answers are kept per surface. The next launch opens on the kept personal ranking while it is under a day old,
/// and otherwise on the kept shared one, before atlas has been asked.
@MainActor
struct FeaturedRanking {
    struct Answer {
        let items: [MediaItem]
        let reasons: [MediaIdentifier: RecommendWhy]
        /// atlas's ranking for this library: it replaces only the slides after the one on screen. The shared pool
        /// replaces the whole billboard.
        let personal: Bool
    }

    let surface: BillboardSurface
    let app: AppModel
    /// A service channel's service: atlas leads with titles on it alone, and the answer is kept apart from Home's.
    var service: ServicePick?
    /// Where atlas answers; nil until the dataset descriptor has said so.
    var base: URL? { app.recommendBase }

    /// Only new titles, on Home, Movies and Series. A service channel is for exploring the service, so its billboard
    /// stays the whole catalogue's.
    var fresh: Bool { service == nil }
    /// Whether this TV asks atlas to rank against its library: a TV with nothing in it has no taste to send, so it
    /// reads the shared pool alone, as a guest browser does. Not for a service channel, as on the web.
    var isMember: Bool { service == nil && app.activeProfile.hasDiscoveryRecords }

    /// A restricted profile neither reads nor writes the kept answers: they are stored under one key per surface
    /// and were ranked under whichever policy was active then, so replaying one would show a restricted profile
    /// titles atlas never judged for it. It opens on atlas's answer, asked under its own policy.
    private var keepsAnswers: Bool { !app.atlasPolicy.current.failsClosed }

    /// Whether an earlier visit kept an answer for this surface. Screens ask this in `body`, so check cached
    /// metadata or `UserDefaults` key presence without decoding JSON synchronously on the main actor.
    var hasKept: Bool {
        guard keepsAnswers else { return false }
        if let kept = app.activeProfile.featuredKept[sharedKey] {
            return kept.sharedStored
                || Self.hasKept(member: kept.personalStored && isMember, shared: false, personal: kept.personalStored)
        }
        let sharedStored = defaults.object(forKey: sharedKey) != nil
        if sharedStored { return true }
        let personalStored = isMember && defaults.object(forKey: personalKey) != nil
        return Self.hasKept(member: personalStored, shared: false, personal: personalStored)
    }

    /// A personal snapshot belongs only to a personalizing profile. Visitor must not treat Owner's retained ranking
    /// as warm state even though both modes currently share the process-wide presentation cache.
    static func hasKept(member: Bool, shared: Bool, personal: Bool) -> Bool {
        shared || (member && personal)
    }

    // v3 held the shared pool as the TV re-ranked it. The only-new-titles pool (`fresh.`) is kept apart from a service
    // channel's whole-catalogue one, so neither opens the other's page.
    private var sharedKey: String { "den.featured.v4.\(fresh ? "fresh." : "")\(label)" }
    private var personalKey: String { "den.featured.personal.v1.\(fresh ? "fresh." : "")\(label)" }
    /// The surface, and a channel's service in its country ("home@8@FI"): the kept answer's key and the log's label.
    private var label: String { service.map { "\(surface.rawValue)@\($0.storageValue)" } ?? surface.rawValue }
    private var defaults: UserDefaults { AppEnvironment.current.defaultsSuite }

    /// The answer the billboard opens on before atlas has been asked: for a member, its personal ranking while that
    /// is under a day old; otherwise the shared one kept last time. Empty when none was kept.
    func kept(now: Date = Date()) -> Answer {
        // The whole-catalogue v3 snapshots older builds kept may hold TMDB scores; nothing reads them any more.
        // Removed once a launch: a removal is a defaults write, and every write wakes the settings observers.
        if Self.clearedV3.insert(label).inserted { defaults.removeObject(forKey: "den.featured.v3.\(label)") }
        guard keepsAnswers else { return Self.answer([], personal: false) }
        let kept = keptSlides
        return Self.opening(member: isMember, personal: isMember ? kept.personal : nil,
                            shared: kept.shared ?? [], now: now)
    }

    private static var clearedV3: Set<String> = []

    /// The kept answers for this surface, decoded from defaults once per profile session and updated by `keep`.
    private var keptSlides: KeptAnswers {
        let session = app.activeProfile
        if let known = session.featuredKept[sharedKey] { return known }
        let kept = KeptAnswers(shared: read([KeptSlide].self, sharedKey), personal: read(KeptPersonal.self, personalKey),
                               sharedStored: defaults.object(forKey: sharedKey) != nil,
                               personalStored: defaults.object(forKey: personalKey) != nil)
        session.featuredKept[sharedKey] = kept
        return kept
    }

    /// What opens the billboard: a member's personal ranking while it is under a day old, else the shared answer.
    static func opening(member: Bool, personal: KeptPersonal?, shared: [KeptSlide], now: Date) -> Answer {
        if member, let personal, BillboardTaste.isFresh(personal.at, now: now), !personal.slides.isEmpty {
            return answer(personal.slides, personal: true)
        }
        return answer(shared, personal: false)
    }

    /// Ask atlas for this surface. The shared pool (`shared`) is asked unless a member's fresh personal ranking already
    /// opened the billboard; a member's ranking (`personal`) is asked at the same time, as the web does, and handed on
    /// after the shared one. Each answer atlas gives goes to `yield`, marked whether it is the personal one.
    static func ask(member: Bool, openedPersonal: Bool,
                    shared: @escaping @Sendable @MainActor () async -> RecommendAnswer?,
                    personal: @escaping @Sendable @MainActor () async -> RecommendAnswer?,
                    yield: @MainActor (RecommendAnswer, Bool) async -> Void) async {
        async let ranked: RecommendAnswer? = member ? personal() : nil
        if !(member && openedPersonal), let answer = await shared() { await yield(answer, false) }
        if let answer = await ranked, !Task.isCancelled { await yield(answer, true) }
    }

    /// Throwing counterpart for presentation. It keeps the healthy answer when only one lane fails, then throws so
    /// the billboard can retain those slides and expose one Retry. Structured concurrency cancels the other lane
    /// when the surface/profile goes away.
    static func askReporting(
        member: Bool, openedPersonal: Bool,
        shared: @escaping @Sendable @MainActor () async throws -> RecommendAnswer?,
        personal: @escaping @Sendable @MainActor () async throws -> RecommendAnswer?,
        yield: @MainActor (RecommendAnswer, Bool) async -> Void
    ) async throws {
        async let ranked: RecommendAnswer? = member ? try await personal() : nil
        var firstFailure: (any Error)?
        if !(member && openedPersonal) {
            do {
                if let answer = try await shared() { await yield(answer, false) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                firstFailure = error
            }
        }
        if member {
            do {
                if let answer = try await ranked { await yield(answer, true) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                firstFailure = firstFailure ?? error
            }
        }
        if let firstFailure { throw firstFailure }
    }

    private func read<T: Codable>(_ type: T.Type, _ key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            DenLog.shared.warning(.app, "billboard[\(label)]: kept slides unreadable: \(error)")
            return nil
        }
    }

    private func keep(_ answer: Answer, now: Date) {
        guard keepsAnswers else { return }
        let slides = answer.items.map { KeptSlide($0, why: answer.reasons[$0.identifier]) }
        do {
            var kept = keptSlides
            let data: Data
            if answer.personal {
                let personal = KeptPersonal(at: now, slides: slides)
                data = try JSONEncoder().encode(personal)
                kept.personal = personal
                kept.personalStored = true
            } else {
                data = try JSONEncoder().encode(slides)
                kept.shared = slides
                kept.sharedStored = true
            }
            defaults.set(data, forKey: answer.personal ? personalKey : sharedKey)
            app.activeProfile.featuredKept[sharedKey] = kept
        } catch {
            DenLog.shared.warning(.app, "billboard[\(label)]: slides not kept: \(error)")
        }
    }

    /// atlas's answers for this surface as they arrive: the shared pool (unless a fresh personal ranking already opened
    /// the billboard), then, for a member, the ranking against its library. Yields nothing where atlas can't rank, and
    /// the billboard keeps what it shows.
    func answers(from base: URL) -> AsyncThrowingStream<Answer, any Error> {
        let profile = app.activeProfile
        let fence = profile.runtime.fence
        return AsyncThrowingStream { continuation in
            let task = Task { @MainActor in
                guard fence.isCurrent else { return continuation.finish() }
                let now = Date()
                let client = app.addonClients.ranking(base: base)
                // atlas leaves out what the library holds when it ranks for it; the shared pool is everyone's.
                let records = profile.discoveryRecords
                let owned = Set(records.map(\.id))
                let member = service == nil && !owned.isEmpty
                do {
                    try await Self.askReporting(
                        member: member, openedPersonal: kept(now: now).personal,
                        shared: { try await shared(client) },
                        personal: { try await personal(client, now: now, profile: profile) },
                        yield: { ranked, personal in
                            await publish(ranked, personal: personal, owned: owned, fence: fence,
                                          now: now, continuation: continuation)
                        }
                    )
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    if fence.isCurrent, !Task.isCancelled {
                        continuation.finish(throwing: error)
                    } else {
                        continuation.finish()
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // The continuation and its authority snapshot travel together; this helper keeps the exact profile fence
    // identical for shared and personal answers.
    // swiftlint:disable:next function_parameter_count
    private func publish(
        _ ranked: RecommendAnswer, personal: Bool, owned: Set<MediaIdentifier>,
        fence: ProfileRuntimeFence, now: Date,
        continuation: AsyncThrowingStream<Answer, any Error>.Continuation
    ) async {
        guard fence.isCurrent else { return }
        let ids = personal ? ranked.slides : ranked.slides.filter { !owned.contains($0) }
        let picked = await name(Array(ids.prefix(40)))
        guard fence.isCurrent, !picked.isEmpty, !Task.isCancelled else { return }
        let answer = Self.named(picked, reasons: ranked.reasons, personal: personal)
        keep(answer, now: now)
        continuation.yield(answer)
    }

    private static func named(_ items: [MediaItem], reasons: [MediaIdentifier: RecommendWhy],
                              personal: Bool) -> Answer {
        let visible = Set(items.map(\.identifier))
        return Answer(items: items, reasons: reasons.filter { visible.contains($0.key) }, personal: personal)
    }

    private static func answer(_ slides: [KeptSlide], personal: Bool) -> Answer {
        Answer(items: slides.map(\.item),
               reasons: Dictionary(slides.compactMap { slide in slide.why.map { (slide.identifier, $0) } },
                                   uniquingKeysWith: { first, _ in first }),
               personal: personal)
    }

    private func shared(_ client: AddonClient) async throws -> RecommendAnswer? {
        try await client.billboard(surface, serviceID: service?.serviceID, fresh: fresh)
    }

    private func personal(_ client: AddonClient, now: Date, profile: ProfileSession) async throws -> RecommendAnswer? {
        let prefs = app.preferences
        // Snapshot actor-owned inputs cheaply, then do the sorting/filtering/hint construction in
        // RecommendRequest off main. A large library used to make the first billboard a ~40 ms UI frame.
        let requestSurface = surface
        let requestFresh = fresh
        let services = prefs.myServicePicks
        let records = profile.discoveryRecords
        let hide = RecommendRequest.Hide(minYear: prefs.minReleaseYear, genres: prefs.excludedGenreIDs.sorted(),
                                         languages: prefs.excludedLanguages.sorted(), anime: prefs.hideAnime)
        let lists = await candidateLists()
        let request = await Task.detached(priority: .userInitiated) {
            RecommendRequest(surface: requestSurface, now: now, fresh: requestFresh, services: services,
                             records: records, hide: hide, lists: lists)
        }.value
        return try await client.recommend(request)
    }

    /// The candidates the phone offers too (`BillboardCandidates`), asked through the TV's discovery so a restricted
    /// profile's TMDB lists stay empty. Home's rows fetch most of these already, and the TMDB cache answers them again.
    private func candidateLists() async -> [RecommendRequest.OfferedList] {
        let discovery = app.discovery
        return await BillboardCandidates.offered(surface: surface, from: .init(
            trendingMovies: { try await discovery.trending(.movie, .week, page: 1).items },
            trendingSeries: { try await discovery.trending(.tv, .week, page: 1).items },
            nowPlaying: { try await discovery.movies(.nowPlaying, page: 1).items },
            upcoming: { try await discovery.movies(.upcoming, page: 1).items },
            onTheAir: { try await discovery.series(.onTheAir, page: 1).items }
        ))
    }

    /// The slides as titles, in atlas's order. The metadata sidecar usually answers without a network lookup; one
    /// title nothing can name is left out rather than drawn blank. Resolve six at a time: a cold metadata cache must
    /// not turn one billboard into a forty-request burst against TMDB. A sliding window, so one slow lookup does not
    /// hold the five after it as fixed chunks of six did.
    private func name(_ ids: [MediaIdentifier]) async -> [MediaItem] {
        let discovery = app.discovery
        return await orderedConcurrentMap(ids, maxConcurrent: 6) { id in
            await discovery.mediaItem(for: id)
        }
    }
}

extension FeaturedRanking {
    typealias Slides = (items: [MediaItem], reasons: [MediaIdentifier: RecommendWhy])

    /// A member's ranking applied behind the slide on screen at `index`: it and the slides before it keep their place
    /// and their reasons, so nothing moves under the viewer, and the ranking follows (`BillboardTaste.swapAfter`).
    static func swappingIn(_ picked: Slides, after shown: Slides, at index: Int, maxItems: Int) -> Slides {
        let visible = shown.items.indices.contains(index) ? shown.items[index].identifier : nil
        let stays = Set(shown.items.prefix(index + 1).map(\.identifier))
        let items = BillboardTaste.swapAfter(shown.items, visible: visible, next: picked.items)
            .prefix(max(maxItems, index + 1))
        let reasons = shown.reasons.filter { stays.contains($0.key) }
            .merging(picked.reasons.filter { !stays.contains($0.key) }) { kept, _ in kept }
        return (Array(items), reasons)
    }
}

extension AppModel {
    /// Drop every billboard surface matching `prefix` except `key`, tearing down its warm players. The tab
    /// billboards are three fixed surfaces, but the service channels are one per service — without this,
    /// browsing services would accumulate a surface (and up to three live `AVPlayer`s) each.
    func releaseFeaturedSurfaces(prefix: String, keeping key: String) {
        for stale in featuredTrailers.keys where stale.hasPrefix(prefix) && stale != key {
            featuredTrailers.removeValue(forKey: stale)?.release()
        }
        // A surface left before any trailer resolved has items/slide but no player entry.
        for stale in featuredItems.keys where stale.hasPrefix(prefix) && stale != key {
            featuredItems.removeValue(forKey: stale)
            featuredSlide.removeValue(forKey: stale)
        }
    }
}

/// One surface's kept answers as read from defaults: nil where none was kept or it no longer decodes. `…Stored` is
/// whether anything is under the key at all, which is what `hasKept` has always answered.
struct KeptAnswers {
    var shared: [KeptSlide]?
    var personal: KeptPersonal?
    var sharedStored: Bool
    var personalStored: Bool
}

/// atlas's ranking for this library as kept between launches, with when it was ranked: it opens the next launch only
/// while it is under a day old (`BillboardTaste.isFresh`).
struct KeptPersonal: Codable {
    let at: Date
    let slides: [KeptSlide]
}
