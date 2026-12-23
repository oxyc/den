import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

@MainActor
struct ProfileContentPolicyTests {
    @Test func blocksOverAgeAndUnknownUnlessOwnerAllowedTheTitle() {
        let allowed = MediaIdentifier(10, .movie)
        let other = MediaIdentifier(11, .movie)
        let policy = ProfileContentPolicy(maximumAge: 12, unknownRatings: .block, allowedTitles: [allowed])

        #expect(!policy.blocks(other, minimumAge: 12))
        #expect(policy.blocks(other, minimumAge: 13))
        #expect(policy.blocks(other, minimumAge: nil))
        #expect(!policy.blocks(allowed, minimumAge: 18), "an owner allow-list exception wins")
        #expect(!ProfileContentPolicy(maximumAge: 12, unknownRatings: .allow)
            .blocks(other, minimumAge: nil))
    }

    @Test func nilAgeCeilingStillEnforcesUnknownRatingsIndependently() {
        let title = MediaIdentifier(11, .movie)
        let failClosed = ProfileContentPolicy(maximumAge: nil, unknownRatings: .block)
        let failOpen = ProfileContentPolicy(maximumAge: nil, unknownRatings: .allow)

        #expect(!failClosed.blocks(title, minimumAge: 18), "nil means no numeric ceiling, not age zero")
        #expect(failClosed.blocks(title, minimumAge: nil))
        #expect(!failOpen.blocks(title, minimumAge: nil))
    }

    @Test func atlasDirectEligibilityWinsForAKidAndOlderAnswersFallBackToAge() {
        let title = MediaIdentifier(11, .movie)
        let policy = ProfileContentPolicy(maximumAge: 12, unknownRatings: .block)
        let lenientAge = AtlasTitleMaturity(minimumAge: 8, ratings: [], eligible: false)
        let madeForChildren = AtlasTitleMaturity(minimumAge: nil, ratings: [], eligible: true)
        let olderAtlas = AtlasTitleMaturity(minimumAge: 8, ratings: [])

        #expect(policy.blocks(title, evidence: lenientAge, atlasEligible: lenientAge.eligible),
                "Atlas's sensitive-content veto must beat a lenient rating")
        #expect(!policy.blocks(title, evidence: madeForChildren, atlasEligible: madeForChildren.eligible),
                "Atlas may admit an unrated title made for children")
        #expect(!policy.blocks(title, evidence: olderAtlas, atlasEligible: olderAtlas.eligible),
                "a pre-0.96 response keeps the numeric-age fallback")
    }

    @Test func nilAgePolicyOrderingKeepsAgeAndUnknownDimensionsIndependent() {
        let unrestricted = ProfileContentPolicy(maximumAge: nil, unknownRatings: .allow)
        let unknownBlocked = ProfileContentPolicy(maximumAge: nil, unknownRatings: .block)
        let ageRestricted = ProfileContentPolicy(maximumAge: 12, unknownRatings: .allow)
        let mixed = ProfileContentPolicy(maximumAge: 12, unknownRatings: .allow)
        let current = ProfileContentPolicy(maximumAge: nil, unknownRatings: .block)

        #expect(!ProfileContentPolicy.changeRequiresOwnerPIN(from: unrestricted, to: unknownBlocked),
                "allow → block with no age ceiling is strictly tighter")
        #expect(!ProfileContentPolicy.changeRequiresOwnerPIN(from: unrestricted, to: ageRestricted))
        #expect(ProfileContentPolicy.changeRequiresOwnerPIN(from: unknownBlocked, to: unrestricted))
        #expect(ProfileContentPolicy.changeRequiresOwnerPIN(from: current, to: mixed),
                "adding an age ceiling while failing open unknown ratings is incomparable")
        #expect(ProfileContentPolicy.changeRequiresOwnerPIN(from: ageRestricted, to: unrestricted),
                "removing an existing numeric ceiling is looser")
    }

    @Test func profileSwitchDuringResolutionDropsExternalOpenAndLatePolicyPublish() async {
        let owner = makeSession("owner")
        let kid = makeSession("kid")
        let household = HouseholdModel(activeProfile: owner)
        let decision = ProfilePolicyDecision(subject: MediaIdentifier(10, .movie), blocked: false,
                                             fence: owner.runtime.fence)
        let gate = PolicyResolutionGate()
        var opened = false
        var published = false

        let pending = Task { @MainActor in
            await gate.wait()
            decision.commit { published = true }
            return await ProfileExternalURL.open(URL(string: "https://youtube.example/watch")!,
                                                 decision: decision) { _ in
                opened = true
                return true
            }
        }
        await gate.started()
        household.activate(kid)
        gate.open()

        #expect(await pending.value == .stale)
        #expect(!opened, "a URL resolved for the old profile must never leave Den")
        #expect(!published, "the old profile's policy answer must not update Detail")
    }

    @Test func currentAllowedDecisionMayOpenExternalURL() async {
        let owner = makeSession("owner")
        _ = HouseholdModel(activeProfile: owner)
        let decision = ProfilePolicyDecision(subject: MediaIdentifier(10, .movie), blocked: false,
                                             fence: owner.runtime.fence)
        var opened = false

        let result = await ProfileExternalURL.open(URL(string: "https://youtube.example/watch")!,
                                                   decision: decision) { _ in
            opened = true
            return true
        }

        #expect(result == .opened)
        #expect(opened)
    }

    @Test func profileSwitchDuringActionResolutionDropsEveryPlaybackEntryPath() async {
        for path in ["movie play", "episode play", "season episode list play", "assistant movie route"] {
            let owner = makeSession("owner-\(path)")
            let kid = makeSession("kid-\(path)")
            let household = HouseholdModel(activeProfile: owner)
            let decision = ProfilePolicyDecision(subject: MediaIdentifier(10, .movie), blocked: false,
                                                 fence: owner.runtime.fence)
            let gate = PolicyResolutionGate()

            let pending = Task { @MainActor in
                await decision.resolved {
                    await gate.wait()
                    return path
                }
            }
            await gate.started()
            household.activate(kid)
            gate.open()

            #expect(await pending.value == nil, "\(path) must discard an old-profile resolution")
        }
    }

    @Test func exactApprovalReplacementFencesHeldLookupAndRetainedActionSelectively() async throws {
        let title = MediaIdentifier(501, .movie)
        let unrelated = MediaIdentifier(502, .movie)
        let gate = PolicyResolutionGate()
        let session = makeKidSession("kid")
        _ = HouseholdModel(activeProfile: session)
        let resolver = PairedTitleMetadataResolver(item: { id in
            await gate.wait()
            return MediaItem(identifier: id, title: "Approved", overview: "", posterPath: "/p.jpg",
                             backdropPath: nil, voteAverage: 0, releaseDate: nil)
        })
        session.installPresentationResolver(resolver)
        _ = session.replaceTitleApprovals([title, unrelated])
        let titleLease = try #require(await session.presentationLease(for: title))
        let unrelatedLease = try #require(await session.presentationLease(for: unrelated))
        let decision = ProfilePolicyDecision(subject: title, blocked: false, fence: session.runtime.fence,
                                             library: session.library, presentationLease: titleLease)
        let held = Task { await session.library.resolveDisplay?(title) }
        await gate.started()

        let beforeScope = session.presentationCacheScope
        let change = try #require(session.replaceTitleApprovals([unrelated]))
        #expect(change.changedTitles == Set([title]))
        #expect(!decision.allows, "a retained Detail action retires synchronously")
        #expect(session.library.permitsPresentation(unrelatedLease),
                "an unrelated retained title keeps its exact lease")
        #expect(session.presentationCacheScope != beforeScope)
        gate.open()
        #expect(await held.value == nil, "the held old-authority display may not publish")

        _ = session.replaceTitleApprovals([unrelated, title])
        #expect(session.presentationCacheScope == beforeScope, "the sorted exact cache authority returns after A→B→A")
        #expect(await session.presentationLease(for: title) != nil, "restoration needs no profile replacement")
    }

    // One end-to-end sequence keeps the held continuations, retained models and durable reopen causally connected.
    // swiftlint:disable:next function_body_length
    @Test func persistedTitleSurvivesHeldSearchAndDetailActionRevocationThenRecovers() async throws {
        let defaultsName = "retained-approval-host-\(UUID())"
        try await withRetiredSQLiteFixture({
            try SQLiteTestRoot(prefix: "retained-approval-host") {
                UserDefaults.standard.removePersistentDomain(forName: defaultsName)
            }
        }) { fixture in
        let root = fixture.root
        let path = root.appending(path: "library.sqlite").path
        let durable = try SQLiteLibraryStore(path: path)
        fixture.observe(durable)
        let title = MediaIdentifier(990_701, .movie)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try await durable.upsert(LibraryRecord(
            id: title, status: .watchlist, addedAt: now, title: "Stored Placeholder",
            posterPath: "/stored.jpg", voteAverage: 7, at: now
        ))
        let library = LibraryModel(store: durable)
        await library.refresh()

        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        let trackers = WatchSync([])
        let session = ProfileSession(
            identity: ProfileIdentity(rawValue: "kid-host"), mode: .kid,
            store: ExistingProfileStore(
                library: library, episodeProgress: EpisodeProgressStore(defaults: defaults),
                watchSync: trackers, pushOutbox: PushOutbox(sync: trackers, requireJournal: true)
            ),
            preferences: UserPreferences(defaults: defaults),
            contentPolicy: ProfileContentPolicy(maximumAge: 7, unknownRatings: .block),
            capabilities: .persistentKid, ownerPolicy: app.parentalControls
        )
        fixture.observe(session)
        fixture.observe(app.household)
        fixture.beforeReleasingOwners = {
            await app.household.activeProfile.retireTestFixtureWork()
            await session.retireTestFixtureWork()
        }
        let searchGate = PolicyResolutionGate()
        let resolver = PairedTitleMetadataResolver(item: { id in
            await searchGate.wait()
            return MediaItem(identifier: id, title: "Approved Reopen", overview: "",
                             posterPath: "/approved.jpg", backdropPath: nil, voteAverage: 8,
                             releaseDate: nil)
        })
        session.installPresentationResolver(resolver)
        _ = session.replaceTitleApprovals([title])
        app.household.activate(session)

        let search = SearchModel(
            discovery: PolicyGatedDiscovery(
                base: EmptyDiscovery(),
                policy: AtlasPolicyScope(.init(maximumAge: 7, unknownRatings: .block, kidAudience: .child))
            ),
            preferences: session.preferences, library: library,
            approvedTitleIDs: { resolver.explicitlyAuthorizedIdentifiers() },
            resolveApprovedTitle: { await session.presentationResolver?.resolveItem($0) }
        )
        search.query = "Approved Reopen"
        await searchGate.started()

        // DetailView asks this exact production boundary once, retains its decision through action work, and
        // commits only while its embedded profile/title lease remains current.
        let detailDecision = await app.contentPolicyDecision(title)
        #expect(detailDecision.allows)
        let actionGate = PolicyResolutionGate()
        let heldAction = Task { @MainActor in
            await detailDecision.resolved {
                await actionGate.wait()
                return "play"
            }
        }
        await actionGate.started()

        let revoked = try #require(session.replaceTitleApprovals([]))
        search.presentationAuthorityChanged(revoked)
        #expect(!detailDecision.allows, "the retained Detail action retires synchronously")
        actionGate.open()
        searchGate.open()
        #expect(await heldAction.value == nil)
        await search.searchTask?.value
        #expect(search.state.loadedValue?.contains(where: { $0.mediaIdentifier == title }) != true,
                "the held Search resolver cannot publish under revoked authority")
        #expect(await (try SQLiteLibraryStore(path: path)).item(title) != nil,
                "revoking presentation leaves the durable activity record intact")

        let restored = try #require(session.replaceTitleApprovals([title]))
        search.presentationAuthorityChanged(restored)
        await search.approvalRefreshTask?.value
        #expect(search.state.loadedValue?.contains(where: { $0.mediaIdentifier == title }) == true,
                "the retained empty Search restores the exact approved persisted title")

        let restoredDecision = await app.contentPolicyDecision(title)
        let restoredLease = try #require(await session.presentationLease(for: title))
        let item = MediaItem(identifier: title, title: "Approved Reopen", overview: "",
                             posterPath: "/approved.jpg", backdropPath: nil, voteAverage: 8,
                             releaseDate: nil)
        #expect(restoredDecision.allows)
        #expect(await library.react(item, .love, whilePresenting: restoredLease))
        let reopened = try SQLiteLibraryStore(path: path)
        fixture.observe(reopened)
        #expect(await reopened.item(title)?.reaction.value == .love,
                "the recovered action is durable after reopening the production SQLite store")
        }
    }

    @Test func identicalApprovalRefreshDoesNoAuthorityWork() async throws {
        let title = MediaIdentifier(601, .tv)
        let session = makeKidSession("kid-identical")
        _ = HouseholdModel(activeProfile: session)
        let resolver = PairedTitleMetadataResolver()
        session.installPresentationResolver(resolver)
        _ = session.replaceTitleApprovals([title])
        let revision = session.library.presentationRevision
        let lease = try #require(await session.presentationLease(for: title))
        let writeLease = session.savedPresentationWrites.lease()

        let change = try #require(session.replaceTitleApprovals([title]))

        #expect(!change.changed)
        #expect(session.library.presentationRevision == revision)
        #expect(session.library.permitsPresentation(lease))
        #expect(writeLease.isCurrent, "identical reached-head refresh does not retire saved writers")
    }

    private func makeSession(_ id: String) -> ProfileSession {
        let defaults = UserDefaults(suiteName: "profile-policy-\(UUID())")!
        let trackers = WatchSync([])
        return ProfileSession(identity: ProfileIdentity(rawValue: id), store: ExistingProfileStore(
            library: LibraryModel(store: InMemoryLibraryStore()),
            episodeProgress: EpisodeProgressStore(defaults: defaults),
            watchSync: trackers,
            pushOutbox: PushOutbox(sync: trackers, requireJournal: true)),
            preferences: UserPreferences(defaults: defaults))
    }

    private func makeKidSession(_ id: String) -> ProfileSession {
        let defaults = UserDefaults(suiteName: "profile-policy-kid-\(UUID())")!
        let trackers = WatchSync([])
        return ProfileSession(identity: ProfileIdentity(rawValue: id), mode: .kid,
                              store: ExistingProfileStore(
                                library: LibraryModel(store: InMemoryLibraryStore()),
                                episodeProgress: EpisodeProgressStore(defaults: defaults),
                                watchSync: trackers,
                                pushOutbox: PushOutbox(sync: trackers, requireJournal: true)),
                              preferences: UserPreferences(defaults: defaults),
                              contentPolicy: ProfileContentPolicy(maximumAge: 7, unknownRatings: .block),
                              capabilities: .persistentKid)
    }
}

@MainActor
private final class PolicyResolutionGate {
    private var waitContinuation: CheckedContinuation<Void, Never>?
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var didStart = false
    private var isOpen = false

    func wait() async {
        didStart = true
        startContinuation?.resume()
        startContinuation = nil
        guard !isOpen else { return }
        await withCheckedContinuation { waitContinuation = $0 }
    }

    func started() async {
        guard !didStart else { return }
        await withCheckedContinuation { startContinuation = $0 }
    }

    func open() {
        isOpen = true
        waitContinuation?.resume()
        waitContinuation = nil
    }
}
