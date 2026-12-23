@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Testing
// swiftlint:disable file_length

@MainActor
private final class HeldEpisodeCollectionsBoundary {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private(set) var waiting = false
    private var holds = true

    func wait() async {
        guard holds else { return }
        waiting = true
        await withCheckedContinuation { continuations.append($0) }
    }

    func release() {
        holds = false
        waiting = false
        let current = continuations
        continuations.removeAll()
        current.forEach { $0.resume() }
    }
}

/// Holds only the first publication at its boundary; every later one passes straight through.
@MainActor
private final class FirstPublicationHold {
    private let boundary: HeldEpisodeCollectionsBoundary
    private var calls = 0

    init(_ boundary: HeldEpisodeCollectionsBoundary) { self.boundary = boundary }

    func wait() async {
        calls += 1
        if calls == 1 { await boundary.wait() }
    }
}

@MainActor
private final class EpisodePublicationActivity {
    var allowsPublication = true
}

private func makeEpisodeCommitFixture() -> (item: MediaItem, detail: MediaDetail) {
    let item = MediaItem(
        identifier: MediaIdentifier(519_304, .tv), title: "Commit race", overview: "",
        posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
    )
    return (item, MediaDetail(
        identifier: item.identifier, title: item.title, overview: "", tagline: nil,
        posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil,
        genres: [], runtime: nil, status: nil, homepage: nil, seasons: []
    ))
}

@MainActor
private func withEpisodeCollectionsStore(
    prefix: String, deviceID: String,
    operation: @MainActor (EpisodeLibraryModel) async throws -> Void
) async throws {
    try await withRetiredEpisodeFixture(prefix: prefix, deviceID: deviceID, operation: operation)
}

@MainActor
private func genuineHydrationFailure(
    model: MobileEpisodeCollectionsModel, id: MediaIdentifier
) async -> Int {
    var operations = 0
    #expect(await model.hydrateMetadataForTesting(id) {
        operations += 1
        return false
    } == false)
    return operations
}

