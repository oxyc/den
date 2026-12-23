@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@Suite("Episode library projection")
struct EpisodeLibraryModelTests {
    private let id = MediaIdentifier(1_393, .tv)
    private let device = "0000000000000001"

    @Test("persists display, shape, and episode-derived Continue Watching")
    func persistenceAndContinue() async throws {
        let url = temporaryDatabase()
        defer { removeDatabase(url) }
        let model = try EpisodeLibraryModel(path: url.path, deviceID: device)
        try await model.note(detail())
        _ = try await model.record(series: item(), season: 1, episode: 1, progress: 1,
                                   at: Date(timeIntervalSince1970: 100))
        _ = try await model.record(series: item(), season: 1, episode: 2, progress: 0.4, seconds: 900,
                                   at: Date(timeIntervalSince1970: 200))

        let first = await model.continueWatching(library: [])
        #expect(first.count == 1)
        #expect(first[0].target == ContinueTarget(episode: EpisodeCoord(season: 1, episode: 2),
                                                  resumeFraction: 0.4, kind: .resume))
        #expect(first[0].seconds == 900)

        let reopened = try EpisodeLibraryModel(path: url.path, deviceID: device)
        let restored = await reopened.continueWatching(library: [])
        #expect(restored.count == 1)
        #expect(restored[0].series.title == "The Office")
        #expect(await reopened.selections(for: id).count == 3)
    }

    /// The iPhone/iPad title page took the row's FIRST entry — the newest of any series — as its own, so with
    /// another series watched since, it selected that series' episode whenever the coordinate also existed here.
    @Test("a series' Continue entry is its own, not the row's newest")
    func continueEntryIsTheSeriesOwn() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        let other = MediaItem(identifier: MediaIdentifier(2_000, .tv), title: "Other", overview: "", posterPath: nil,
                              backdropPath: nil, voteAverage: 7, releaseDate: nil, originalLanguage: "en")
        _ = try await model.record(series: item(), season: 1, episode: 2, progress: 0.4,
                                   at: Date(timeIntervalSince1970: 100))
        _ = try await model.record(series: other, season: 1, episode: 1, progress: 0.5,
                                   at: Date(timeIntervalSince1970: 200))

        #expect(await model.continueWatching(library: []).first?.id == other.identifier, "the row leads with Other")
        let own = await model.continueEntry(for: id, library: [])
        #expect(own?.target == ContinueTarget(episode: EpisodeCoord(season: 1, episode: 2), resumeFraction: 0.4,
                                              kind: .resume))
        #expect(await model.continueEntry(for: MediaIdentifier(3_000, .tv), library: []) == nil)
    }

    @Test("mark-series is idempotent and history has one series row")
    func idempotentSeriesMark() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device,
                                            now: { Date(timeIntervalSince1970: 300) })
        #expect(try await model.markSeriesWatched(detail()))
        let revision = await model.contentRevision
        #expect(!(try await model.markSeriesWatched(detail())))
        #expect(await model.contentRevision == revision)
        let history = await model.history(library: [watchedRecord()])
        #expect(history.count == 1, "title and episode history must not duplicate a series")
        #expect(history[0].watchedEpisodes == 3)
        #expect(history[0].totalEpisodes == 3)
        #expect(try await model.trackerEvents().count == 3,
                "a first-time mark still journals intent from a synthetic zero row")
    }

    @Test("restricted mark-series never promotes retained caller metadata")
    func restrictedSeriesMarkDoesNotCacheDisplay() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        let resolver = await PairedTitleMetadataResolver()
        let scope = await resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 9, unknownRatings: .block), approved: []
        )
        try await model.authorizeMetadata(scope: scope)

        #expect(try await model.markSeriesWatched(detail()))
        let history = await model.history(library: [])
        #expect(history.count == 1)
        #expect(history[0].series.title == "TV #1393")
        #expect(history[0].series.posterPath == nil)
    }

    @Test("first edit and unwatch-all journal tracker intent for every changed episode")
    func trackerIntentParity() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        _ = try await model.record(series: item(), season: 1, episode: 1, progress: 1,
                                   at: Date(timeIntervalSince1970: 100))
        #expect(try await model.trackerEvents().count == 1)
        _ = try await model.record(series: item(), season: 1, episode: 2, progress: 0.5,
                                   at: Date(timeIntervalSince1970: 101))
        #expect(try await model.unwatchAll(id, at: Date(timeIntervalSince1970: 200)))
        let events = try await model.trackerEvents()
        #expect(events.count == 3, "the watched edit plus two explicit episode unwatch intents; a part-way save is none")
        #expect(events.filter { $0.after.episode?.progress.value == 0 }.count == 2)
    }

    @Test("whole-series reset suppresses older remote rows and is itself idempotent")
    func resetWinsOverOldRows() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        try await model.note(detail())
        _ = try await model.record(series: item(), season: 1, episode: 1, progress: 1,
                                   at: Date(timeIntervalSince1970: 100))
        #expect(try await model.unwatchAll(id, at: Date(timeIntervalSince1970: 200)))
        #expect(!(try await model.unwatchAll(id, at: Date(timeIntervalSince1970: 201))))

        let old = EpisodeState(series: id, season: 1, episode: 2, progress: 1,
                               progressAt: Date(timeIntervalSince1970: 150))
        _ = await model.merge(episodes: [old], extras: [:])
        #expect(await model.continueWatching(library: []).isEmpty)
        #expect(await model.history(library: []).isEmpty)
        #expect(await model.selections(for: id).allSatisfy { !$0.isWatched })
    }

    @Test("the maximum wire reset rejects a live row without overflowing")
    func maximumWireResetRejectsLiveRecord() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        #expect(await model.merge(
            episodes: [], extras: [id: TitleExtras(episodesResetAt: TitleRow.date(.max))]
        ))

        #expect(!(try await model.record(
            series: item(), season: 1, episode: 1, progress: 1, seconds: 1_440, playing: false
        )))
        #expect(await model.playbackReceipt(
            for: id, coord: EpisodeCoord(season: 1, episode: 1)
        ) == nil)
    }

    @Test("deactivated profile rejects late merge and local writes")
    func runtimeFence() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        model.setRuntimeActive(false)
        let state = EpisodeState(series: id, season: 1, episode: 1, progress: 0.5,
                                 progressAt: Date(timeIntervalSince1970: 100))
        #expect(!(await model.merge(episodes: [state], extras: [:])))
        #expect(!(try await model.record(series: item(), season: 1, episode: 1, progress: 0.5)))
        #expect(await model.episodeStates().isEmpty)

        model.setRuntimeActive(true)
        #expect(try await model.record(series: item(), season: 1, episode: 1, progress: 0.5))
    }

    @Test("a parental-authority replacement rejects a retained episode action and permits a fresh retry")
    func presentationMutationGeneration() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        #expect(try await model.record(series: item(), season: 1, episode: 1, progress: 0.4))
        let retained = try #require(model.captureMutationGeneration(for: id))

        model.invalidateMutationGeneration()
        #expect(!(try await model.record(
            series: item(), season: 1, episode: 2, progress: 1,
            authorizedGeneration: retained
        )))
        #expect(await model.selections(for: id).map(\.coord) == [EpisodeCoord(season: 1, episode: 1)])

        let fresh = try #require(model.captureMutationGeneration(for: id))
        #expect(try await model.record(
            series: item(), season: 1, episode: 2, progress: 1,
            authorizedGeneration: fresh
        ))
        #expect(await model.selections(for: id).map(\.coord) == [
            EpisodeCoord(season: 1, episode: 1), EpisodeCoord(season: 1, episode: 2),
        ])
    }

    @Test("an episode mutation receipt cannot replay in another store with matching counters")
    func mutationGenerationIsBoundToItsModel() async throws {
        let first = try EpisodeLibraryModel(path: ":memory:", deviceID: "first-device")
        let second = try EpisodeLibraryModel(path: ":memory:", deviceID: "second-device")
        let retained = try #require(first.captureMutationGeneration(for: id))

        #expect(!(try await second.record(
            series: item(), season: 1, episode: 1, progress: 0.5,
            authorizedGeneration: retained
        )))
        #expect(await second.selections(for: id).isEmpty)
        #expect(try await first.record(
            series: item(), season: 1, episode: 1, progress: 0.5,
            authorizedGeneration: retained
        ))
    }

    @Test("revocation cannot reinsert rich episode metadata after its authorization await")
    func revokedEpisodeDetailCannotReenterSQLite() async throws {
        let url = temporaryDatabase()
        defer { removeDatabase(url) }
        let resolver = await PairedTitleMetadataResolver()
        let model = try EpisodeLibraryModel(path: url.path, deviceID: device)
        let unrestricted = await resolver.activateUnrestricted(identity: "same-profile")
        try await model.authorizeMetadata(scope: unrestricted)
        #expect(try await model.note(detail()))
        #expect(try await model.record(series: item(), season: 1, episode: 1, progress: 0.4))
        let retained = try #require(model.captureMutationGeneration(for: id))

        let restricted = await resolver.activateKid(
            identity: "same-profile", policy: .init(maximumAge: 9, unknownRatings: .block), approved: []
        )
        try await model.authorizeMetadata(scope: restricted)
        #expect(!(try await model.note(detail(), authorizedGeneration: retained)),
                "a pre-revocation metadata receipt must fail at the SQLite commit gate")

        let reopened = try EpisodeLibraryModel(path: url.path, deviceID: device)
        let entry = try #require(await reopened.continueWatching(library: []).first)
        #expect(entry.series.title == "TV #1393")
        #expect(entry.series.posterPath == nil)
        #expect(await reopened.selections(for: id).map(\.coord) == [EpisodeCoord(season: 1, episode: 1)])
    }

    @Test("revocation fences a queued Continue dismissal and a fresh retry survives reopen")
    func dismissedGenerationIsDurablyFenced() async throws {
        let url = temporaryDatabase()
        defer { removeDatabase(url) }
        let model = try EpisodeLibraryModel(path: url.path, deviceID: device)
        #expect(try await model.record(series: item(), season: 1, episode: 1, progress: 0.4,
                                       at: Date(timeIntervalSince1970: 100)))
        let retained = try #require(model.captureMutationGeneration(for: id))

        model.invalidateMutationGeneration(for: Set([id]))
        #expect(!(try await model.dismissFromContinueWatching(
            id, at: Date(timeIntervalSince1970: 200), authorizedGeneration: retained
        )))
        let beforeRetry = try EpisodeLibraryModel(path: url.path, deviceID: device)
        #expect(await beforeRetry.continueWatching(library: []).first?.id == id,
                "a rejected retained action must not leave a dismissal tombstone in SQLite")

        let fresh = try #require(model.captureMutationGeneration(for: id))
        #expect(try await model.dismissFromContinueWatching(
            id, at: Date(timeIntervalSince1970: 201), authorizedGeneration: fresh
        ))
        let afterRetry = try EpisodeLibraryModel(path: url.path, deviceID: device)
        #expect(await afterRetry.continueWatching(library: []).isEmpty)
        #expect(await afterRetry.titleExtras()[id]?.dismissedAt == Date(timeIntervalSince1970: 201))
    }

    @Test("read-only profile authorization durably purges metadata without admitting viewer writes")
    func readOnlyAuthorizationPurge() async throws {
        let url = temporaryDatabase()
        defer { removeDatabase(url) }
        let model = try EpisodeLibraryModel(path: url.path, deviceID: device)
        let resolver = await PairedTitleMetadataResolver()
        let unrestricted = await resolver.activateUnrestricted(identity: "owner")
        try await model.authorizeMetadata(scope: unrestricted)
        try await model.note(detail())
        #expect(try await model.record(series: item(), season: 1, episode: 1, progress: 0.4))

        model.setRuntimeWritable(false)
        let restricted = await resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 9, unknownRatings: .block), approved: []
        )
        try await model.authorizeMetadata(scope: restricted, revalidateRestricted: true)
        #expect(!(try await model.record(series: item(), season: 1, episode: 2, progress: 0.5)),
                "the control-plane purge must not make ordinary mutations writable")

        let projected = await model.continueWatching(library: [])
        #expect(projected.first?.series.title == "TV #1393")
        #expect(projected.first?.series.posterPath == nil)
        #expect(await model.selections(for: id).map(\.coord) == [EpisodeCoord(season: 1, episode: 1)])

        model.setRuntimeActive(false)
        await #expect(throws: EpisodeLibraryModel.MetadataAuthorizationError.staleAuthority) {
            try await model.authorizeMetadata(scope: unrestricted)
        }
        let reopened = try EpisodeLibraryModel(path: url.path, deviceID: device)
        let restored = await reopened.continueWatching(library: [])
        #expect(restored.first?.series.title == "TV #1393")
        #expect(restored.first?.series.posterPath == nil)
        #expect(await reopened.selections(for: id).map(\.coord) == [EpisodeCoord(season: 1, episode: 1)])
    }

    @Test("what following rests on: the row, the series watched up to their newest episode, and the dismissed")
    func followStanding() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        let other = MediaItem(identifier: MediaIdentifier(2_000, .tv), title: "Other", overview: "", posterPath: nil,
                              backdropPath: nil, voteAverage: 7, releaseDate: nil, originalLanguage: "en")
        try await model.note(detail())
        // The Office watched to its last aired episode; Other part way into its first.
        for episode in 1...3 {
            _ = try await model.record(series: item(), season: 1, episode: episode, progress: 1,
                                       at: Date(timeIntervalSince1970: Double(100 * episode)))
        }
        _ = try await model.record(series: other, season: 1, episode: 1, progress: 0.5,
                                   at: Date(timeIntervalSince1970: 400))
        let standing = try #require(await model.followStanding(library: []))
        #expect(standing.continuing.map(\.id) == [other.identifier])
        #expect(standing.caughtUp == [id])
        #expect(standing.caughtUpItems.map(\.identifier) == [id])
        #expect(standing.caughtUpItems.map(\.title) == [item().title],
                "episode-only caught-up standing carries its already-cached display without a title-library scan")
        #expect(standing.dismissed.isEmpty)

        // Taken off after it was last watched: dismissed, and no longer caught up (den-core answers "dismissed").
        #expect(try await model.dismissFromContinueWatching(other.identifier, at: Date(timeIntervalSince1970: 500)))
        let after = try #require(await model.followStanding(library: []))
        #expect(after.dismissed == [other.identifier])
        #expect(after.continuing.isEmpty)

        // A store not running has nothing to say, which is not an empty row.
        model.setRuntimeActive(false)
        #expect(await model.followStanding(library: []) == nil)
    }

    /// What lets a relaunched library log trust a staging it found quiet: equal across launches only while nothing
    /// was written.
    @Test("the durable revision moves with a write, survives reopening, and is nil while retired")
    func durableRevision() async throws {
        let url = temporaryDatabase()
        defer { removeDatabase(url) }
        var written: Int?
        do {
            let model = try EpisodeLibraryModel(path: url.path, deviceID: device)
            let empty = try #require(await model.durableRevision())
            #expect(try await model.record(series: item(), season: 1, episode: 1, progress: 0.5))
            written = await model.durableRevision()
            #expect(written != nil && written != empty)
            model.setRuntimeActive(false)
            #expect(await model.durableRevision() == nil)
        }
        let reopened = try EpisodeLibraryModel(path: url.path, deviceID: device)
        #expect(await reopened.durableRevision() == written)
    }

    @Test("selection exposes only episodes bounded by the shared aired policy")
    func selectionExcludesFutureEpisodes() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        try await model.note(detail(episodeCount: 6, lastEpisode: 3))
        #expect(await model.selections(for: id).map(\.coord) == [
            EpisodeCoord(season: 1, episode: 1), EpisodeCoord(season: 1, episode: 2),
            EpisodeCoord(season: 1, episode: 3),
        ])
    }

    @Test("unknown shapes expose only exact synced coordinates and request metadata hydration")
    func selectionFallsBackToKnownRows() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        let states = [
            EpisodeState(series: id, season: 2, episode: 3, progress: 0.4,
                         progressAt: Date(timeIntervalSince1970: 100)),
            EpisodeState(series: id, season: 1, episode: 2, progress: 1,
                         progressAt: Date(timeIntervalSince1970: 200)),
        ]
        #expect(await model.merge(episodes: states, extras: [:]))
        #expect(await model.selections(for: id).map(\.coord) == [
            EpisodeCoord(season: 1, episode: 2), EpisodeCoord(season: 2, episode: 3),
        ])
        #expect(await model.missingMetadataSeries() == [id])
        #expect(try await model.unwatchAll(id, at: Date(timeIntervalSince1970: 300)))
        #expect(await model.missingMetadataSeries().isEmpty,
                "reset episode rows must not keep requesting metadata")
        try await model.note(detail())
        #expect(await model.missingMetadataSeries().isEmpty)
    }

    @Test("shapeless remote progress remains reachable without disclosing metadata")
    func shapelessRemoteProgressIsReachable() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        let coord = EpisodeCoord(season: 2, episode: 3)
        let state = EpisodeState(series: id, season: coord.season, episode: coord.episode, progress: 0.4,
                                 progressAt: Date(timeIntervalSince1970: 100))
        #expect(await model.merge(episodes: [state], extras: [:]))

        let entries = await model.continueWatching(library: [])
        let entry = try #require(entries.first)
        #expect(entries.count == 1)
        #expect(entry.target == ContinueTarget(episode: coord, resumeFraction: 0.4, kind: .resume))
        #expect(await model.selections(for: id).map(\.coord) == [coord])
        #expect(entry.series.title == "TV #1393")
        #expect(entry.series.overview.isEmpty)
        #expect(entry.series.posterPath == nil)
        #expect(entry.series.backdropPath == nil)
        #expect(entry.series.voteAverage == 0)
        #expect(entry.series.voteCount == nil)
        #expect(entry.series.releaseDate == nil)
        #expect(entry.series.genreIDs.isEmpty)
        #expect(entry.series.originalLanguage == nil)
        #expect(entry.series.popularity == 0)
        #expect(entry.series.arrivesAt == nil)
        #expect(entry.series.primaryGenre == nil)
    }

    @Test("shapeless watched progress enters history")
    func shapelessRemoteHistory() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        let coord = EpisodeCoord(season: 3, episode: 7)
        let state = EpisodeState(series: id, season: coord.season, episode: coord.episode, progress: 1,
                                 progressAt: Date(timeIntervalSince1970: 200))
        #expect(await model.merge(episodes: [state], extras: [:]))

        let history = await model.history(library: [])
        let entry = try #require(history.first)
        #expect(history.count == 1)
        #expect(entry.series.title == "TV #1393")
        #expect(entry.latestEpisode == coord)
        #expect(entry.watchedEpisodes == 1)
        #expect(entry.totalEpisodes == nil)
    }

    @Test("reset-only remote state does not synthesize a series card")
    func resetStateDoesNotSynthesizeDisplay() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        let watched = EpisodeState(series: id, season: 1, episode: 1, progress: 1,
                                   progressAt: Date(timeIntervalSince1970: 100))
        #expect(await model.merge(episodes: [watched], extras: [:]))
        #expect(try await model.unwatchAll(id, at: Date(timeIntervalSince1970: 200)))

        #expect(await model.continueWatching(library: []).isEmpty)
        #expect(await model.history(library: []).isEmpty)
    }

    @Test("new exact rows remain visible beyond a stale cached shape")
    func selectionIncludesRowsBeyondStaleShape() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        try await model.note(detail(episodeCount: 3, lastEpisode: 3))
        #expect(await model.merge(episodes: (1...3).map {
            EpisodeState(series: id, season: 1, episode: $0, progress: 1,
                         progressAt: Date(timeIntervalSince1970: Double(400 + $0)))
        } + [EpisodeState(series: id, season: 1, episode: 4, progress: 0.5,
                          progressAt: Date(timeIntervalSince1970: 500)),
             EpisodeState(series: id, season: 1, episode: 5,
                          unwatchedAt: Date(timeIntervalSince1970: 501))], extras: [:]))
        #expect(await model.selections(for: id).map(\.coord) == [
            EpisodeCoord(season: 1, episode: 1), EpisodeCoord(season: 1, episode: 2),
            EpisodeCoord(season: 1, episode: 3), EpisodeCoord(season: 1, episode: 4),
            EpisodeCoord(season: 1, episode: 5),
        ])
        #expect(await model.missingMetadataSeries() == [id])
        let state = try #require(await model.seriesState(for: id))
        #expect(state.watchedCount == 3)
        #expect(state.totalCount == 5)
        #expect(!state.isComplete)
        let history = await model.history(library: [])
        #expect(history.first?.watchedEpisodes == 3)
        #expect(history.first?.totalEpisodes == 3)
    }

    @Test("speculative continuation never treats a synced row beyond the aired shape as released")
    func nextAiredEpisodeFailsClosedBeyondShape() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        try await model.note(detail(episodeCount: 3, lastEpisode: 3))
        #expect(await model.merge(
            episodes: [EpisodeState(
                series: id, season: 1, episode: 4, progress: 0.25,
                progressAt: Date(timeIntervalSince1970: 500)
            )], extras: [:]
        ))
        #expect(await model.selections(for: id).map(\.coord).contains(EpisodeCoord(season: 1, episode: 4)))
        #expect(await model.nextAiredEpisode(after: EpisodeCoord(season: 1, episode: 2), for: id)
                == EpisodeCoord(season: 1, episode: 3))
        #expect(await model.nextAiredEpisode(after: EpisodeCoord(season: 1, episode: 3), for: id) == nil)
        // The shared policy's episode_after: the finale above never rolls into the Specials, and a Special has no
        // "next" of its own, though the shape lists two.
        #expect(await model.nextAiredEpisode(after: EpisodeCoord(season: 0, episode: 1), for: id) == nil)
    }

    private func item() -> MediaItem {
        MediaItem(identifier: id, title: "The Office", overview: "A workplace comedy.",
                  posterPath: "/office.jpg", backdropPath: "/office-wide.jpg", voteAverage: 8.6,
                  releaseDate: Date(timeIntervalSince1970: 1_104_537_600), originalLanguage: "en")
    }

    private func detail(episodeCount: Int = 3, lastEpisode: Int = 3) -> MediaDetail {
        MediaDetail(identifier: id, title: "The Office", overview: "A workplace comedy.", tagline: nil,
                    posterPath: "/office.jpg", backdropPath: "/office-wide.jpg", voteAverage: 8.6,
                    releaseDate: Date(timeIntervalSince1970: 1_104_537_600), genres: [], runtime: 24,
                    status: "Ended", homepage: nil,
                    seasons: [Season(id: TMDBID(10), seasonNumber: 0, name: "Specials", overview: "",
                                     posterPath: nil, episodeCount: 2, airDate: nil),
                              Season(id: TMDBID(11), seasonNumber: 1, name: "Season 1", overview: "",
                                     posterPath: nil, episodeCount: episodeCount, airDate: nil)],
                    originalLanguage: "en", lastEpisodeToAir: EpisodeCoord(season: 1, episode: lastEpisode))
    }

    private func watchedRecord() -> LibraryRecord {
        LibraryRecord(id: id, status: .watched, progress: 1,
                      addedAt: Date(timeIntervalSince1970: 10),
                      watchedAt: Date(timeIntervalSince1970: 300), title: "The Office",
                      posterPath: "/office.jpg", at: Date(timeIntervalSince1970: 300))
    }

    private func temporaryDatabase() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("den-episode-model-\(UUID().uuidString).sqlite")
    }

    private func removeDatabase(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }
}
