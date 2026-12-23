import DenKit
import DenLibraryClient
import Foundation
import Synchronization
import Testing
@testable import Den
// swiftlint:disable file_length

private final class PolicyDiagnosticsCapture: LogSink, @unchecked Sendable {
    private let storage = Mutex<[LogEvent]>([])
    func write(_ event: LogEvent) { storage.withLock { $0.append(event) } }
    var messages: [String] { storage.withLock { $0.map(\.message) } }
}

/// The active profile's content policy on every discovery request and again at every open/play boundary,
/// so a Kid never sees a title its policy hides. Each test fails on the old path, where atlas was asked without a policy, TMDB lists reached a Kid
/// unfiltered, and "atlas could not answer" read as an unrated title.
@MainActor
@Suite("Kid policy enforcement")
// swiftlint:disable:next type_body_length
struct KidPolicyEnforcementTests {
    private let kidPolicy = ProfileContentPolicy(maximumAge: 7, unknownRatings: .block)

    // MARK: Fixtures

    private func session(_ name: String, mode: ProfileMode, policy: ProfileContentPolicy?,
                         capabilities: ProfileCapabilities = .owner, controls: ParentalControls? = nil) -> ProfileSession {
        let defaults = UserDefaults(suiteName: "kid-policy-\(UUID())")!
        let trackers = WatchSync([])
        return ProfileSession(
            identity: name == "owner" ? .existingOwner : ProfileIdentity(rawValue: name), mode: mode,
            store: ExistingProfileStore(library: LibraryModel(store: InMemoryLibraryStore()),
                                        episodeProgress: EpisodeProgressStore(defaults: defaults),
                                        watchSync: trackers, pushOutbox: PushOutbox(sync: trackers, requireJournal: true)),
            preferences: UserPreferences(defaults: defaults), contentPolicy: policy, capabilities: capabilities,
            ownerPolicy: controls)
    }

    private func kidSession(_ policy: ProfileContentPolicy? = nil, controls: ParentalControls? = nil) -> ProfileSession {
        session("kid", mode: .kid, policy: policy ?? kidPolicy, capabilities: .persistentKid, controls: controls)
    }

    /// A whole app graph on mocks, with atlas answering `/index/title/…` from `ages` (nil body = no minimum age,
    /// a missing id = 503).
    private func app(ages: [Int: Int?] = [1: 7, 2: 16, 3: nil], eligible: [Int: Bool] = [:],
                     server: TitleServer? = nil) -> (AppModel, TitleServer) {
        let model = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let atlasServer = server ?? TitleServer(ages: ages, eligible: eligible)
        model.atlas = AtlasIndex(httpClient: atlasServer, baseURL: URL(string: "https://atlas.example")!,
                                 policy: model.atlasPolicy)
        return (model, atlasServer)
    }

    // MARK: The profile's policy as atlas takes it

