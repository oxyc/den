import DenKit
@testable import DenLibraryClient
import Foundation
import Synchronization
import Testing

@MainActor
@Suite("Paired title metadata authority")
struct PairedTitleMetadataResolverTests {
    private let seriesID = MediaIdentifier(1396, .tv)
    private let kidPolicy = PairedTitleMetadataResolver.Policy(maximumAge: 9, unknownRatings: .block)

    @Test("unknown and over-age Kid titles never reach metadata or library display caches")
    func rejectedTitlesDoNotHydrate() async throws {
        let detailCalls = Mutex(0)
        let unknown = PairedTitleMetadataResolver(
            detail: { id in detailCalls.withLock { $0 += 1 }; return Self.detail(id) },
            maturity: { _, _ in nil }
        )
        _ = unknown.activateKid(identity: "kid-a", policy: kidPolicy, approved: [])
        #expect(await unknown.resolve(seriesID) == nil)
        #expect(detailCalls.withLock { $0 } == 0)

        let overAge = PairedTitleMetadataResolver(
            item: { id in detailCalls.withLock { $0 += 1 }; return Self.detail(id).asItem },
            maturity: { _, _ in Self.evidence(minimumAge: 16, eligible: false) }
        )
        _ = overAge.activateKid(identity: "kid-a", policy: kidPolicy, approved: [])
        let library = LibraryModel(store: InMemoryLibraryStore())
        library.resolveDisplay = { id in await overAge.resolveItem(id) }
        let bare = LibraryStateMachine.addToWatchlist(
            LibraryRecord(id: seriesID, addedAt: .now, at: .now), at: .now
        )
        try await library.store.upsert(bare)
        await library.refresh(waitForDisplay: true)

        #expect(await library.store.item(seriesID)?.title.isEmpty == true)
        #expect(await library.store.item(seriesID)?.posterPath == nil)
        #expect(detailCalls.withLock { $0 } == 0)
    }

    @Test("a fresh exact approval permits metadata and an offline lookup preserves the authorized cache")
    func approvalAndOfflineCache() async throws {
        let online = Mutex(true)
        let maturityCalls = Mutex(0)
        let resolver = PairedTitleMetadataResolver(
            detail: { id in online.withLock { $0 } ? Self.detail(id) : nil },
            maturity: { _, _ in maturityCalls.withLock { $0 += 1 }; return nil }
        )
        let scope = resolver.activateKid(identity: "kid-a", policy: kidPolicy, approved: [seriesID])
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "phone")
        try await model.authorizeMetadata(scope: scope)
        let detail = try #require(await resolver.resolve(seriesID))
        try await model.note(detail)
        _ = try await model.record(series: detail.asItem, season: 1, episode: 1, progress: 0.4)
        #expect(maturityCalls.withLock { $0 } == 0, "an exact Owner approval bypasses maturity evidence")