@Suite("Mobile local episode collections")
@MainActor
struct MobileEpisodeCollectionsTests {
    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while !condition() {
            guard clock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    @Test("canceled full and incremental candidates retry without committing projection checkpoints")
    func canceledProjectionCandidatesRecover() async throws {
        try await withEpisodeCollectionsStore(
            prefix: "den-mobile-candidate", deviceID: "candidate0000001"
        ) { episodes in
        let first = MediaItem(
            identifier: MediaIdentifier(519_301, .tv), title: "First", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let second = MediaItem(
            identifier: MediaIdentifier(519_302, .tv), title: "Second", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let state = MobileAppState(testingLibrarySeed: [LibraryRecord(
            id: first.identifier, status: .watchlist, addedAt: Date(), title: first.title, at: Date()
        )], testingEpisodes: episodes)
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let model = MobileEpisodeCollectionsModel()
        _ = try await episodes.record(series: first, season: 1, episode: 1, progress: 0.25)
        await state.publishLocalEpisodeChanges(from: episodes)
        await model.refresh(state: state, library: library, context: context)

        let incrementalBoundary = HeldEpisodeCollectionsBoundary()
        model.beforeProjectionPublication = { await incrementalBoundary.wait() }
        _ = try await episodes.record(series: first, season: 1, episode: 2, progress: 0.6)
        await state.publishLocalEpisodeChanges(from: episodes)
        let incremental = Task { await model.refresh(state: state, library: library, context: context) }
        #expect(await waitUntil { incrementalBoundary.waiting })
        incremental.cancel()
        incrementalBoundary.release()
        await incremental.value
        let incrementalPublications = model.incrementalProjectionCount
        model.beforeProjectionPublication = nil
        await model.refresh(state: state, library: library, context: context)
        #expect(model.incrementalProjectionCount == incrementalPublications + 1)
        #expect(model.collections?.episodeContinue.first?.target.episode == EpisodeCoord(season: 1, episode: 2))

        let fullBoundary = HeldEpisodeCollectionsBoundary()
        model.beforeProjectionPublication = { await fullBoundary.wait() }
        await library.toggleWatchlist(second)
        _ = try await episodes.record(series: second, season: 1, episode: 1, progress: 0.5)
        await state.publishLocalEpisodeChanges(from: episodes)
        let full = Task { await model.refresh(state: state, library: library, context: context) }
        #expect(await waitUntil { fullBoundary.waiting })
        full.cancel()
        fullBoundary.release()
        await full.value
        model.beforeProjectionPublication = nil
        await model.refresh(state: state, library: library, context: context)
        #expect(model.collections?.episodeContinue.contains { $0.id == second.identifier } == true)
        }
    }

    @Test("every screen of one viewer reads one projection, and a second screen does not project again")
    func screensShareOneProjection() async throws {
        try await withEpisodeCollectionsStore(
            prefix: "den-mobile-shared", deviceID: "shared0000000001"
        ) { episodes in
        let series = MediaItem(
            identifier: MediaIdentifier(519_305, .tv), title: "Shared", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let state = MobileAppState(testingLibrarySeed: [LibraryRecord(
            id: series.identifier, status: .watchlist, addedAt: Date(), title: series.title, at: Date()
        )], testingEpisodes: episodes)
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        _ = try await episodes.record(series: series, season: 1, episode: 1, progress: 0.25)
        await state.publishLocalEpisodeChanges(from: episodes)

        let home = state.episodeCollections(for: library)
        await home.refresh(state: state, library: library, context: context)
        let browse = state.episodeCollections(for: library)
        #expect(browse === home)
        await browse.refresh(state: state, library: library, context: context)
        #expect(browse.projectionLoadCount == 1, "the second screen must read what the first projected")
        #expect(browse.collections?.episodeContinue.first?.id == series.identifier)

        // A screen of another library must neither read this viewer's rows nor take the shared projection away.
        let other = MobileAppState(testingLibrarySeed: [])
        let otherLibrary = try #require(other.library)
        let outsider = state.episodeCollections(for: otherLibrary)
        #expect(outsider !== home)
        #expect(outsider.collections == nil)
        #expect(state.episodeCollections(for: library) === home)
        }
    }

    @Test("metadata hydration retries only a joined canceled attempt and fences authority replacement")
    func metadataHydrationAttemptOwnership() async throws {
        let model = MobileEpisodeCollectionsModel()
        let id = MediaIdentifier(519_303, .tv)
        var operations = await genuineHydrationFailure(model: model, id: id)
        #expect(operations == 1, "a genuine false result must not be retried immediately")

        let canceledBoundary = HeldEpisodeCollectionsBoundary()
        var hookCalls = 0
        model.beforeMetadataHydration = {
            hookCalls += 1
            if hookCalls == 1 { await canceledBoundary.wait() }
        }
        let canceled = Task {
            await model.hydrateMetadataForTesting(id) { operations += 1; return true }
        }
        #expect(await waitUntil { canceledBoundary.waiting })
        canceled.cancel()
        let recovery = Task {
            await model.hydrateMetadataForTesting(id) { operations += 1; return true }
        }
        canceledBoundary.release()
        #expect(await canceled.value == false)
        #expect(await recovery.value)
        #expect(operations == 2, "the active joiner must run exactly one replacement after canceled work drains")

        let authorityBoundary = HeldEpisodeCollectionsBoundary()
        hookCalls = 0
        model.beforeMetadataHydration = {
            hookCalls += 1
            if hookCalls == 1 { await authorityBoundary.wait() }
        }
        let oldAuthority = Task {
            await model.hydrateMetadataForTesting(id) {
                operations += 1
                return true
            }
        }
        #expect(await waitUntil { authorityBoundary.waiting })
        model.replaceHydrationAuthorityForTesting(namespace: "replacement", authorityRevision: 2)
        let replacement = Task {
            await model.hydrateMetadataForTesting(id) {
                operations += 1
                return true
            }
        }
        #expect(await replacement.value)
        authorityBoundary.release()
        #expect(await oldAuthority.value == false)
        model.beforeMetadataHydration = nil
    }

    @Test("approval restore retries only the purged title metadata once")
    func approvalRestoreRehydratesSelectively() async throws {
        let restored = MediaItem(
            identifier: MediaIdentifier(519_305, .tv), title: "Restored", overview: "",
            posterPath: "/restored.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let unrelated = MediaIdentifier(519_306, .tv)
        let detail = MediaDetail(
            identifier: restored.identifier, title: restored.title, overview: "", tagline: nil,
            posterPath: restored.posterPath, backdropPath: nil, voteAverage: 0, releaseDate: nil,
            genres: [], runtime: nil, status: nil, homepage: nil, seasons: []
        )
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 9, unknownRatings: .block)
        let resolver = PairedTitleMetadataResolver()
        let scope = resolver.activateKid(
            identity: "kid", policy: policy, approved: [restored.identifier, unrelated]
        )
        let library = LibraryModel(store: InMemoryLibraryStore())
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let episodes = try EpisodeLibraryModel(path: ":memory:", deviceID: "restore00000001")
        try await episodes.authorizeMetadata(scope: scope)
        _ = try await episodes.record(series: restored, season: 1, episode: 1, progress: 0.4)
        try await episodes.note(detail)
        let model = MobileEpisodeCollectionsModel()
        let missing = Set([restored.identifier, unrelated])
        #expect(Set(model.hydrationCandidatesForTesting(missing, library: library)) == missing)
        model.markHydratedForTesting(missing, library: library)
        #expect(model.hydrationCandidatesForTesting(missing, library: library).isEmpty)

        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [unrelated])
        let revoked = library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        try await episodes.revokeMetadata(for: revoked.revokedTitles)
        #expect(await episodes.missingMetadataSeries().contains(restored.identifier),
                "revocation must purge the previously hydrated rich display")
        #expect(model.hydrationCandidatesForTesting(missing, library: library) == [restored.identifier],
                "the unrelated successful hydration remains attempted under its unchanged title epoch")

        _ = resolver.activateKid(
            identity: "kid", policy: policy, approved: [unrelated, restored.identifier]
        )
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        var freshHydrations = 0
        let candidates = model.hydrationCandidatesForTesting(missing, library: library)
        #expect(candidates == [restored.identifier])
        for id in candidates {
            #expect(await model.hydrateMetadataForTesting(id) {
                freshHydrations += 1
                return true
            })
        }
        model.markHydratedForTesting(Set(candidates), library: library)
        #expect(freshHydrations == 1)
        #expect(model.hydrationCandidatesForTesting(missing, library: library).isEmpty,
                "the restored authority performs no duplicate repair and no unrelated retry")
    }

    @Test("real paired refresh rehydrates one purged series after approval restoration")
    func approvalRestoreRehydratesThroughProductionPath() async throws {
        let fixture = try await MobileCommandFixture.open(
            kidSeries: true, kidSeriesTitleRecord: false
        )
        defer { fixture.close() }
        let session = try #require(fixture.state.pairedLibrarySession)
        let library = try #require(session.library)
        let episodes = try #require(session.episodes)
        let series = MediaItem(
            identifier: MobileCommandFixture.seriesID, title: "Command Series", overview: "",
            posterPath: "/series.jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil
        )
        _ = try await episodes.record(series: series, season: 1, episode: 1, progress: 0.4)
        let context = MobileContentContext(state: fixture.state, library: library)
        let model = MobileEpisodeCollectionsModel()
        #expect(library.record(series.identifier) == nil,
                "this fixture must exercise an episode-only series with no title-library revision")

        await model.refresh(state: fixture.state, library: library, context: context)
        #expect(await fixture.edge.detailRequests == 1)
        #expect(!(await episodes.missingMetadataSeries().contains(series.identifier)))

        try await fixture.replaceKidTitleApprovals([])
        await session.synchronize()
        #expect(await episodes.missingMetadataSeries().contains(series.identifier),
                "the real paired revocation path must purge cached series display metadata")
        await model.refresh(state: fixture.state, library: library, context: context)
        #expect(await fixture.edge.detailRequests == 1,
                "a denied title must not reach the metadata service after purge")
        let revokedRequestKey = model.configurationKey(state: fixture.state, library: library)
        let projectionLoads = model.projectionLoadCount
        let episodeRevision = session.episodeRevision
        let libraryRevision = library.contentRevision

        try await fixture.replaceKidTitleApprovals([series.identifier])
        await session.synchronize()
        let restoredRequestKey = model.configurationKey(state: fixture.state, library: library)
        #expect(restoredRequestKey != revokedRequestKey,
                "approval restoration must re-arm the actual SwiftUI hydration request")
        #expect(session.episodeRevision == episodeRevision)
        #expect(library.contentRevision == libraryRevision,
                "the episode-only restoration has no title projection to move")
        await model.refresh(state: fixture.state, library: library, context: context)
        #expect(await fixture.edge.detailRequests == 2,
                "the changed exact-title epoch permits exactly one fresh production hydration")
        #expect(!(await episodes.missingMetadataSeries().contains(series.identifier)))
        #expect(model.projectionLoadCount == projectionLoads,
                "hydration-only restoration must retain the unchanged aggregate projection")

        await model.refresh(state: fixture.state, library: library, context: context)
        #expect(await fixture.edge.detailRequests == 2,
                "the successful restored hydration stays attempted under the current title epoch")
        #expect(model.projectionLoadCount == projectionLoads)
    }

    @Test("identical restricted control refresh performs no episode projection rebuild")
    func identicalRestrictedRefreshKeepsEpisodeProjectionWarm() async throws {
        let fixture = try await MobileCommandFixture.open(kidTitle: true)
        defer { fixture.close() }
        let session = try #require(fixture.state.pairedLibrarySession)
        let library = try #require(session.library)
        let context = MobileContentContext(state: fixture.state, library: library)
        let model = MobileEpisodeCollectionsModel()
        await model.refresh(state: fixture.state, library: library, context: context)
        let projectionLoads = model.projectionLoadCount
        let episodeRevision = session.episodeRevision

        await session.synchronize()
        #expect(session.episodeRevision == episodeRevision,
                "a zero-change activity sync must keep the episode projection key stable")
        await model.refresh(state: fixture.state, library: library, context: context)
        #expect(model.projectionLoadCount == projectionLoads,
                "identical reached-head Kid control must not reload every Continue/history series")
    }

    @Test("episode projection commit canceled by cover retries on reactivation")
    func episodePresentationCommitRecovery() async throws {
        try await withEpisodeCollectionsStore(
            prefix: "den-mobile-episode-commit", deviceID: "commit000000001"
        ) { episodes in
        let (item, detail) = makeEpisodeCommitFixture()
        let state = MobileAppState(testingLibrarySeed: [LibraryRecord(
            id: item.identifier, status: .watchlist, addedAt: Date(), title: item.title, at: Date()
        )], testingEpisodes: episodes)
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let model = MobileEpisodePresentation()
        _ = try await episodes.record(series: item, season: 1, episode: 1, progress: 0.2)
        _ = await model.configure(
            state: state, library: library, detail: detail, context: context,
            allowsDiscovery: false, heldSelection: nil
        )

        _ = try await episodes.record(series: item, season: 1, episode: 2, progress: 0.6)
        let boundary = HeldEpisodeCollectionsBoundary()
        model.beforeProjectionCommit = { await boundary.wait() }
        let activity = EpisodePublicationActivity()
        let allowsPublication: @MainActor @Sendable () -> Bool = {
            activity.allowsPublication
        }
        let covered = Task {
            await model.configure(
                state: state, library: library, detail: detail, context: context,
                allowsDiscovery: false, heldSelection: nil,
                allowsPublication: allowsPublication
            )
        }
        #expect(await waitUntil { boundary.waiting })
        state.showPairing()
        #expect(!context.isCurrent(in: state, library: library),
                "authority replacement must retire the captured mobile presentation")
        activity.allowsPublication = false
        covered.cancel()
        boundary.release()
        #expect(await covered.value == nil, "the retired/canceled completion must not publish a selection")
        let loadsBeforeReturn = model.configurationLoadCount

        state.continueLocally()
        activity.allowsPublication = true
        model.beforeProjectionCommit = nil
        _ = await model.configure(
            state: state, library: library, detail: detail, context: context,
            allowsDiscovery: false, heldSelection: nil,
            allowsPublication: allowsPublication
        )
        #expect(model.configurationLoadCount == loadsBeforeReturn + 1)
        #expect(model.selections.contains { $0.coord == EpisodeCoord(season: 1, episode: 2) })
        }
    }
}