    @Test("each mode's policy reaches atlas as numbers, with the audience gate for Kid only")
    func modeMapping() {
        #expect(AtlasAccessPolicy(profile: session("owner", mode: .owner, policy: nil)) == .unrestricted)

        let owner = AtlasAccessPolicy(profile: session("owner", mode: .owner,
            policy: ProfileContentPolicy(maximumAge: 16, unknownRatings: .allow)))
        #expect(owner.maximumAge == 16 && owner.unknownRatings == .allow && owner.kidAudience == nil)

        let child = AtlasAccessPolicy(profile: kidSession())
        #expect(child.maximumAge == 7 && child.unknownRatings == .block && child.kidAudience == .child)

        let twelve = AtlasAccessPolicy(profile: kidSession(ProfileContentPolicy(maximumAge: 12, unknownRatings: .block)))
        #expect(twelve.kidAudience == .childOrTeen, "a 12+ Kid sees the wider band")
        let unbounded = AtlasAccessPolicy(profile: kidSession(ProfileContentPolicy(maximumAge: nil, unknownRatings: .block)))
        #expect(unbounded.kidAudience == .childOrTeen && unbounded.maximumAge == nil)

        let visitor = AtlasAccessPolicy(profile: session("visitor", mode: .visitor, policy: kidPolicy,
                                                         capabilities: .visitor))
        #expect(visitor.maximumAge == 7 && visitor.unknownRatings == .block,
                "a Visitor inherits Owner's policy")
        #expect(visitor.kidAudience == nil, "and is not a Kid catalogue")
    }

    @Test("the scope follows the household through every activation")
    func scopeFollowsActivation() {
        let owner = session("owner", mode: .owner, policy: nil)
        let household = HouseholdModel(activeProfile: owner)
        let scope = AtlasPolicyScope()
        scope.follow(household)
        #expect(!scope.current.isRestricted)

        let kid = kidSession()
        household.activate(kid)
        #expect(scope.current.maximumAge == 7 && scope.current.kidAudience == .child,
                "the next request after a switch carries Kid's policy")

        household.activate(owner)
        #expect(scope.current == .unrestricted, "and back to Owner's, with nothing left over")
    }

    // MARK: TMDB-only surfaces

    @Test("a TMDB-only title never reaches a restricted profile, on any list surface")
    func tmdbOnlyListsAreHidden() async throws {
        let scope = AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block, kidAudience: .child))
        let kid = PolicyGatedDiscovery(base: MockDiscovery(), policy: scope)

        #expect(try await kid.homeRows().isEmpty)
        #expect(try await kid.homeRows(providerIDs: [8]).isEmpty)
        #expect(try await kid.trending(.movie, .week, page: 1).items.isEmpty)
        #expect(try await kid.movies(.popular, page: 1).items.isEmpty)
        #expect(try await kid.series(.topRated, page: 1).items.isEmpty)
        #expect(try await kid.discover(genreID: 28, mediaType: .movie, page: 1).isEmpty)
        #expect(try await kid.discover(DiscoverQuery(mediaType: .movie, genres: [28]), page: 1).isEmpty)
        #expect(try await kid.recommendations(MediaIdentifier(1, .movie), page: 1).isEmpty)
        #expect(try await kid.collection(id: 10).items.isEmpty)
        #expect(try await kid.search("heat").isEmpty, "a title search has no TMDB lane")
        var streamed: [[SearchItem]] = []
        for try await batch in kid.searchStream("heat") { streamed.append(batch) }
        #expect(streamed.flatMap { $0 }.isEmpty)

        let detail = try await kid.detail(MediaIdentifier(1, .movie))
        #expect(detail.related.isEmpty, "More Like This is atlas's alone")
        #expect(detail.detail.title == "Mock Heat", "the title itself still opens: playback is gated where it starts")
        let person = try await kid.person(TMDBID(5))
        #expect(person.person.name == "Mock Pitt" && person.filmography.isEmpty)
        #expect(await kid.mediaItem(for: MediaIdentifier(9, .movie)) != nil, "hydrating an atlas id passes through")
    }

    @Test("an unrestricted profile still gets every list, and a switch flips the same instance both ways")
    func unrestrictedAndSwitch() async throws {
        let scope = AtlasPolicyScope()
        let discovery = PolicyGatedDiscovery(base: MockDiscovery(), policy: scope)
        #expect(!discovery.restrictsToEligible)
        #expect(try await discovery.trending(.movie, .week, page: 1).items.count == 3)
        #expect(try await discovery.person(TMDBID(5)).filmography.count == 4)
        #expect(try await discovery.detail(MediaIdentifier(1, .movie)).related.count == 3)

        scope.set(AtlasAccessPolicy(maximumAge: 12, unknownRatings: .block, kidAudience: .childOrTeen))
        #expect(discovery.restrictsToEligible)
        #expect(try await discovery.trending(.movie, .week, page: 1).items.isEmpty)

        scope.set(.unrestricted)
        #expect(try await discovery.trending(.movie, .week, page: 1).items.count == 3,
                "nothing a restricted profile saw is kept for the next")
    }

    @Test("a restricted search asks atlas alone: TMDB's title is hidden, atlas's is found")
    func restrictedSearchUsesAtlasOnly() async throws {
        let tmdb = RecordingTMDB()
        var inner = TMDBDiscovery(client: TMDBClient(httpClient: tmdb, apiKey: "k"))
        inner.atlasTitleSearch = { _ in [MediaIdentifier(157_336, .movie)] }
        inner.atlasQuery = { _ in AtlasQueryAnswer(cards: [], reading: nil, contradicted: []) }
        let scope = AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block, kidAudience: .child))
        let gated = PolicyGatedDiscovery(base: inner, policy: scope)

        let kid = try await gated.search("the matrix")
        #expect(kid.map(\.id) == ["movie-157336"], "only what atlas established")
        #expect(tmdb.searches == 0, "TMDB's multi-search is never asked for a restricted profile")

        scope.set(.unrestricted)
        let owner = try await gated.search("the matrix")
        #expect(owner.contains { $0.id == "movie-603" }, "Owner still gets TMDB's matches")
        #expect(tmdb.searches > 0)
    }

    @Test("every recommendation tier is withheld from a restricted profile and returned to Owner")
    func recommendationsAreGated() async throws {
        let (model, _) = app()
        let seed = MediaIdentifier(1, .movie)
        #expect(try await model.reco.youMightAlsoLike(seeds: [seed]).isEmpty == false, "Owner has them")

        model.household.activate(kidSession(controls: model.parentalControls))
        #expect(model.discovery.restrictsToEligible)
        #expect(try await model.reco.youMightAlsoLike(seeds: [seed]).isEmpty)
        #expect(try await model.reco.recommendations(for: seed).isEmpty)
    }

    // MARK: Only a fail-closed policy hides the unchecked sources

    private let lenientCeiling = ProfileContentPolicy(maximumAge: 12, unknownRatings: .allow)

    @Test("an Owner's migrated ceiling keeps today's surfaces, still sends atlas its policy, and is held at the title")
    func lenientCeilingKeepsSurfaces() async throws {
        let scope = AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 12, unknownRatings: .allow))
        let discovery = PolicyGatedDiscovery(base: MockDiscovery(), policy: scope)
        #expect(!discovery.restrictsToEligible)
        #expect(try await discovery.trending(.movie, .week, page: 1).items.count == 3)
        #expect(try await discovery.person(TMDBID(5)).filmography.count == 4)
        #expect(try await discovery.detail(MediaIdentifier(1, .movie)).related.count == 3)
        #expect(try await discovery.homeRows().isEmpty == false)
        #expect(scope.current.queryItems.map { "\($0.name)=\($0.value ?? "")" }
            == ["maximumAge=12", "unknownRatings=allow"], "atlas still filters before it pages")

        let other = AddonManifest(id: "com.example.catalog", name: "Other", version: "1", resources: ["catalog"],
                                  types: ["movie"], catalogs: [])
        let base = URL(string: "https://addon.example/manifest.json")!
        #expect(AddonCatalogProvider.client(for: other, at: base, http: TitleServer(ages: [:]), policy: scope) != nil)

        // The whole graph: the recommendation tiers run, the kept billboard is read, and the title is still gated.
        let (model, _) = app()
        model.household.activate(session("owner-ceiling", mode: .owner, policy: lenientCeiling,
                                         controls: model.parentalControls))
        #expect(!model.discovery.restrictsToEligible)
        #expect(try await model.reco.youMightAlsoLike(seeds: [MediaIdentifier(1, .movie)]).isEmpty == false)
        #expect(await model.contentPolicyDecision(MediaIdentifier(1, .movie)).allows)
        #expect(await model.contentPolicyDecision(MediaIdentifier(2, .movie)).blocked, "16 is over a ceiling of 12")
    }

    @Test("the kept billboard is skipped only under a fail-closed policy")
    func keptBillboardFollowsFailClosed() throws {
        let (model, _) = app()
        let defaults = AppEnvironment.current.defaultsSuite
        let key = "den.featured.v4.fresh.home"
        let slide = KeptSlide(MediaItem(identifier: MediaIdentifier(99, .movie), title: "Kept", overview: "",
                                        posterPath: "/p.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil))
        defaults.set(try JSONEncoder().encode([slide]), forKey: key)
        defer { defaults.removeObject(forKey: key) }
        let ranking = FeaturedRanking(surface: .home, app: model)

        model.household.activate(session("owner-ceiling", mode: .owner, policy: lenientCeiling,
                                         controls: model.parentalControls))
        #expect(ranking.hasKept && ranking.kept().items.map(\.title) == ["Kept"])
        model.household.activate(kidSession(controls: model.parentalControls))
        #expect(!ranking.hasKept && ranking.kept().items.isEmpty)
    }

    // MARK: Per-Kid title approvals (profiles-v1 §5.1)

    @Test("an Owner-approved title is admitted for that Kid only, and only that title")
    func approvalAdmitsOneTitleForOneKid() async {
        let (model, _) = app()
        let over = MediaIdentifier(2, .movie), unrated = MediaIdentifier(3, .movie)

        let kidA = kidSession(controls: model.parentalControls)
        kidA.titleApprovals = { [over] in [over] }
        model.household.activate(kidA)
        #expect(await model.contentPolicyDecision(over).allows, "approved: lifts the ceiling for this title")
        #expect(await model.contentPolicyDecision(unrated).blocked, "another title is still held to the policy")
        #expect(await model.contentPolicyDecision(MediaIdentifier(1, .movie)).allows)

        let kidB = session("kid-b", mode: .kid, policy: kidPolicy, capabilities: .persistentKid,
                           controls: model.parentalControls)
        kidB.titleApprovals = { [] }
        model.household.activate(kidB)
        #expect(await model.contentPolicyDecision(over).blocked, "another Kid's approval does not reach this Kid")

        let visitor = session("visitor", mode: .visitor, policy: kidPolicy, capabilities: .visitor,
                              controls: model.parentalControls)
        model.household.activate(visitor)
        #expect(await model.contentPolicyDecision(over).blocked, "nor a Visitor inheriting the policy")
    }

    @Test("an approval lifts the unknown-rating rule too, with no atlas at all")
    func approvalLiftsUnknownRatings() async {
        let model = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let id = MediaIdentifier(3, .movie)
        let kid = kidSession(controls: model.parentalControls)
        kid.titleApprovals = { [id] in [id] }
        model.household.activate(kid)
        #expect(model.atlas == nil)
        #expect(await model.contentPolicyDecision(id).allows)
        #expect(await model.contentPolicyDecision(MediaIdentifier(4, .movie)).blocked)
    }

    // MARK: The decision

    @Test("an unbounded Kid still asks Atlas for its audience veto while non-Kid and exact approval stay fast")
    func unboundedKidStillRequiresAudienceEligibility() async {
        let open = ProfileContentPolicy(maximumAge: nil, unknownRatings: .allow)
        let (model, server) = app(ages: [1: 7, 2: 7, 3: nil, 4: 7],
                                  eligible: [1: false, 2: true, 3: true])

        model.household.activate(session("open-owner", mode: .owner, policy: open,
                                         controls: model.parentalControls))
        #expect(await model.contentPolicyDecision(MediaIdentifier(1, .movie)).allows)
        #expect(server.queries.isEmpty, "an unrestricted non-Kid keeps the no-I/O fast path")

        let approved = kidSession(open, controls: model.parentalControls)
        approved.titleApprovals = { [MediaIdentifier(1, .movie)] }
        model.household.activate(approved)
        #expect(await model.contentPolicyDecision(MediaIdentifier(1, .movie)).allows)
        #expect(server.queries.isEmpty, "an authenticated exact-title approval remains the deliberate bypass")

        model.household.activate(session("open-kid", mode: .kid, policy: open,
                                         capabilities: .persistentKid, controls: model.parentalControls))
        #expect(await model.contentPolicyDecision(MediaIdentifier(1, .movie)).blocked,
                "Atlas's Kid-sensitive-content veto beats a harmless numeric age")
        #expect(await model.contentPolicyDecision(MediaIdentifier(2, .movie)).allows,
                "a harmless rated title remains available")
        #expect(await model.contentPolicyDecision(MediaIdentifier(3, .movie)).allows,
                "Atlas may admit an unrated title made for children")
        #expect(await model.contentPolicyDecision(MediaIdentifier(4, .movie)).allows,
                "an old Atlas without eligible keeps the documented numeric fallback")
        #expect(await model.contentPolicyDecision(MediaIdentifier(5, .movie)).allows,
                "missing evidence still follows the policy's compatibility rule")

        #expect(server.queries.count == 5)
        #expect(server.queries.allSatisfy {
            $0.contains("unknownRatings=allow") && $0.contains("kidAudience=child-or-teen")
                && !$0.contains("maximumAge=")
        }, "every unapproved direct title asks Atlas under the complete Kid policy")
    }

    /// The rows of DenLibraryClient's `KidAdmissionMatrixTests`, decided here by `contentPolicyDecision` on a Kid
    /// session carrying the presentation resolver as `AppModel` installs it, so the TV and iPhone answer alike.
    /// Atlas answers ids 1-6 and is unavailable for 7.
    @Test("a Kid's admission matrix matches the shared ladder; the Owner PIN's answer is an approval")
    func kidAdmissionMatrix() async {
        struct Row {
            let title: Int, approved: Bool, unknown: ProfileContentPolicy.UnknownRatings, admits: Bool
        }
        let rows = [
            Row(title: 1, approved: false, unknown: .block, admits: true),
            Row(title: 2, approved: false, unknown: .block, admits: false),
            Row(title: 3, approved: false, unknown: .block, admits: false),
            Row(title: 4, approved: false, unknown: .block, admits: true),
            Row(title: 5, approved: false, unknown: .block, admits: false),
            Row(title: 5, approved: false, unknown: .allow, admits: true),
            Row(title: 6, approved: false, unknown: .block, admits: false),
            Row(title: 6, approved: false, unknown: .allow, admits: true),
            Row(title: 7, approved: false, unknown: .block, admits: false),
            Row(title: 7, approved: false, unknown: .allow, admits: true),
            Row(title: 2, approved: true, unknown: .block, admits: true),
            Row(title: 7, approved: true, unknown: .block, admits: true),
        ]
        for row in rows {
            let (title, approved, unknown, admits) = (row.title, row.approved, row.unknown, row.admits)
            let (model, _) = app(ages: [1: 7, 2: 16, 3: 7, 4: nil, 5: nil, 6: 7],
                                 eligible: [1: true, 2: false, 3: false, 4: true])
            let id = MediaIdentifier(title, .movie)
            let kid = kidSession(ProfileContentPolicy(maximumAge: 12, unknownRatings: unknown),
                                 controls: model.parentalControls)
            kid.installPresentationResolver(PairedTitleMetadataResolver(maturity: { [weak model] id, _ in
                await model?.atlas?.maturityEvidence(for: id)
            }))
            _ = kid.replaceTitleApprovals(approved ? [id] : [])
            model.household.activate(kid)
            #expect(await model.contentPolicyDecision(id).allows == admits,
                    "title \(title) approved=\(approved) unknown=\(unknown.rawValue)")
            #expect(kid.library.permitsPresentation(id) == admits)
        }

        // The Owner PIN on a blocked title writes an Owner approval (`AppModel.approveBlockedTitle`), which the
        // household sync reads back into the Kid's approvals: the play and the Kid's rows admit it, and a profile
        // change does not take it back.
        let (model, _) = app(ages: [2: 16], eligible: [2: false])
        let over = MediaIdentifier(2, .movie)
        let kid = kidSession(ProfileContentPolicy(maximumAge: 12, unknownRatings: .block),
                             controls: model.parentalControls)
        kid.installPresentationResolver(PairedTitleMetadataResolver(maturity: { [weak model] id, _ in
            await model?.atlas?.maturityEvidence(for: id)
        }))
        model.household.activate(kid)
        #expect(await model.contentPolicyDecision(over).blocked)
        _ = kid.replaceTitleApprovals([over])
        #expect(await model.contentPolicyDecision(over).allows)
        #expect(kid.library.permitsPresentation(over), "an approval admits the title to the Kid's rows too")
        model.parentalControls.relockSettings()
        #expect(await model.contentPolicyDecision(over).allows)
    }

    @Test("vetoing Atlas replacement retires admission and A→B→A recovers after ignored cancellation")
    func unboundedKidDropsReplacedProviderCompletion() async {
        let id = MediaIdentifier(1, .movie)
        let approved = MediaIdentifier(2, .movie)
        let previouslyAdmitted = MediaIdentifier(3, .movie)
        let model = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let old = SuspendedTitleServer()
        let oldAtlas = AtlasIndex(httpClient: old, baseURL: URL(string: "https://old-atlas.example")!,
                                  policy: model.atlasPolicy)
        model.useAtlas(oldAtlas)
        let kid = kidSession(ProfileContentPolicy(maximumAge: nil, unknownRatings: .allow),
                             controls: model.parentalControls)
        kid.installPresentationResolver(PairedTitleMetadataResolver(maturity: { [weak model] id, _ in
            await model?.atlas?.maturityEvidence(for: id)
        }))
        _ = kid.replaceTitleApprovals([approved])
        model.household.activate(kid)
        var cacheReopens = 0
        kid.onPresentationCacheAuthorityChanged = { cacheReopens += 1 }
        let approvedLease = await kid.presentationLease(for: approved)
        let oldCacheScope = kid.presentationCacheScope
        #expect(await model.contentPolicyDecision(previouslyAdmitted).allows)
        #expect(kid.library.permitsPresentation(previouslyAdmitted))

        let pending = Task { @MainActor in await model.contentPolicyDecision(id) }
        await old.waitUntilTitleStarted()
        let current = TitleServer(ages: [1: 7], eligible: [1: false])
        model.useAtlas(AtlasIndex(httpClient: current, baseURL: URL(string: "https://current-atlas.example")!,
                                  policy: model.atlasPolicy))
        #expect(!kid.library.permitsPresentation(previouslyAdmitted),
                "replacement synchronously retires old provider admissions")
        #expect(kid.library.permitsPresentation(approved), "exact approval stays admitted across provider replacement")
        #expect(approvedLease.map(kid.library.permitsPresentation) == true,
                "provider-independent exact approval retains its action lease")
        #expect(kid.presentationCacheScope != oldCacheScope, "saved presentation is provider-generation scoped")
        old.releaseTitle()

        let stale = await pending.value
        #expect(!stale.isCurrent && !stale.allows,
                "an answer from the withdrawn provider cannot authorize a retained action")
        #expect(!kid.library.permitsPresentation(id), "the ignored-cancellation completion published no admission")
        #expect((await model.contentPolicyDecision(id)).blocked, "the replacement provider's veto is authoritative")
        #expect(!kid.library.permitsPresentation(id))
        #expect(current.titleQueries == 1)

        let vetoCacheScope = kid.presentationCacheScope
        model.useAtlas(oldAtlas)
        #expect(kid.presentationCacheScope != vetoCacheScope, "A→B→A is a fresh provider generation")
        #expect(await model.contentPolicyDecision(id).allows, "a fresh A-generation request recovers")
        #expect(kid.library.permitsPresentation(id))
        #expect(old.titleQueries == 3, "the original completion is not reused as A→B→A authority")
        #expect(cacheReopens == 2)
        #expect(await model.contentPolicyDecision(approved).allows, "exact approval remains a no-I/O override")
        #expect(old.titleQueries == 3)
    }

    @Test("atlas's answer decides: over the ceiling and unrated are refused, in-band is allowed")
    func decisionOnEvidence() {
        let known = { (age: Int?) in AtlasTitleMaturity(minimumAge: age, ratings: []) }
        let id = MediaIdentifier(1, .movie)
        #expect(!kidPolicy.blocks(id, evidence: known(7)))
        #expect(kidPolicy.blocks(id, evidence: known(8)))
        #expect(kidPolicy.blocks(id, evidence: known(nil)), "unrated is refused when unknown ratings block")
        let lenient = ProfileContentPolicy(maximumAge: 12, unknownRatings: .allow)
        #expect(!lenient.blocks(id, evidence: known(nil)))
        #expect(lenient.blocks(id, evidence: known(13)))
    }

    @Test("an atlas that cannot answer is unknown maturity, decided by the policy's unknownRatings")
    func noEvidenceIsUnknown() {
        let id = MediaIdentifier(1, .movie)
        let lenient = ProfileContentPolicy(maximumAge: 12, unknownRatings: .allow)
        #expect(!lenient.blocks(id, evidence: nil), "`allow` admits what it cannot check")
        #expect(kidPolicy.blocks(id, evidence: nil), "`block` refuses it")
        let unlocked = ProfileContentPolicy(maximumAge: 7, unknownRatings: .block, allowedTitles: [id])
        #expect(!unlocked.blocks(id, evidence: nil), "a PIN-unlocked title stays unlocked")
        let open = ProfileContentPolicy(maximumAge: nil, unknownRatings: .allow)
        #expect(!open.blocks(id, evidence: nil), "no policy, nothing to ask")
    }

    @Test("content decisions expose only bounded reason classes to every diagnostics sink")
    func decisionDiagnosticsAreContentFree() async {
        let privateApproved = MediaIdentifier(876_541, .movie)
        let privateAgeBlocked = MediaIdentifier(876_542, .movie)
        let privateAudienceBlocked = MediaIdentifier(876_543, .movie)
        let privateUnavailable = MediaIdentifier(876_544, .movie)
        let diagnostics = PolicyDiagnosticsCapture()
        let remote = PolicyDiagnosticsCapture()
        let ring = RingBufferSink(capacity: 10)
        let log = DenLog(sinks: [diagnostics, ring, remote], minLevel: .debug)
        let server = TitleServer(
            ages: [privateAgeBlocked.id.rawValue: 16, privateAudienceBlocked.id.rawValue: 7],
            eligible: [privateAudienceBlocked.id.rawValue: false]
        )
        let model = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        model.atlas = AtlasIndex(httpClient: server, baseURL: URL(string: "https://atlas.example")!,
                                 policy: model.atlasPolicy, diagnostics: log)
        let kid = kidSession(controls: model.parentalControls)
        kid.titleApprovals = { Set([privateApproved]) }
        model.household.activate(kid)
        #expect(await model.contentPolicyDecision(privateApproved, diagnostics: log).allows)
        #expect(await model.contentPolicyDecision(privateAgeBlocked, diagnostics: log).blocked)
        #expect(await model.contentPolicyDecision(privateAudienceBlocked, diagnostics: log).blocked)
        #expect(await model.contentPolicyDecision(privateUnavailable, diagnostics: log).blocked)
        log.flush()

        let expected = [
            "profile content policy: blocked reason=age_ceiling",
            "profile content policy: blocked reason=audience",
            "atlas maturity evidence: unavailable",
            "profile content policy: evidence_unavailable outcome=blocked",
        ]
        #expect(diagnostics.messages == expected)
        #expect(remote.messages == expected)
        #expect(ring.snapshot().map(\.message) == expected)
        let joined = expected.joined(separator: "\n")
        for privateValue in ["876541", "876542", "876543", "876544", "Owner approval", "maximum age", "16", "7"] {
            #expect(!joined.contains(privateValue))
        }
    }

    // MARK: Every boundary refuses

    @Test("Detail, Sources, Play, remote play, assistant and trailers all stop on the one decision")
    func decisionBoundaries() async {
        let (model, server) = app()
        model.household.activate(kidSession(controls: model.parentalControls))
        let inBand = MediaIdentifier(1, .movie), over = MediaIdentifier(2, .movie)
        let unrated = MediaIdentifier(3, .movie), outage = MediaIdentifier(4, .movie)

        #expect(await model.contentPolicyDecision(inBand).allows)
        #expect(await model.contentPolicyDecision(over).blocked)
        #expect(await model.contentPolicyDecision(unrated).blocked)
        #expect(await model.contentPolicyDecision(outage).blocked, "atlas down is unknown maturity, which Kid blocks")
        #expect(await model.parentalBlocks(over))
        #expect(!(await model.parentalBlocks(inBand)))

        // Play on TV from a linked device resolves no route for a refused title.
        let push = PlayPush(tmdbId: 2, mediaType: .movie, title: "Over", season: nil, episode: nil)
        #expect(await model.remotePlayRoute(for: push) == nil)

        // Direct reads carry the whole Kid policy. Atlas's `eligible` answer includes audience and veto evidence
        // that minimumAge cannot represent; omitting kidAudience here would silently weaken the final gate.
        let titleQueries = server.queries.filter { $0.contains("maximumAge=7") }
        #expect(!titleQueries.isEmpty)
        #expect(titleQueries.allSatisfy { $0.contains("kidAudience=child") })
    }

    @Test("no dataset addon is unknown maturity: Kid is refused, an Owner with a lenient ceiling is admitted")
    func noAtlasAtAll() async {
        let model = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let id = MediaIdentifier(1, .movie)
        #expect(model.atlas == nil)
        let owner = session("owner-ceiling", mode: .owner,
                            policy: ProfileContentPolicy(maximumAge: 12, unknownRatings: .allow),
                            controls: model.parentalControls)
        model.household.activate(owner)
        #expect(await model.contentPolicyDecision(id).allows, "Owner keeps today's fail-open unknown rating")
        model.household.activate(kidSession(controls: model.parentalControls))
        #expect(await model.contentPolicyDecision(id).blocked, "Kid stays fail-closed")
    }

    @Test("atlas down: an Owner's ceiling admits what it cannot check, Kid refuses it")
    func atlasDownFollowsUnknownRatings() async {
        let (model, _) = app(ages: [:])
        let id = MediaIdentifier(1, .movie)
        model.household.activate(session("owner-ceiling", mode: .owner,
            policy: ProfileContentPolicy(maximumAge: 12, unknownRatings: .allow), controls: model.parentalControls))
        #expect(await model.contentPolicyDecision(id).allows)
        model.household.activate(kidSession(controls: model.parentalControls))
        #expect(await model.contentPolicyDecision(id).blocked)
    }

    @Test("the router's gate, wired as the app wires it, holds a refused play, trailer, next episode and deep link")
    func routerBoundaries() async throws {
        let (model, _) = app()
        model.household.activate(kidSession(controls: model.parentalControls))
        let router = Router()
        router.parentalGate = { [model] id in await model.parentalBlocks(id) }
        let over = MediaIdentifier(2, .movie), inBand = MediaIdentifier(1, .movie)
        let url = URL(string: "https://a/1")!

        router.play(PlayRoute(candidates: [url], mediaID: over))
        await router.gateCheck?.value
        #expect(router.playRoute == nil && router.blockedPlay?.mediaID == over, "Play is held for the PIN")
        router.cancelBlockedPlay()

        router.play(PlayRoute(candidates: [url], title: "Trailer", contentPolicyID: over))
        await router.gateCheck?.value
        #expect(router.playRoute == nil && router.blockedPlay != nil, "a refused title's trailer does not play")
        router.cancelBlockedPlay()

        router.queueAutoAdvance(PlayRoute(candidates: [url], mediaID: over, isAutoAdvance: true))
        router.advanceIfPending()
        await router.gateCheck?.value
        #expect(router.playRoute == nil && router.blockedPlay != nil, "binge-next stops at the same decision")
        router.cancelBlockedPlay()

        #expect(router.handle(URL(string: "den://media/movie/2")!))
        await router.gateCheck?.value
        #expect(router.homePath.isEmpty, "a deep link to a refused title opens nothing yet")
        #expect(router.blockedOpen?.id == over, "but it is held for the blocked prompt, not dropped")
        router.cancelBlockedOpen()
        #expect(router.blockedOpen == nil && router.homePath.isEmpty, "Cancel drops it")

        #expect(router.handle(URL(string: "den://sources/movie/2")!))
        await router.gateCheck?.value
        #expect(router.blockedOpen?.id == over)
        router.resumeBlockedOpen()
        #expect(router.blockedOpen == nil && router.homePath.count == 1, "Unlock opens what was held")

        // A refused open from a linked device is held the same way.
        router.holdBlockedOpen(over) {}
        #expect(router.blockedOpen?.id == over)
        router.prepareForProfileSwitch()
        #expect(router.blockedOpen == nil, "a profile switch clears it")

        router.play(PlayRoute(candidates: [url], mediaID: inBand))
        await router.gateCheck?.value
        #expect(router.playRoute?.mediaID == inBand, "an eligible title plays")
    }

    @Test("a Kid cannot manage the Owner-bound download queue")
    func downloadsAreOwnerOnly() {
        let (model, _) = app()
        #expect(model.canManageDownloads)
        model.household.activate(kidSession(controls: model.parentalControls))
        #expect(!model.canManageDownloads)
    }

    // MARK: Caches across a switch

    @Test("the billboard a restricted profile opens on is never the one Owner kept")
    func keptBillboardIsNotReplayedToKid() throws {
        let (model, _) = app()
        let defaults = AppEnvironment.current.defaultsSuite
        let key = "den.featured.v4.fresh.home"
        let slide = KeptSlide(MediaItem(identifier: MediaIdentifier(99, .movie), title: "Adult", overview: "",
                                        posterPath: "/p.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil))
        defaults.set(try JSONEncoder().encode([slide]), forKey: key)
        defer { defaults.removeObject(forKey: key) }

        let ranking = FeaturedRanking(surface: .home, app: model)
        #expect(ranking.hasKept)
        #expect(ranking.kept().items.map(\.title) == ["Adult"], "Owner opens on what it kept")

        model.household.activate(kidSession(controls: model.parentalControls))
        #expect(!ranking.hasKept)
        #expect(ranking.kept().items.isEmpty, "Kid never opens on Owner's slides")
        #expect(defaults.data(forKey: key) != nil, "and does not erase them for Owner")
    }

    @Test("the catalogue rows of an addon that cannot honour the policy are left out for a restricted profile")
    func nonAtlasCatalogsAreSkipped() throws {
        let http = TitleServer(ages: [:])
        let base = URL(string: "https://addon.example/manifest.json")!
        let other = AddonManifest(id: "com.example.catalog", name: "Other", version: "1", resources: ["catalog"],
                                  types: ["movie"], catalogs: [])
        let atlas = AddonManifest(id: "com.den.atlas", name: "Atlas", version: "1", resources: ["catalog"],
                                  types: ["movie"], catalogs: [])
        let restricted = AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block))
        #expect(AddonCatalogProvider.client(for: other, at: base, http: http, policy: restricted) == nil)
        #expect(AddonCatalogProvider.client(for: atlas, at: base, http: http, policy: restricted) != nil)
        #expect(AddonCatalogProvider.client(for: other, at: base, http: http, policy: AtlasPolicyScope()) != nil,
                "Owner keeps every addon")
    }

    @Test("a declared capability list decides which catalogs honour the policy (capabilities-v1)")
    func declaredDatasetCapabilityDecides() throws {
        let http = TitleServer(ages: [:])
        let base = URL(string: "https://addon.example/manifest.json")!
        func manifest(_ id: String, _ capabilities: Set<String>) -> AddonManifest {
            AddonManifest(id: id, name: id, version: "1", resources: ["catalog"], types: ["movie"],
                          capabilities: capabilities)
        }
        let restricted = AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block))
        #expect(AddonCatalogProvider.client(for: manifest("com.den.atlas", ["dataset"]), at: base, http: http,
                                            policy: restricted) != nil, "atlas's own list keeps its rows")
        #expect(AddonCatalogProvider.client(for: manifest("com.den.atlas", []), at: base, http: http,
                                            policy: restricted) == nil, "without the dataset it cannot honour it")
        #expect(AddonCatalogProvider.client(for: manifest("com.den.hearth", ["playbackSessions"]), at: base,
                                            http: http, policy: restricted) == nil)
    }

    @Test("a profile's age and audience policy is sent to atlas and never to another addon")
    func policyQueryReachesOnlyAtlas() async throws {
        let base = URL(string: "https://addon.example/manifest.json")!
        let other = AddonManifest(id: "com.example.catalog", name: "Other", version: "1",
                                  resources: ["catalog", "stream", "subtitles"], types: ["movie"], catalogs: [])
        let atlas = AddonManifest(id: "com.den.atlas", name: "Atlas", version: "1", resources: ["catalog"],
                                  types: ["movie"], catalogs: [])
        // A policy that keeps other addons (not fail-closed) but still has fields atlas filters on.
        let scope = AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 12, unknownRatings: .allow, region: "SE"))
        let policyNames = Set(scope.current.queryItems.map(\.name))
        #expect(!policyNames.isEmpty)

        let otherHTTP = TitleServer(ages: [:])
        let client = try #require(AddonCatalogProvider.client(for: other, at: base, http: otherHTTP, policy: scope))
        _ = try? await client.catalog(type: .movie, id: "top", country: "SE", skip: 20, genre: "drama")
        _ = try? await client.searchCatalog(type: .movie, id: "top", query: "film")
        _ = try? await client.streams(type: .movie, id: "tt1")
        _ = try? await client.subtitles(type: .movie, id: "tt1")
        #expect(otherHTTP.queries.count == 4)
        for query in otherHTTP.queries {
            let names = Set((URLComponents(string: "https://x/?\(query)")?.queryItems ?? []).map(\.name))
            #expect(names.isDisjoint(with: policyNames), "a non-atlas addon was sent \(query)")
        }

        let atlasHTTP = TitleServer(ages: [:])
        let atlasClient = try #require(AddonCatalogProvider.client(for: atlas, at: base, http: atlasHTTP,
                                                                   policy: scope))
        _ = try? await atlasClient.catalog(type: .movie, id: "top")
        let atlasNames = Set((URLComponents(string: "https://x/?\(atlasHTTP.queries.first ?? "")")?
            .queryItems ?? []).map(\.name))
        #expect(atlasNames == policyNames, "atlas filters before it pages")
    }

    // MARK: Helpers

    /// atlas's `/index/title/{movie|series}/{id}.json`: the minimum age per id, `null` for unrated, 503 when absent.
    final class TitleServer: HTTPClient, @unchecked Sendable {
        private let ages: [Int: Int?]
        private let eligible: [Int: Bool]
        private let lock = NSLock()
        private var asked: [String] = []
        private var titlePaths = 0
        var queries: [String] { lock.withLock { asked } }
        /// Title lookups alone: `useAtlas` also sends the new atlas its taxonomy read in the background.
        var titleQueries: Int { lock.withLock { titlePaths } }

        init(ages: [Int: Int?], eligible: [Int: Bool] = [:]) {
            self.ages = ages
            self.eligible = eligible
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await boundedData(for: request, maxBytes: .max)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            lock.withLock {
                asked.append(url.query ?? "")
                if url.path.contains("/index/title/") { titlePaths += 1 }
            }
            let id = Int(url.deletingPathExtension().lastPathComponent)
            guard let id, let age = ages[id] else {
                return (Data(), HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!)
            }
            let eligibility = eligible[id].map { #", "eligible":\#($0)"# } ?? ""
            let body = #"{"minimumAge":\#(age.map(String.init) ?? "null"),"maturityRatings":[]\#(eligibility)}"#
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }

    /// A title response that deliberately ignores task cancellation, as an old provider or transport may.
    final class SuspendedTitleServer: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var titleStarted = false
        private var titleReleased = false
        private var titleContinuation: CheckedContinuation<Void, Never>?
        private var titleQueryCount = 0
        var titleQueries: Int { lock.withLock { titleQueryCount } }

        func waitUntilTitleStarted() async {
            while !lock.withLock({ titleStarted }) { await Task.yield() }
        }

        func releaseTitle() {
            let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                titleReleased = true
                defer { titleContinuation = nil }
                return titleContinuation
            }
            continuation?.resume()
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await boundedData(for: request, maxBytes: .max)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            guard url.path.contains("/index/title/") else {
                return (Data(), HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!)
            }
            let id = Int(url.deletingPathExtension().lastPathComponent)
            lock.withLock { titleQueryCount += 1 }
            if id == 3 {
                let body = #"{"minimumAge":7,"maturityRatings":[],"eligible":true}"#
                return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                         headerFields: nil)!)
            }
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock { () -> Bool in
                    titleStarted = true
                    if titleReleased { return true }
                    titleContinuation = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
            let body = #"{"minimumAge":7,"maturityRatings":[],"eligible":true}"#
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                     headerFields: nil)!)
        }

        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }

    /// TMDB: `/search/multi` answers two movies and counts the asks; `/movie/{id}` is a detail.
    final class RecordingTMDB: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var searches: Int { lock.withLock { count } }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            let json: String
            if url.path.contains("/search/") {
                lock.withLock { count += 1 }
                json = #"{"page":1,"total_pages":1,"results":[{"media_type":"movie","id":603,"title":"The Matrix"}]}"#
            } else if let id = Int(url.lastPathComponent) {
                json = #"{"id":\#(id),"title":"T\#(id)","overview":"o","vote_average":8,"genres":[],"poster_path":"/m.jpg","release_date":"1999-03-30"}"#
            } else {
                json = "{}"
            }
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            try await data(for: request)
        }

        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }
}