        online.withLock { $0 = false }
        #expect(await resolver.resolve(seriesID) == nil)
        let projected = await model.continueWatching(library: [])
        #expect(projected.first?.series.title == "Breaking Bad")
        #expect(projected.first?.series.posterPath == "/1396.jpg")
    }

    @Test("fresh in-policy Atlas evidence admits a non-approved title before metadata is requested")
    func atlasEvidenceAdmitsTitle() async throws {
        let order = Mutex<[String]>([])
        let resolver = PairedTitleMetadataResolver(
            detail: { id in order.withLock { $0.append("detail") }; return Self.detail(id) },
            maturity: { _, policy in
                order.withLock {
                    $0.append("maturity:\(policy.maximumAge ?? -1):\(policy.kidAudience?.rawValue ?? "-")")
                }
                return Self.evidence(minimumAge: 7, eligible: true)
            }
        )
        let scope = resolver.activateKid(identity: "kid-a", policy: kidPolicy, approved: [])
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "phone")
        try await model.authorizeMetadata(scope: scope)
        let detail = try #require(await resolver.resolve(seriesID))
        try await model.note(detail)
        _ = try await model.record(series: detail.asItem, season: 1, episode: 1, progress: 0.4)

        #expect(order.withLock { $0 } == ["maturity:9:child", "detail"])
        #expect(await model.continueWatching(library: []).first?.series.posterPath == "/1396.jpg")
    }

    @Test("Kid role captures the canonical Atlas audience and separates policy cache scopes")
    func kidAudienceMappingAndScopeIdentity() async {
        let observed = Mutex<[AtlasAccessPolicy.KidAudience?]>([])
        let queries = Mutex<[[String]]>([])
        let resolver = PairedTitleMetadataResolver(maturity: { _, policy in
            observed.withLock { $0.append(policy.kidAudience) }
            queries.withLock {
                $0.append(policy.atlasAccessPolicy.queryItems.map { "\($0.name)=\($0.value ?? "")" })
            }
            return Self.evidence(minimumAge: 7, eligible: true)
        })
        let child = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 11, unknownRatings: .block), approved: []
        )
        #expect(await resolver.authorizes(seriesID))
        let teen = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 12, unknownRatings: .block), approved: []
        )
        #expect(await resolver.authorizes(seriesID))
        let unbounded = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: nil, unknownRatings: .block), approved: []
        )
        #expect(await resolver.authorizes(seriesID))

        #expect(observed.withLock { $0 } == [.child, .childOrTeen, .childOrTeen])
        #expect(queries.withLock { $0 } == [
            ["maximumAge=11", "unknownRatings=block", "kidAudience=child"],
            ["maximumAge=12", "unknownRatings=block", "kidAudience=child-or-teen"],
            ["unknownRatings=block", "kidAudience=child-or-teen"],
        ])
        #expect(child != teen && teen != unbounded,
                "age and audience generations must not share retained authorization")
    }

    @Test("a Visitor keeps the Owner's numeric policy but gets no Kid audience gate")
    func visitorHasNoAudienceGate() async {
        let observed = Mutex<[AtlasAccessPolicy.KidAudience?]>([])
        let queries = Mutex<[[String]]>([])
        let resolver = PairedTitleMetadataResolver(maturity: { _, policy in
            observed.withLock { $0.append(policy.kidAudience) }
            queries.withLock {
                $0.append(policy.atlasAccessPolicy.queryItems.map { "\($0.name)=\($0.value ?? "")" })
            }
            return Self.evidence(minimumAge: 7, eligible: true)
        })
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 12, unknownRatings: .block)
        let visitor = resolver.activateKid(identity: "visitor", policy: policy, approved: [], gatesAudience: false)
        #expect(await resolver.authorizes(seriesID))
        let kid = resolver.activateKid(identity: "visitor", policy: policy, approved: [])
        #expect(await resolver.authorizes(seriesID))

        #expect(observed.withLock { $0 } == [nil, .childOrTeen])
        #expect(queries.withLock { $0 } == [
            ["maximumAge=12", "unknownRatings=block"],
            ["maximumAge=12", "unknownRatings=block", "kidAudience=child-or-teen"],
        ])
        #expect(visitor != kid, "the audience gate is part of the scope identity")
    }

    @Test("discovery lists under the authority's policy: a Kid's eligible titles, everything for an adult")
    func discoveryPolicyFollowsAuthority() {
        let resolver = PairedTitleMetadataResolver()
        #expect(resolver.discoveryPolicy == nil)

        _ = resolver.activateKid(identity: "kid", policy: kidPolicy, approved: [seriesID])
        #expect(resolver.discoveryPolicy == AtlasAccessPolicy(maximumAge: 9, unknownRatings: .block, kidAudience: .child))
        #expect(resolver.discoveryPolicy.map(DiscoveryAccess.init) == .eligibleOnly)

        // A Kid whose policy admits unrated titles still browses only what atlas has audience evidence for.
        _ = resolver.activateKid(identity: "kid", policy: .init(maximumAge: 15, unknownRatings: .allow), approved: [])
        #expect(resolver.discoveryPolicy.map(DiscoveryAccess.init) == .eligibleOnly)

        _ = resolver.activateUnrestricted(identity: "owner")
        #expect(resolver.discoveryPolicy == .unrestricted)
        #expect(resolver.discoveryPolicy.map(DiscoveryAccess.init) == .everything)

        // The legacy ceiling stops a title where it opens and plays, not in the lists (as on the TV).
        _ = resolver.activateLegacy(identity: "legacy", ceiling: "PG-13", region: "FI")
        #expect(resolver.discoveryPolicy.map(DiscoveryAccess.init) == .everything)

        // A Visitor under an Owner policy that admits unrated titles is held to it where titles open, not here.
        _ = resolver.activateKid(identity: "visitor", policy: .init(maximumAge: 12, unknownRatings: .allow),
                                 approved: [], gatesAudience: false)
        #expect(resolver.discoveryPolicy.map(DiscoveryAccess.init) == .everything)

        resolver.deactivate()
        #expect(resolver.discoveryPolicy == nil)
    }

    @Test("complete Atlas eligibility owns Kid veto, unrated, outage and recovery decisions")
    func completeAtlasEligibilityMatrix() async {
        let answer = Mutex<AtlasTitleMaturity?>(nil)
        let resolver = PairedTitleMetadataResolver(maturity: { _, _ in answer.withLock { $0 } })
        _ = resolver.activateKid(identity: "kid", policy: kidPolicy, approved: [])

        answer.withLock { $0 = AtlasTitleMaturity(minimumAge: 7, ratings: [], eligible: true) }
        #expect(await resolver.authorizes(seriesID), "an in-band made-for-child answer is admitted")
        answer.withLock { $0 = AtlasTitleMaturity(minimumAge: 7, ratings: [], eligible: false) }
        #expect(!(await resolver.authorizes(seriesID)), "an in-band sensitive-content veto is final")
        answer.withLock { $0 = AtlasTitleMaturity(minimumAge: 16, ratings: [], eligible: false) }
        #expect(!(await resolver.authorizes(seriesID)), "an over-age answer is refused")
        answer.withLock { $0 = AtlasTitleMaturity(minimumAge: nil, ratings: [], eligible: true) }
        #expect(await resolver.authorizes(seriesID), "Atlas may admit unrated made-for-child content")
        answer.withLock { $0 = AtlasTitleMaturity(minimumAge: nil, ratings: [], eligible: false) }
        #expect(!(await resolver.authorizes(seriesID)), "unrated non-child content remains refused")
        answer.withLock { $0 = AtlasTitleMaturity(minimumAge: 7, ratings: [], eligible: nil) }
        #expect(!(await resolver.authorizes(seriesID)),
                "an old provider's numeric age cannot stand in for Kid audience and veto evidence")
        answer.withLock { $0 = nil }
        #expect(!(await resolver.authorizes(seriesID)), "missing evidence follows the Kid fail-closed rule")
        answer.withLock { $0 = AtlasTitleMaturity(minimumAge: 7, ratings: [], eligible: true) }
        #expect(await resolver.authorizes(seriesID), "a current provider answer recovers without replacing profile")
    }

    @Test("approval removal invalidates profile-scoped rich metadata")
    func approvalRemovalPurgesCache() async throws {
        let resolver = PairedTitleMetadataResolver(detail: { Self.detail($0) })
        let allowed = resolver.activateKid(identity: "kid-a", policy: kidPolicy, approved: [seriesID])
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "phone")
        try await model.authorizeMetadata(scope: allowed)
        let detail = Self.detail(seriesID)
        try await model.note(detail)
        _ = try await model.record(series: detail.asItem, season: 1, episode: 1, progress: 0.4)

        let revoked = resolver.activateKid(identity: "kid-a", policy: kidPolicy, approved: [])
        model.invalidateMutationGeneration(for: [seriesID])
        try await model.revokeMetadata(for: [seriesID])
        try await model.authorizeMetadata(scope: revoked)
        let richFallback = LibraryRecord(
            id: seriesID, status: .inProgress, progress: 0.4, addedAt: .now,
            title: "Stale profile title", posterPath: "/stale.jpg", at: .now
        )
        var projected = await model.continueWatching(library: [richFallback])
        #expect(projected.first?.series.title == "TV #1396")
        #expect(projected.first?.series.posterPath == nil)

        // A retained player can still hold the formerly approved detail. Its progress may be saved, but it must
        // not restore title/artwork through a second path around the current Kid metadata authority.
        _ = try await model.record(series: detail.asItem, season: 1, episode: 1, progress: 0.5)
        projected = await model.continueWatching(library: [richFallback])
        #expect(projected.first?.series.title == "TV #1396")
        #expect(projected.first?.series.posterPath == nil)
    }

    @Test("a profile switch while maturity is suspended drops the result before metadata")
    func profileSwitchFencesSuspendedEvidence() async {
        let gate = MetadataGate()
        let detailCalls = Mutex(0)
        let resolver = PairedTitleMetadataResolver(
            detail: { id in detailCalls.withLock { $0 += 1 }; return Self.detail(id) },
            maturity: { _, _ in await gate.wait(); return Self.evidence(minimumAge: 7, eligible: true) }
        )
        _ = resolver.activateKid(identity: "kid-a", policy: kidPolicy, approved: [])
        let request = Task { await resolver.resolve(seriesID) }
        await gate.waitUntilEntered()
        _ = resolver.activateKid(identity: "kid-b", policy: kidPolicy, approved: [])
        await gate.release()

        #expect(await request.value == nil)
        #expect(detailCalls.withLock { $0 } == 0)
    }

    @Test("a same-title approval edit fences the resolver-to-library admission handoff")
    func exactApprovalEditFencesPresentationAdmission() async throws {
        let gate = MetadataGate()
        let resolver = PairedTitleMetadataResolver(item: { id in
            await gate.wait()
            return Self.detail(id).asItem
        })
        _ = resolver.activateKid(identity: "kid-a", policy: kidPolicy, approved: [seriesID])
        let library = LibraryModel(store: InMemoryLibraryStore())
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        resolver.present(library)

        let lookup = Task { await library.resolveDisplay?(seriesID) }
        await gate.waitUntilEntered()
        _ = resolver.activateKid(identity: "kid-a", policy: kidPolicy, approved: [])
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        await gate.release()

        #expect(await lookup.value == nil)
        #expect(!library.permitsPresentation(seriesID))
    }

    @Test("an unrelated approval edit preserves an in-flight title admission")
    func unrelatedApprovalEditPreservesPresentationAdmission() async throws {
        let gate = MetadataGate()
        let unrelated = MediaIdentifier(603, .movie)
        let resolver = PairedTitleMetadataResolver(item: { id in
            await gate.wait()
            return Self.detail(id).asItem
        })
        _ = resolver.activateKid(identity: "kid-a", policy: kidPolicy, approved: [seriesID])
        let library = LibraryModel(store: InMemoryLibraryStore())
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        resolver.present(library)

        let lookup = Task { await library.resolveDisplay?(seriesID) }
        await gate.waitUntilEntered()
        _ = resolver.activateKid(
            identity: "kid-a", policy: kidPolicy, approved: [seriesID, unrelated]
        )
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        await gate.release()

        #expect(await lookup.value?.identifier == seriesID)
        #expect(library.permitsPresentation(seriesID))
    }

    @Test("maturity provider replacement fences evidence but leaves exact approval provider-independent")
    func maturityProviderReplacementFence() async throws {
        let gate = MetadataGate()
        let approved = MediaIdentifier(603, .movie)
        let resolver = PairedTitleMetadataResolver(maturity: { _, _ in
            await gate.wait()
            return AtlasTitleMaturity(minimumAge: 7, ratings: [], eligible: true)
        })
        _ = resolver.activateKid(identity: "kid-a", policy: kidPolicy, approved: [approved])
        let originalScope = try #require(resolver.currentScope())
        let originalCacheScope = try #require(resolver.currentPresentationCacheScope())
        let pending = Task { await resolver.authorizes(seriesID) }
        await gate.waitUntilEntered()

        _ = resolver.replaceMaturityProvider(revision: 1)
        #expect(resolver.currentScope() == originalScope, "exact policy and approval leases remain current")
        #expect(resolver.currentPresentationCacheScope() != originalCacheScope,
                "provider generation participates in saved-presentation cache identity")
        await gate.release()

        #expect(!(await pending.value), "old provider evidence cannot cross the resolver admission fence")
        #expect(await resolver.authorizes(approved), "an exact Owner approval consumes no provider evidence")
    }

    nonisolated private static func detail(_ id: MediaIdentifier) -> MediaDetail {
        MediaDetail(
            identifier: id, title: "Breaking Bad", overview: "A chemistry teacher changes course.",
            tagline: nil, posterPath: "/1396.jpg", backdropPath: "/backdrop.jpg", voteAverage: 9,
            releaseDate: nil, genres: [Genre(id: 18, name: "Drama")], runtime: 48, status: "Ended",
            homepage: nil,
            seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "",
                             posterPath: nil, episodeCount: 7, airDate: nil)],
            lastEpisodeToAir: EpisodeCoord(season: 1, episode: 7)
        )
    }

    nonisolated private static func evidence(minimumAge: Int?, eligible: Bool?) -> AtlasTitleMaturity {
        AtlasTitleMaturity(minimumAge: minimumAge, ratings: [], eligible: eligible)
    }
}

private actor MetadataGate {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered = true
        let entries = entryWaiters
        entryWaiters.removeAll()
        entries.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}