@MainActor
extension MobileEpisodeCollectionsTests {
    @Test("title page selects only the current series' durable Continue entry")
    // The production presentation is the regression boundary; the helper's isolated unit test cannot catch a
    // caller accidentally switching back to the aggregate row.
    // swiftlint:disable:next function_body_length
    func currentSeriesContinueSelection() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-mobile-current-series-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("episodes.sqlite").path
        let current = MediaItem(
            identifier: MediaIdentifier(519_310, .tv), title: "Current", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let other = MediaItem(
            identifier: MediaIdentifier(519_311, .tv), title: "Other", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let detail = MediaDetail(
            identifier: current.identifier, title: current.title, overview: "", tagline: nil,
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil,
            genres: [], runtime: nil, status: nil, homepage: nil,
            seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "",
                             posterPath: nil, episodeCount: 3, airDate: nil)],
            lastEpisodeToAir: EpisodeCoord(season: 1, episode: 3)
        )
        let episodes = try EpisodeLibraryModel(path: path, deviceID: "currentseries001")
        _ = try await episodes.record(
            series: current, season: 1, episode: 2, progress: 0.4,
            at: Date(timeIntervalSince1970: 100)
        )
        _ = try await episodes.record(
            series: other, season: 1, episode: 3, progress: 0.6,
            at: Date(timeIntervalSince1970: 200)
        )
        #expect(await episodes.continueWatching(library: []).first?.id == other.identifier,
                "the aggregate row must reproduce the cross-series regression")

        func selected(using projection: EpisodeLibraryModel) async throws -> EpisodeCoord? {
            let state = MobileAppState(testingLibrarySeed: [LibraryRecord(
                id: current.identifier, status: .inProgress, progress: 0.4, addedAt: Date(),
                title: current.title, at: Date()
            )], testingEpisodes: projection)
            let library = try #require(state.library)
            return await MobileEpisodePresentation().configure(
                state: state, library: library, detail: detail,
                context: MobileContentContext(state: state, library: library),
                allowsDiscovery: false, heldSelection: nil
            )
        }

        #expect(try await selected(using: episodes) == EpisodeCoord(season: 1, episode: 2))
        let reopened = try EpisodeLibraryModel(path: path, deviceID: "currentseries002")
        #expect(try await selected(using: reopened) == EpisodeCoord(season: 1, episode: 2),
                "the production caller must read the same per-series answer after durable reopen")

        #expect(try await reopened.dismissFromContinueWatching(
            current.identifier, at: Date(timeIntervalSince1970: 300)
        ))
        #expect(try await selected(using: reopened) == EpisodeCoord(season: 1, episode: 1),
                "no Continue entry means first aired, not the separately last-touched episode")
    }

    @Test("an upcoming current-series Continue entry is visible but not selectable")
    func upcomingContinueEntryIsNotSelected() async throws {
        let saturday = Date(timeIntervalSince1970: 1_793_448_000)
        let item = MediaItem(
            identifier: MediaIdentifier(519_312, .tv), title: "Waiting", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let detail = MediaDetail(
            identifier: item.identifier, title: item.title, overview: "", tagline: nil,
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil,
            genres: [], runtime: nil, status: nil, homepage: nil,
            seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "",
                             posterPath: nil, episodeCount: 2, airDate: nil)],
            lastEpisodeToAir: EpisodeCoord(season: 1, episode: 1)
        )
        let episodes = try EpisodeLibraryModel(path: ":memory:", deviceID: "upcomingseries01", now: { saturday })
        _ = try await episodes.record(
            series: item, season: 1, episode: 1, progress: 1,
            at: saturday.addingTimeInterval(-86_400)
        )
        try await episodes.note(detail)
        let airing = try JSONDecoder().decode(SeriesAiring.self, from: Data(#"""
        {
          "source":"tvmaze","status":"running","service":"Den",
          "previous":{"season":1,"episode":1,"date":"2026-10-30"},
          "next":{"season":1,"episode":2,"date":"2026-11-06"},"upcoming":[]
        }
        """#.utf8))
        #expect(await episodes.noteAiring([TMDBID(item.identifier.id.rawValue): airing], now: saturday))
        #expect(await episodes.continueEntry(for: item.identifier, library: [])?.upcoming != nil)
        let state = MobileAppState(testingLibrarySeed: [], testingEpisodes: episodes)
        let library = try #require(state.library)
        let selection = await MobileEpisodePresentation().configure(
            state: state, library: library, detail: detail,
            context: MobileContentContext(state: state, library: library),
            allowsDiscovery: false, heldSelection: nil
        )
        #expect(selection == EpisodeCoord(season: 1, episode: 1))
    }

    @Test("local episode progress reaches Continue Watching and history projections")
    // One fixture deliberately exercises stable, unrelated-library, unrelated-detail and aggregate-incremental paths.
    // swiftlint:disable:next function_body_length
    func localCollections() async throws {
        try await withEpisodeCollectionsStore(
            prefix: "den-mobile-episodes", deviceID: "mobiletest000001"
        ) { episodes in
        let series = MediaItem(
            identifier: MediaIdentifier(1396, .tv), title: "Breaking Bad", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let state = MobileAppState(
            testingLibrarySeed: [LibraryRecord(
                id: series.identifier, status: .watchlist, addedAt: Date(), title: series.title, at: Date()
            )],
            testingEpisodes: episodes
        )
        let library = try #require(state.library)
        // Distinct times: den-core resumes a mark only if it is later than the finish before it (`mark.at > time`),
        // and two writes stamped with "now" can share a millisecond, which made this test fail now and then.
        let finishedAt = Date()
        _ = try await episodes.record(series: series, season: 2, episode: 2, progress: 1, at: finishedAt)
        _ = try await episodes.record(series: series, season: 2, episode: 3, progress: 0.4, seconds: 900,
                                      at: finishedAt.addingTimeInterval(60))
        let context = MobileContentContext(state: state, library: library)
        let model = MobileEpisodeCollectionsModel()
        let initialKey = model.configurationKey(state: state, library: library)

        await state.publishLocalEpisodeChanges(from: episodes)

        await model.refresh(state: state, library: library, context: context)

        #expect(model.configurationKey(state: state, library: library) != initialKey)
        #expect(model.collections?.episodeContinue.first?.target.episode == EpisodeCoord(season: 2, episode: 3))
        #expect(model.collections?.continueWatching.first?.id == series.identifier)
        #expect(model.collections?.episodeHistory.first?.latestEpisode == EpisodeCoord(season: 2, episode: 2))

        let projectionLoads = model.projectionLoadCount
        let publicationRevision = model.publicationRevision
        await model.refresh(state: state, library: library, context: context)
        #expect(model.projectionLoadCount == projectionLoads, "an unchanged revision must not project again")
        #expect(model.publicationRevision == publicationRevision, "an equal snapshot must not invalidate views")

        let unrelated = MediaItem(
            identifier: MediaIdentifier(900_001, .tv), title: "Unrelated Series", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let revisionBeforeUnrelatedWrite = library.contentRevision
        await library.toggleWatchlist(unrelated)
        await library.toggleWatchlist(unrelated)
        #expect(library.contentRevision > revisionBeforeUnrelatedWrite)
        await model.refresh(state: state, library: library, context: context)
        #expect(model.projectionLoadCount == projectionLoads,
                "a global revision that leaves all projection inputs unchanged must not reload episodes")

        let other = MediaItem(
            identifier: MediaIdentifier(9002, .tv), title: "Other Series", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let seriesRevision = await episodes.seriesRevision(for: series.identifier)
        _ = try await episodes.record(series: other, season: 1, episode: 1, progress: 0.5)
        #expect(await episodes.seriesRevision(for: series.identifier) == seriesRevision,
                "another series must not change this detail's revision")

        var gate = MobileSeriesRevisionGate()
        #expect(gate.shouldProject(store: ObjectIdentifier(episodes), series: series.identifier,
                                   season: 2, progressRevision: seriesRevision,
                                   metadataRevision: nil, detailRevision: 1))
        gate.markProjected(store: ObjectIdentifier(episodes), series: series.identifier,
                           season: 2, progressRevision: seriesRevision,
                           metadataRevision: nil, detailRevision: 1)
        #expect(!gate.shouldProject(store: ObjectIdentifier(episodes), series: series.identifier,
                                    season: 2, progressRevision: seriesRevision,
                                    metadataRevision: nil, detailRevision: 1),
                "an unrelated global episode revision performs zero detail projection work")
        #expect(gate.shouldProject(store: ObjectIdentifier(episodes), series: series.identifier,
                                   season: 3, progressRevision: seriesRevision,
                                   metadataRevision: nil, detailRevision: 1),
                "changing season must still project its episode metadata")

        let detail = MediaDetail(
            identifier: series.identifier, title: series.title, overview: "", tagline: nil,
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil,
            genres: [], runtime: nil, status: nil, homepage: nil, seasons: []
        )
        let detailModel = MobileEpisodePresentation()
        _ = await detailModel.configure(
            state: state, library: library, detail: detail, context: context,
            allowsDiscovery: false, heldSelection: nil
        )
        let detailLoads = detailModel.configurationLoadCount
        _ = try await episodes.record(series: other, season: 1, episode: 2, progress: 0.25)
        await state.publishLocalEpisodeChanges(from: episodes)
        _ = await detailModel.configure(
            state: state, library: library, detail: detail, context: context,
            allowsDiscovery: false, heldSelection: nil
        )
        #expect(detailModel.configurationLoadCount == detailLoads,
                "an unrelated series write must not run the detail projection")

        let progressBeforeMetadata = await episodes.seriesRevision(for: series.identifier)
        let metadataBefore = await episodes.seriesMetadataRevision(for: series.identifier)
        let refreshedDetail = MediaDetail(
            identifier: series.identifier, title: "Breaking Bad refreshed", overview: "", tagline: nil,
            posterPath: "/refreshed.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil,
            genres: [], runtime: nil, status: nil, homepage: nil, seasons: []
        )
        try await episodes.note(refreshedDetail)
        #expect(await episodes.seriesRevision(for: series.identifier) == progressBeforeMetadata,
                "display-only metadata must leave the progress token unchanged")
        #expect(await episodes.seriesMetadataRevision(for: series.identifier) != metadataBefore)
        _ = await detailModel.configure(
            state: state, library: library, detail: refreshedDetail, context: context,
            allowsDiscovery: false, heldSelection: nil
        )
        #expect(detailModel.configurationLoadCount == detailLoads + 1,
                "changed display metadata must re-run configuration even when selections are identical")

        // Settle the two earlier series mutations before measuring the next isolated update.
        await model.refresh(state: state, library: library, context: context)
        let aggregateFullLoads = model.projectionLoadCount
        let aggregateIncrementalLoads = model.incrementalProjectionCount
        let aggregateIncrementalSeries = model.incrementallyProjectedSeriesCount
        _ = try await episodes.record(series: other, season: 1, episode: 3, progress: 0.75)
        await state.publishLocalEpisodeChanges(from: episodes)
        await model.refresh(state: state, library: library, context: context)
        #expect(model.projectionLoadCount == aggregateFullLoads,
                "an episode-only revision must not run the full aggregate projection")
        #expect(model.incrementalProjectionCount == aggregateIncrementalLoads + 1)
        #expect(model.incrementallyProjectedSeriesCount == aggregateIncrementalSeries + 1,
                "only the one changed series should be reprojected")
        #expect(model.collections?.episodeContinue.contains { $0.id == other.identifier } == true,
                "the changed series must still update the aggregate Continue row")
        }
    }

    @Test("incremental aggregate remains equivalent to a fresh full projection across every episode mutation")
    // swiftlint:disable:next function_body_length
    func incrementalAggregateSemanticEquivalence() async throws {
        try await withEpisodeCollectionsStore(
            prefix: "den-mobile-aggregate", deviceID: "aggregate0000001"
        ) { episodes in
        let items = (1...4).map { number in
            MediaItem(
                identifier: MediaIdentifier(70_000 + number, .tv), title: "Series \(number)", overview: "",
                posterPath: "/\(number).jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil
            )
        }
        let records = items.map {
            LibraryRecord(id: $0.identifier, status: .watchlist, addedAt: Date(), title: $0.title,
                          posterPath: $0.posterPath, at: Date())
        }
        let state = MobileAppState(testingLibrarySeed: records, testingEpisodes: episodes)
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let model = MobileEpisodeCollectionsModel()

        @MainActor func refreshAndCompare() async {
            await state.publishLocalEpisodeChanges(from: episodes)
            await model.refresh(state: state, library: library, context: context)
            let full = await EpisodeLibraryCollections.load(library: library, episodes: episodes)
            #expect(model.collections == full)
        }

        _ = try await episodes.record(series: items[0], season: 1, episode: 1, progress: 0.4)
        await refreshAndCompare()
        #expect(model.projectionLoadCount == 1)

        #expect(await episodes.merge(episodes: [EpisodeState(
            series: items[0].identifier, season: 1, episode: 2, progress: 1,
            progressAt: Date().addingTimeInterval(30)
        )], extras: [:]))
        await refreshAndCompare()

        let detail = MediaDetail(
            identifier: items[0].identifier, title: items[0].title, overview: "", tagline: nil,
            posterPath: items[0].posterPath, backdropPath: nil, voteAverage: 7, releaseDate: nil,
            genres: [], runtime: 30, status: nil, homepage: nil,
            seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "", posterPath: nil,
                             episodeCount: 2, airDate: nil)],
            lastEpisodeToAir: EpisodeCoord(season: 1, episode: 2)
        )
        try await episodes.note(detail)
        await refreshAndCompare()
        let resolver = PairedTitleMetadataResolver()
        let kidScope = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 9, unknownRatings: .block), approved: []
        )
        try await episodes.authorizeMetadata(scope: kidScope)
        await refreshAndCompare()

        _ = try await episodes.record(series: items[1], season: 1, episode: 1, progress: 0.6)
        await refreshAndCompare()
        #expect(await episodes.merge(
            episodes: [], extras: [items[1].identifier: TitleExtras(dismissedAt: Date().addingTimeInterval(60))]
        ))
        await refreshAndCompare()

        let twoSeasonDetail = MediaDetail(
            identifier: items[2].identifier, title: items[2].title, overview: "", tagline: nil,
            posterPath: items[2].posterPath, backdropPath: nil, voteAverage: 7, releaseDate: nil,
            genres: [], runtime: 30, status: nil, homepage: nil,
            seasons: [
                Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "", posterPath: nil,
                       episodeCount: 2, airDate: nil),
                Season(id: TMDBID(2), seasonNumber: 2, name: "Season 2", overview: "", posterPath: nil,
                       episodeCount: 2, airDate: nil),
            ], lastEpisodeToAir: EpisodeCoord(season: 2, episode: 2)
        )
        _ = try await episodes.record(series: items[2], season: 1, episode: 1, progress: 1)
        _ = try await episodes.record(series: items[2], season: 2, episode: 1, progress: 0.5)
        await refreshAndCompare()
        #expect(try await episodes.unwatchSeason(items[2].identifier, season: 1))
        await refreshAndCompare()
        #expect(try await episodes.markSeriesWatched(twoSeasonDetail))
        await refreshAndCompare()
        #expect(try await episodes.unwatchAll(items[2].identifier))
        await refreshAndCompare()

        _ = try await episodes.record(series: items[3], season: 1, episode: 1, progress: 0.5)
        await refreshAndCompare()
        #expect(try await episodes.dismissFromContinueWatching(items[3].identifier))
        await refreshAndCompare()

        #expect(model.projectionLoadCount == 1, "all episode-only mutations must stay incremental")
        #expect(model.incrementalProjectionCount >= 10)
        }
    }

    /// A launch publishes the library many times (the log sync's records, display hydration, Atlas tranches); each
    /// used to re-run the full aggregate over every started series.
    @Test("library publications reproject only the titles they changed")
    // swiftlint:disable:next function_body_length
    func libraryPublicationsStayIncremental() async throws {
        try await withEpisodeCollectionsStore(
            prefix: "den-mobile-library-publications", deviceID: "libpublish000001"
        ) { episodes in
        let series = (1...40).map { number in
            MediaItem(
                identifier: MediaIdentifier(80_000 + number, .tv), title: "Series \(number)", overview: "",
                posterPath: "/s\(number).jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil
            )
        }
        let films = (1...200).map { number in
            MediaItem(
                identifier: MediaIdentifier(90_000 + number, .movie), title: "Film \(number)", overview: "",
                posterPath: "/f\(number).jpg", backdropPath: nil, voteAverage: 6, releaseDate: nil
            )
        }
        let now = Date()
        let records = (series + films).enumerated().map { offset, item in
            LibraryRecord(id: item.identifier, status: .watchlist, addedAt: now.addingTimeInterval(-Double(offset)),
                          title: item.title, posterPath: item.posterPath, at: now.addingTimeInterval(-Double(offset)))
        }
        let state = MobileAppState(testingLibrarySeed: records, testingEpisodes: episodes)
        let library = try #require(state.library)
        await library.refresh()
        for (offset, item) in series.enumerated() {
            _ = try await episodes.record(series: item, season: 1, episode: 1, progress: 0.5,
                                          at: now.addingTimeInterval(-Double(offset)))
        }
        let context = MobileContentContext(state: state, library: library)
        let model = MobileEpisodeCollectionsModel()

        @MainActor func refreshAndCompare() async {
            await state.publishLocalEpisodeChanges(from: episodes)
            await model.refresh(state: state, library: library, context: context)
            let full = await EpisodeLibraryCollections.load(library: library, episodes: episodes)
            #expect(model.collections == full)
        }

        await refreshAndCompare()
        let fullLoads = model.projectionLoadCount
        let reprojected = model.incrementallyProjectedSeriesCount
        // Writes to titles no Continue entry reads, then a watched mark on a started series, which its entry does.
        for film in films.prefix(8) {
            _ = await library.toggleWatched(film)
            await refreshAndCompare()
        }
        _ = await library.toggleWatched(series[0])
        await refreshAndCompare()
        print("BENCH mobile episode projection: 9 library publications over 40 started series and 200 films — "
              + "full \(model.projectionLoadCount - fullLoads), incremental titles "
              + "\(model.incrementallyProjectedSeriesCount - reprojected)")
        #expect(model.projectionLoadCount == fullLoads, "a library publication must not run the full aggregate")
        #expect(model.incrementallyProjectedSeriesCount - reprojected == 9,
                "only the one title each publication changed is reprojected")
        }
    }

    /// The TV and Den Web take any title off Continue Watching; a film has no episode rows, so its dismissal is the
    /// episode store's per-title extra, which syncs like a series'.
    @Test("a film dismissed from Continue Watching leaves the row until it is played again")
    func dismissedFilmLeavesContinueWatching() async throws {
        try await withEpisodeCollectionsStore(
            prefix: "den-mobile-film-dismiss", deviceID: "filmdismiss00001"
        ) { episodes in
        let film = MediaItem(
            identifier: MediaIdentifier(519_320, .movie), title: "Half a Film", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let watched = Date().addingTimeInterval(-3600)
        let state = MobileAppState(testingLibrarySeed: [LibraryRecord(
            id: film.identifier, status: .inProgress, progress: 0.4, addedAt: watched, title: film.title, at: watched
        )], testingEpisodes: episodes)
        let library = try #require(state.library)
        await library.refresh()
        let context = MobileContentContext(state: state, library: library)
        let model = MobileEpisodeCollectionsModel()
        await model.refresh(state: state, library: library, context: context)
        #expect(model.collections?.continueWatching.map(\.id) == [film.identifier])

        #expect(try await episodes.dismissFromContinueWatching(film.identifier))
        await state.publishLocalEpisodeChanges(from: episodes)
        await model.refresh(state: state, library: library, context: context)
        #expect(model.collections?.continueWatching.isEmpty == true)
        #expect(await episodes.titleDismissals()[film.identifier] != nil, "kept as an extra, which syncs")

        // A dismissal another device wrote before the film's last play does not hide it.
        let older = try EpisodeLibraryModel(
            path: FileManager.default.temporaryDirectory
                .appendingPathComponent("den-film-dismiss-\(UUID()).sqlite").path,
            deviceID: "filmdismiss00002"
        )
        #expect(await older.merge(episodes: [], extras: [film.identifier: TitleExtras(dismissedAt: watched.addingTimeInterval(-60))]))
        let row = EpisodeContinueRow.assemble([], titleContinueWatching: library.continueWatching,
                                              titleDismissals: await older.titleDismissals())
        #expect(row.records.map(\.id) == [film.identifier])
        }
    }

    /// Two refreshes overlap when a write lands while one is projecting (Home's task restarting, pull to refresh).
    /// The older one finished last used to publish its row and checkpoint, so the newer write was hidden until some
    /// unrelated change projected again.
    @Test("a refresh that finishes after a newer one publishes nothing")
    func olderRefreshCannotOverwriteNewer() async throws {
        try await withEpisodeCollectionsStore(
            prefix: "den-mobile-overlap", deviceID: "overlap000000001"
        ) { episodes in
        let series = MediaItem(
            identifier: MediaIdentifier(519_310, .tv), title: "Overlap", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let state = MobileAppState(testingLibrarySeed: [LibraryRecord(
            id: series.identifier, status: .watchlist, addedAt: Date(), title: series.title, at: Date()
        )], testingEpisodes: episodes)
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let model = MobileEpisodeCollectionsModel()
        let start = Date()
        _ = try await episodes.record(series: series, season: 1, episode: 1, progress: 0.3, at: start)
        await state.publishLocalEpisodeChanges(from: episodes)
        await model.refresh(state: state, library: library, context: context)

        // The first refresh after this holds just before it publishes; the one after it passes straight through.
        let boundary = HeldEpisodeCollectionsBoundary()
        let first = FirstPublicationHold(boundary)
        model.beforeProjectionPublication = { await first.wait() }
        _ = try await episodes.record(series: series, season: 1, episode: 2, progress: 0.4,
                                      at: start.addingTimeInterval(10))
        await state.publishLocalEpisodeChanges(from: episodes)
        let older = Task { await model.refresh(state: state, library: library, context: context) }
        #expect(await waitUntil { boundary.waiting })
        _ = try await episodes.record(series: series, season: 1, episode: 3, progress: 0.5,
                                      at: start.addingTimeInterval(20))
        await state.publishLocalEpisodeChanges(from: episodes)
        await model.refresh(state: state, library: library, context: context)
        #expect(model.collections?.episodeContinue.first?.target.episode == EpisodeCoord(season: 1, episode: 3))
        boundary.release()
        await older.value
        #expect(model.collections?.episodeContinue.first?.target.episode == EpisodeCoord(season: 1, episode: 3),
                "the older refresh must not replace the newer row")
        let full = await EpisodeLibraryCollections.load(library: library, episodes: episodes)
        #expect(model.collections == full)
        }
    }
}
