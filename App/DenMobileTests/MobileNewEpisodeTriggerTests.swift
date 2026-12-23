@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Synchronization
import Testing
import UserNotifications

// The real-path scenarios deliberately share one production composition fixture for authority and delivery races.
// swiftlint:disable file_length

@Suite("Mobile new-episode real triggers", .serialized)
@MainActor
// swiftlint:disable:next type_body_length
struct MobileNewEpisodeTriggerTests {
    private let series = TMDBID(259_909)

    @Test("Home and background share one exact fresh source request and one durable find write")
    func overlappingHomeAndBackground() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let atlasGate = AsyncGate()
        let atlas = AiringLookup(series: series, answer: airing, gate: atlasGate)
        let sources = EpisodeSources([.sources([MobilePlaybackSource(id: "release", label: "1080p")])])
        let writes = Count()
        let fixture = try await makeFixture(suite: suite, atlas: atlas, sources: sources, writes: writes)
        guard let (shown, notification) = await runOverlappingTriggers(
            fixture: fixture, atlasGate: atlasGate, atlas: atlas, sources: sources, writes: writes
        ) else { return }

        #expect(shown.map(\.code) == ["S1E2"] && notification == shown)
        #expect(fixture.state.newEpisodes == shown)
        #expect(await atlas.calls == 1)
        let requests = await sources.requests
        #expect(requests.count == 1)
        #expect(requests.first?.fresh == true)
        #expect(requests.first?.authority == fixture.state.playbackSourceAuthority(for: fixture.context))
        #expect(requests.first?.season == 1 && requests.first?.episode == 2)
        #expect(writes.current == 1, "a transient notification claim adds no write")

        guard let claimed = notification.first else { return }
        await fixture.state.completeNewEpisodeNotification(
            claimed, delivered: true, context: fixture.context,
            sourceAuthority: fixture.state.playbackSourceAuthority(for: fixture.context)
        )
        #expect(writes.current == 2, "the successful delivery commits one dedupe write")
        let duplicate = await fixture.state.checkNewEpisodes(
            library: fixture.library, context: fixture.context, claimNotifications: true
        )
        #expect(duplicate.isEmpty)
        #expect(await sources.requests.count == 1)
        #expect(writes.current == 2)
    }

    private func runOverlappingTriggers(fixture: Fixture, atlasGate: AsyncGate, atlas: AiringLookup,
                                        sources: EpisodeSources, writes: Count) async
        -> ([NewEpisode], [NewEpisode])? {
        let homeResult = PhaseResult<[NewEpisode]>()
        let home = Task {
            let value = await fixture.state.checkNewEpisodes(library: fixture.library, context: fixture.context)
            await homeResult.complete(value)
            return value
        }
        guard await atlasGate.waitUntilHeld(for: .seconds(2)) else {
            let early = await homeResult.value(for: .milliseconds(10))
            await recordOverlapTimeout(
                "Home never reached Atlas (result=\(String(describing: early)))",
                fixture: fixture, atlas: atlas, sources: sources, writes: writes
            )
            home.cancel()
            await atlasGate.release()
            return nil
        }
        let backgroundResult = PhaseResult<[NewEpisode]>()
        let background = Task {
            let value = await fixture.state.checkNewEpisodes(
                library: fixture.library, context: fixture.context, claimNotifications: true
            )
            await backgroundResult.complete(value)
            return value
        }
        await Task.yield()
        await atlasGate.release()
        guard let shown = await homeResult.value(for: .seconds(2)) else {
            await recordOverlapTimeout(
                "Home did not finish after Atlas release", fixture: fixture, atlas: atlas,
                sources: sources, writes: writes
            )
            home.cancel(); background.cancel()
            return nil
        }
        guard let notification = await backgroundResult.value(for: .seconds(2)) else {
            await recordOverlapTimeout(
                "background did not join/finish the shared flight", fixture: fixture, atlas: atlas,
                sources: sources, writes: writes
            )
            home.cancel(); background.cancel()
            return nil
        }
        return (shown, notification)
    }

    private func recordOverlapTimeout(_ phase: String, fixture: Fixture, atlas: AiringLookup,
                                      sources: EpisodeSources, writes: Count) async {
        let calls = await atlas.calls
        let collection = await fixture.episodes.collectionRevision(for: MediaIdentifier(series.rawValue, .tv))
        let requests = await sources.requests.count
        let diagnostic = "\(phase): atlas.calls=\(calls), titleRevision=\(fixture.library.contentRevision), "
            + "collectionRevision=\(String(describing: collection)), sourceRequests=\(requests), "
            + "monitorWrites=\(writes.current)"
        Issue.record(Comment(rawValue: diagnostic))
    }

    private func waitForHeld<Value: Sendable>(
        _ gate: AsyncGate, task: Task<Value, Never>, phase: String
    ) async -> Bool {
        guard await gate.waitUntilHeld(for: .seconds(2)) else {
            task.cancel()
            await gate.release()
            Issue.record(Comment(rawValue: phase))
            return false
        }
        return true
    }

    private func waitForCompletion<Value: Sendable>(
        _ result: PhaseResult<Value>, task: Task<Value, Never>, gate: AsyncGate, phase: String
    ) async -> Value? {
        guard let value = await result.value(for: .seconds(2)) else {
            task.cancel()
            await gate.release()
            Issue.record(Comment(rawValue: phase))
            return nil
        }
        return value
    }

    private func startCheck(_ fixture: Fixture) -> (
        task: Task<[NewEpisode], Never>, result: PhaseResult<[NewEpisode]>
    ) {
        let result = PhaseResult<[NewEpisode]>()
        let task = Task {
            let value = await fixture.state.checkNewEpisodes(
                library: fixture.library, context: fixture.context
            )
            await result.complete(value)
            return value
        }
        return (task, result)
    }

    private func requirePersistedCheck(suite: String, context: MobileContentContext,
                                       authority: MobilePlaybackSourceAuthority,
                                       episode: Int) throws {
        let scope = "\(context.authority):playback-sources:\(authority.rawValue)"
        let data = try #require(
            UserDefaults(suiteName: suite)?.data(forKey: "den.newEpisodes.v1.\(scope)")
        )
        let persisted = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let checked = try #require(persisted["checked"] as? [String: Any])
        #expect(Set(checked.keys) == ["\(series.rawValue):1:\(episode)"])
    }

    @Test("a title-library change while standing is held rejects the copied stale records")
    func titleLibraryChangeDuringStandingRead() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let standingGate = AsyncGate()
        let atlas = AiringLookup(series: series, answer: airing)
        let source = MobilePlaybackSource(id: "release", label: "1080p")
        let sources = EpisodeSources([.sources([source])])
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: atlas, sources: sources, writes: writes,
            newEpisodeWillReadStanding: { await standingGate.hold() }
        )

        let (stale, staleResult) = startCheck(fixture)
        guard await waitForHeld(
            standingGate, task: stale,
            phase: "standing-read seam was not reached before the title-library mutation"
        ) else { return }
        let added = MediaItem(
            identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        #expect(await fixture.library.addToWatchlist(added))
        await standingGate.release()

        guard let staleValue = await waitForCompletion(
            staleResult, task: stale, gate: standingGate,
            phase: "stale standing-read pass did not finish after gate release"
        ) else { return }
        #expect(staleValue.isEmpty)
        #expect(await atlas.calls == 0)
        #expect(await sources.requests.isEmpty)
        #expect(writes.current == 0)
        #expect(fixture.state.airingRevision == 0)
        #expect(await fixture.episodes.continueWatching(library: []).isEmpty)
        #expect(fixture.state.newEpisodes.isEmpty && fixture.state.followedAiring.isEmpty)

        let recovered = await fixture.state.checkNewEpisodes(
            library: fixture.library, context: fixture.context
        )
        #expect(recovered.map(\.code) == ["S1E2"])
        #expect(await atlas.calls == 1)
        #expect(await sources.requests.count == 1)
        #expect(writes.current == 1)
    }

    @Test("a title-library change during Atlas cannot commit the stale airing answer")
    func titleLibraryChangeDuringAiringLookup() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let atlasGate = AsyncGate()
        let atlas = AiringLookup(series: series, answer: airing, gate: atlasGate)
        let source = MobilePlaybackSource(id: "release", label: "1080p")
        let sources = EpisodeSources([.sources([source])])
        let writes = Count()
        let fixture = try await makeFixture(suite: suite, atlas: atlas, sources: sources, writes: writes)

        let staleResult = PhaseResult<[NewEpisode]>()
        let stale = Task {
            let value = await fixture.state.checkNewEpisodes(library: fixture.library, context: fixture.context)
            await staleResult.complete(value)
            return value
        }
        guard await waitForHeld(
            atlasGate, task: stale,
            phase: "Atlas transport was not held before the title-library mutation"
        ) else { return }
        let added = MediaItem(
            identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        #expect(await fixture.library.addToWatchlist(added))
        await atlasGate.release()

        guard let staleValue = await waitForCompletion(
            staleResult, task: stale, gate: atlasGate,
            phase: "stale Atlas pass did not finish after gate release"
        ) else { return }
        #expect(staleValue.isEmpty)
        #expect(await atlas.calls == 1)
        #expect(await sources.requests.isEmpty)
        #expect(writes.current == 0)
        #expect(fixture.state.airingRevision == 0)
        #expect(await fixture.episodes.continueWatching(library: []).isEmpty)
        #expect(fixture.state.newEpisodes.isEmpty && fixture.state.followedAiring.isEmpty)

        let recovered = await fixture.state.checkNewEpisodes(
            library: fixture.library, context: fixture.context
        )
        #expect(recovered.map(\.code) == ["S1E2"])
        #expect(await atlas.calls == 2)
        #expect(await sources.requests.count == 1)
        #expect(writes.current == 1)
        #expect(fixture.state.airingRevision == 1)
    }

    @Test("a progress replacement cannot join or commit a held old episode lookup")
    func progressReplacementDuringHeldSourceLookup() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let sourceGate = AsyncGate()
        let atlas = AiringLookup(series: series, answer: airing)
        let source = MobilePlaybackSource(id: "release", label: "1080p")
        let sources = EpisodeSources([.sources([source]), .sources([source])], gate: sourceGate)
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: atlas, sources: sources, writes: writes, episodeCount: 3
        )

        let (stale, staleResult) = startCheck(fixture)
        guard await waitForHeld(sourceGate, task: stale,
            phase: "old E2 source transport was not held before the progress replacement"
        ) else { return }
        let item = try #require(fixture.library.recordsByID.values.first).displayItem
        #expect(try await fixture.episodes.record(series: item, season: 1, episode: 2, progress: 1))
        await atlas.replace(answer: airingEpisode(3))

        let (replacement, replacementResult) = startCheck(fixture)
        guard await sources.waitUntilRequestCount(2, for: .seconds(2)) else {
            stale.cancel(); replacement.cancel()
            await sourceGate.release()
            Issue.record("replacement pass did not reach the current E3 source request")
            return
        }
        guard let recovered = await waitForCompletion(
            replacementResult, task: replacement, gate: sourceGate,
            phase: "replacement E3 pass did not finish while the old E2 source remained held"
        ) else {
            stale.cancel()
            return
        }
        #expect(recovered.map(\.code) == ["S1E3"])
        await sourceGate.release()
        guard let staleValue = await waitForCompletion(
            staleResult, task: stale, gate: sourceGate,
            phase: "stale E2 pass did not finish after its source gate was released"
        ) else { return }
        #expect(staleValue.isEmpty, "the E2 answer cannot publish or persist its negative/positive throttle")
        #expect(fixture.state.newEpisodes.map(\.code) == ["S1E3"])
        #expect(await sources.requests.map { "\($0.season ?? -1):\($0.episode ?? -1)" } == ["1:2", "1:3"])
        #expect(writes.current == 1, "only the replacement input commits a monitor snapshot")
        try requirePersistedCheck(
            suite: suite, context: fixture.context,
            authority: fixture.state.playbackSourceAuthority(for: fixture.context), episode: 3
        )

        #expect(await fixture.state.checkNewEpisodes(
            library: fixture.library, context: fixture.context
        ).isEmpty)
        #expect(await sources.requests.count == 2, "unchanged replacement input reuses the durable found result")
        #expect(writes.current == 1)
    }

    @Test("a held source cannot commit after progress changes without a replacement pass")
    func progressChangeFencesHeldSourceWithoutReplacement() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let sourceGate = AsyncGate()
        let atlas = AiringLookup(series: series, answer: airing)
        let source = MobilePlaybackSource(id: "release", label: "1080p")
        let sources = EpisodeSources([.sources([source]), .sources([source])], gate: sourceGate)
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: atlas, sources: sources, writes: writes, episodeCount: 3
        )
        let authority = fixture.state.playbackSourceAuthority(for: fixture.context)
        let scope = "\(fixture.context.authority):playback-sources:\(authority.rawValue)"
        let key = "den.newEpisodes.v1.\(scope)"

        let heldResult = PhaseResult<[NewEpisode]>()
        let held = Task {
            let value = await fixture.state.checkNewEpisodes(library: fixture.library, context: fixture.context)
            await heldResult.complete(value)
            return value
        }
        guard await waitForHeld(
            sourceGate, task: held,
            phase: "old E2 source transport was not held before the no-replacement progress mutation"
        ) else { return }
        let item = try #require(fixture.library.recordsByID.values.first).displayItem
        #expect(try await fixture.episodes.record(series: item, season: 1, episode: 2, progress: 1))
        await atlas.replace(answer: airingEpisode(3))
        await sourceGate.release()

        guard let heldValue = await waitForCompletion(
            heldResult, task: held, gate: sourceGate,
            phase: "stale E2 pass did not finish after the no-replacement gate release"
        ) else { return }
        #expect(heldValue.isEmpty)
        #expect(writes.current == 0)
        #expect(fixture.state.newEpisodes.isEmpty)
        #expect(UserDefaults(suiteName: suite)?.data(forKey: key) == nil,
                "the stale E2 answer writes neither a mark nor a checked throttle")

        let recovered = await fixture.state.checkNewEpisodes(
            library: fixture.library, context: fixture.context
        )
        #expect(recovered.map(\.code) == ["S1E3"])
        #expect(fixture.state.newEpisodes.map(\.code) == ["S1E3"])
        #expect(await sources.requests.map { "\($0.season ?? -1):\($0.episode ?? -1)" } == ["1:2", "1:3"])
        #expect(writes.current == 1)
    }

    @Test("empty is throttled, while limited, unavailable and failed source results retry")
    func sourceResolutionSemantics() async throws {
        let success = MobilePlaybackSourceResolution.sources([MobilePlaybackSource(id: "release", label: "1080p")])
        let cases = [
            SourceCase(name: "empty", first: .sources([]), expectedRequests: 1),
            SourceCase(name: "limited", first: .limited("limited"), expectedRequests: 2),
            SourceCase(name: "unavailable", first: .unavailable("unavailable"), expectedRequests: 2),
            SourceCase(name: "failed", first: .failed("failed"), expectedRequests: 2),
        ]

        for sourceCase in cases {
            let suite = suiteName()
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            let sources = EpisodeSources([sourceCase.first, success])
            let writes = Count()
            let fixture = try await makeFixture(
                suite: suite, atlas: AiringLookup(series: series, answer: airing),
                sources: sources, writes: writes
            )

            let initial = await fixture.state.checkNewEpisodes(library: fixture.library, context: fixture.context)
            let retry = await fixture.state.checkNewEpisodes(library: fixture.library, context: fixture.context)
            let requests = await sources.requests
            #expect(requests.allSatisfy { $0.fresh && $0.authority == requests.first?.authority },
                    Comment(rawValue: sourceCase.name))
            #expect(requests.count == sourceCase.expectedRequests, Comment(rawValue: sourceCase.name))
            if sourceCase.name == "empty" {
                #expect(initial.isEmpty && retry.isEmpty)
                #expect(writes.current == 1, "a confirmed empty consumes the throttle with one write")
            } else {
                #expect(initial.isEmpty && retry.map(\.code) == ["S1E2"], Comment(rawValue: sourceCase.name))
                #expect(writes.current == 1, "only the eventual found verdict writes")
            }
        }
    }

    @Test("a source answer from a retired authority is denied and immediately retryable")
    func staleAuthorityDenial() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let sourceGate = AsyncGate()
        let source = MobilePlaybackSource(id: "release", label: "1080p")
        let sources = EpisodeSources([.sources([source]), .sources([source])], gate: sourceGate)
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing), sources: sources, writes: writes
        )
        let oldAuthority = fixture.state.playbackSourceAuthority(for: fixture.context)

        let staleResult = PhaseResult<[NewEpisode]>()
        let stale = Task {
            let value = await fixture.state.checkNewEpisodes(library: fixture.library, context: fixture.context)
            await staleResult.complete(value)
            return value
        }
        guard await waitForHeld(
            sourceGate, task: stale,
            phase: "old source-authority transport was not held before add-on replacement"
        ) else { return }
        #expect(await fixture.state.installLocalAddon("https://stale-authority.example/manifest.json"))
        let newAuthority = fixture.state.playbackSourceAuthority(for: fixture.context)
        #expect(newAuthority != oldAuthority)
        await sourceGate.release()
        guard let staleValue = await waitForCompletion(
            staleResult, task: stale, gate: sourceGate,
            phase: "retired-authority pass did not finish after source release"
        ) else { return }
        #expect(staleValue.isEmpty)
        #expect(writes.current == 0)

        let retried = await fixture.state.checkNewEpisodes(library: fixture.library, context: fixture.context)
        #expect(retried.map(\.code) == ["S1E2"])
        let requests = await sources.requests
        let authorities = requests.map { $0.authority }
        #expect(authorities == [oldAuthority, newAuthority])
        #expect(requests.allSatisfy { $0.fresh })
        #expect(writes.current == 1)
    }

    @Test("add-on replacement at the episode actor boundary cannot publish stale airing schedules")
    func staleAiringScheduleCommitDenial() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let commitGate = AsyncGate()
        let source = MobilePlaybackSource(id: "release", label: "1080p")
        let sources = EpisodeSources([.sources([source])])
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing), sources: sources, writes: writes,
            newEpisodeWillCommitAiring: { await commitGate.hold() }
        )
        let records = Array(fixture.library.recordsByID.values)
        #expect(await fixture.episodes.continueWatching(library: records).isEmpty)
        let oldAuthority = fixture.state.playbackSourceAuthority(for: fixture.context)

        let staleResult = PhaseResult<[NewEpisode]>()
        let stale = Task {
            let value = await fixture.state.checkNewEpisodes(library: fixture.library, context: fixture.context)
            await staleResult.complete(value)
            return value
        }
        guard await waitForHeld(
            commitGate, task: stale,
            phase: "airing-commit seam was not reached before add-on replacement"
        ) else { return }
        #expect(await fixture.state.installLocalAddon("https://airing-replacement.example/manifest.json"))
        let newAuthority = fixture.state.playbackSourceAuthority(for: fixture.context)
        #expect(newAuthority != oldAuthority)
        await commitGate.release()

        guard let staleValue = await waitForCompletion(
            staleResult, task: stale, gate: commitGate,
            phase: "retired-authority airing pass did not finish after commit release"
        ) else { return }
        #expect(staleValue.isEmpty)
        #expect(fixture.state.airingRevision == 0)
        #expect(fixture.state.followedAiring.isEmpty)
        #expect(await fixture.episodes.continueWatching(library: records).isEmpty,
                "A's held schedule never commits inside the episode actor")
        #expect(await sources.requests.isEmpty)

        let recovered = await fixture.state.checkNewEpisodes(library: fixture.library, context: fixture.context)
        #expect(recovered.map(\.code) == ["S1E2"])
        #expect(fixture.state.airingRevision == 1)
        #expect(await fixture.episodes.continueWatching(library: records).first?.target.episode
            == EpisodeCoord(season: 1, episode: 2))
        #expect(await sources.requests.map(\.authority) == [newAuthority])
        #expect(writes.current == 1)
    }

    @Test("historical monitors retire when idle but survive through notification claims")
    func historicalMonitorRetirement() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let source = MobilePlaybackSource(id: "release", label: "1080p")
        let sources = EpisodeSources(Array(repeating: .sources([source]), count: 8))
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing),
            sources: sources, writes: Count()
        )
        let oldAuthority = fixture.state.playbackSourceAuthority(for: fixture.context)
        let claimed = await fixture.state.checkNewEpisodes(
            library: fixture.library, context: fixture.context, claimNotifications: true
        )
        let episode = try #require(claimed.first)
        #expect(fixture.state.retainedNewEpisodeMonitorCount == 1)

        #expect(await fixture.state.installLocalAddon("https://monitor-b.example/manifest.json"))
        _ = await fixture.state.checkNewEpisodes(library: fixture.library, context: fixture.context)
        #expect(fixture.state.retainedNewEpisodeMonitorCount == 2,
                "the old monitor remains while it owns an undelivered notification claim")
        await fixture.state.completeNewEpisodeNotification(
            episode, delivered: false, context: fixture.context, sourceAuthority: oldAuthority
        )
        #expect(fixture.state.retainedNewEpisodeMonitorCount == 1)

        for index in 0..<5 {
            #expect(await fixture.state.installLocalAddon("https://monitor-\(index).example/manifest.json"))
            _ = await fixture.state.checkNewEpisodes(library: fixture.library, context: fixture.context)
            #expect(fixture.state.retainedNewEpisodeMonitorCount == 1,
                    "each idle historical authority is retired after its replacement completes")
        }
    }

    @Test("retired authority cannot publish or heal availability from an old found monitor")
    func staleFoundPublicationDenial() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let source = MobilePlaybackSource(id: "release", label: "1080p")
        let seededSources = EpisodeSources([.sources([source])])
        let seeded = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing),
            sources: seededSources, writes: Count()
        )
        #expect(await seeded.state.checkNewEpisodes(
            library: seeded.library, context: seeded.context
        ).map(\.code) == ["S1E2"])

        let publicationGate = AsyncGate()
        let staleSources = EpisodeSources([])
        let stale = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing),
            sources: staleSources, writes: Count(),
            newEpisodeWillPublish: { await publicationGate.hold() }
        )
        let identifier = MediaIdentifier(series.rawValue, .tv)
        let episode = EpisodeCoord(season: 1, episode: 2)
        stale.state.availability.confirm(identifier, episode: episode, available: false)
        #expect(stale.state.availability.cachedVerdict(identifier, episode: episode) == false)

        let heldResult = PhaseResult<[NewEpisode]>()
        let held = Task {
            let value = await stale.state.checkNewEpisodes(library: stale.library, context: stale.context)
            await heldResult.complete(value)
            return value
        }
        guard await waitForHeld(
            publicationGate, task: held,
            phase: "publication seam was not reached before source-authority replacement"
        ) else { return }
        #expect(await stale.state.installLocalAddon("https://replacement.example/manifest.json"))
        await publicationGate.release()
        guard let heldValue = await waitForCompletion(
            heldResult, task: held, gate: publicationGate,
            phase: "retired-authority publication pass did not finish after gate release"
        ) else { return }
        #expect(heldValue.isEmpty)
        #expect(stale.state.newEpisodes.isEmpty)
        #expect(stale.state.availability.cachedVerdict(identifier, episode: episode) == nil)
        #expect(await staleSources.requests.isEmpty, "the held pass reads the seeded found state without searching")
    }

    @Test("episode-only approval revocation fences a held new-episode publication")
    func episodeOnlyRevocationFencesHeldPublication() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let publicationGate = AsyncGate()
        let sources = EpisodeSources([.sources([MobilePlaybackSource(id: "release", label: "1080p")])])
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing), sources: sources,
            writes: Count(), newEpisodeWillPublish: { await publicationGate.hold() }, seedTitle: false
        )
        let identifier = MediaIdentifier(series.rawValue, .tv)
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 9, unknownRatings: .block)
        _ = resolver.activateKid(identity: "episode-only", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let contentRevision = fixture.library.contentRevision

        let heldResult = PhaseResult<[NewEpisode]>()
        let held = Task {
            let value = await fixture.state.checkNewEpisodes(
                library: fixture.library, context: fixture.context
            )
            await heldResult.complete(value)
            return value
        }
        guard await waitForHeld(
            publicationGate, task: held,
            phase: "episode-only pass did not reach the publication seam before exact revocation"
        ) else { return }
        _ = resolver.activateKid(identity: "episode-only", policy: policy, approved: [])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        #expect(fixture.library.contentRevision == contentRevision,
                "the episode-only title has no library row whose revision could accidentally fence the pass")
        await publicationGate.release()

        guard let value = await waitForCompletion(
            heldResult, task: held, gate: publicationGate,
            phase: "revoked episode-only pass did not finish after publication release"
        ) else { return }
        #expect(value.isEmpty)
        #expect(fixture.state.newEpisodes.isEmpty && fixture.state.followedAiring.isEmpty)
    }

    @Test("denied delivery retries after authorization, then success dedupes")
    func deniedThenAuthorizedRetry() async throws {
        let rig = try await notificationFixture()
        defer { UserDefaults(suiteName: rig.suite)?.removePersistentDomain(forName: rig.suite) }
        let center = TestNotificationCenter(status: .denied)

        await MobileNewEpisodeNotifications.deliverNotifications(
            state: rig.fixture.state, library: rig.fixture.library, context: rig.fixture.context, center: center
        )
        #expect(center.addCalls == 0 && rig.writes.current == 1)
        center.status = .authorized
        await MobileNewEpisodeNotifications.deliverNotifications(
            state: rig.fixture.state, library: rig.fixture.library, context: rig.fixture.context, center: center
        )
        #expect(center.addCalls == 1 && rig.writes.current == 2)
        await MobileNewEpisodeNotifications.deliverNotifications(
            state: rig.fixture.state, library: rig.fixture.library, context: rig.fixture.context, center: center
        )
        #expect(center.addCalls == 1 && rig.writes.current == 2)
        #expect(await rig.sources.requests.count == 1, "notification retries reuse the durable found result")
    }

    @Test("notification add failure releases the claim for the next background pass")
    func addFailureThenRetry() async throws {
        let rig = try await notificationFixture()
        defer { UserDefaults(suiteName: rig.suite)?.removePersistentDomain(forName: rig.suite) }
        let center = TestNotificationCenter(status: .authorized, failures: 1)

        await MobileNewEpisodeNotifications.deliverNotifications(
            state: rig.fixture.state, library: rig.fixture.library, context: rig.fixture.context, center: center
        )
        #expect(center.addCalls == 1 && rig.writes.current == 1)
        await MobileNewEpisodeNotifications.deliverNotifications(
            state: rig.fixture.state, library: rig.fixture.library, context: rig.fixture.context, center: center
        )
        #expect(center.addCalls == 2 && rig.writes.current == 2)
        #expect(await rig.sources.requests.count == 1)
    }

    @Test("cancelled delivery releases the claim for a later background pass")
    func cancellationThenBackgroundRetry() async throws {
        let rig = try await notificationFixture()
        defer { UserDefaults(suiteName: rig.suite)?.removePersistentDomain(forName: rig.suite) }
        let gate = AsyncGate()
        let center = TestNotificationCenter(status: .authorized, authorizationGate: gate)
        let cancelledResult = PhaseResult<Void>()
        let cancelled = Task {
            await MobileNewEpisodeNotifications.deliverNotifications(
                state: rig.fixture.state, library: rig.fixture.library, context: rig.fixture.context, center: center
            )
            await cancelledResult.complete(())
        }
        guard await waitForHeld(
            gate, task: cancelled,
            phase: "notification authorization was not held before cancellation"
        ) else { return }
        cancelled.cancel()
        await gate.release()
        guard await waitForCompletion(
            cancelledResult, task: cancelled, gate: gate,
            phase: "cancelled notification pass did not finish after authorization release"
        ) != nil else { return }
        #expect(center.addCalls == 0 && rig.writes.current == 1)

        await MobileNewEpisodeNotifications.deliverNotifications(
            state: rig.fixture.state, library: rig.fixture.library, context: rig.fixture.context, center: center
        )
        #expect(center.addCalls == 1 && rig.writes.current == 2)
        #expect(await rig.sources.requests.count == 1)
    }

    @Test("viewer replacement between claim and submission releases the stale claim")
    func viewerReplacementBeforeSubmission() async throws {
        let rig = try await notificationFixture()
        defer { UserDefaults(suiteName: rig.suite)?.removePersistentDomain(forName: rig.suite) }
        let gate = AsyncGate()
        let center = TestNotificationCenter(status: .authorized, authorizationGate: gate)
        let staleResult = PhaseResult<Void>()
        let stale = Task {
            await MobileNewEpisodeNotifications.deliverNotifications(
                state: rig.fixture.state, library: rig.fixture.library, context: rig.fixture.context, center: center
            )
            await staleResult.complete(())
        }
        guard await waitForHeld(
            gate, task: stale,
            phase: "notification authorization was not held before viewer replacement"
        ) else { return }
        rig.fixture.state.showPairing()
        await gate.release()
        guard await waitForCompletion(
            staleResult, task: stale, gate: gate,
            phase: "stale-viewer notification pass did not finish after authorization release"
        ) != nil else { return }
        #expect(center.addCalls == 0 && rig.writes.current == 1)

        rig.fixture.state.continueLocally()
        #expect(MobileContentContext(state: rig.fixture.state, library: rig.fixture.library) == rig.fixture.context)
        await MobileNewEpisodeNotifications.deliverNotifications(
            state: rig.fixture.state, library: rig.fixture.library, context: rig.fixture.context, center: center
        )
        #expect(center.addCalls == 1 && rig.writes.current == 2)
        #expect(await rig.sources.requests.count == 1)
    }

    @Test("same-profile add-on replacement fences the held notification at exact source authority")
    func addonReplacementBeforeSubmission() async throws {
        let rig = try await notificationFixture()
        defer { UserDefaults(suiteName: rig.suite)?.removePersistentDomain(forName: rig.suite) }
        let gate = AsyncGate()
        let center = TestNotificationCenter(status: .authorized, authorizationGate: gate)
        let oldAuthority = rig.fixture.state.playbackSourceAuthority(for: rig.fixture.context)
        let staleResult = PhaseResult<Void>()
        let stale = Task {
            await MobileNewEpisodeNotifications.deliverNotifications(
                state: rig.fixture.state, library: rig.fixture.library, context: rig.fixture.context, center: center
            )
            await staleResult.complete(())
        }
        guard await waitForHeld(
            gate, task: stale,
            phase: "notification authorization was not held before add-on replacement"
        ) else { return }
        #expect(await rig.fixture.state.installLocalAddon("https://replacement.example/manifest.json"))
        let newAuthority = rig.fixture.state.playbackSourceAuthority(for: rig.fixture.context)
        #expect(newAuthority != oldAuthority)
        #expect(MobileContentContext(
            state: rig.fixture.state, library: rig.fixture.library
        ) == rig.fixture.context, "the viewer remains identical while only the add-on/source authority changes")
        await gate.release()
        guard await waitForCompletion(
            staleResult, task: stale, gate: gate,
            phase: "stale-source notification pass did not finish after authorization release"
        ) != nil else { return }
        #expect(center.addCalls == 0 && rig.writes.current == 1)

        await MobileNewEpisodeNotifications.deliverNotifications(
            state: rig.fixture.state, library: rig.fixture.library, context: rig.fixture.context, center: center
        )
        #expect(center.addCalls == 1 && rig.writes.current == 3)
        let requests = await rig.sources.requests
        #expect(requests.map(\.authority) == [oldAuthority, newAuthority])
        #expect(requests.allSatisfy { $0.fresh })
    }

    @Test("episode-only approval revocation releases a claimed notification before submission")
    func episodeOnlyRevocationBeforeNotificationSubmission() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let sources = EpisodeSources([.sources([MobilePlaybackSource(id: "release", label: "1080p")])])
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing), sources: sources,
            writes: writes, seedTitle: false
        )
        let identifier = MediaIdentifier(series.rawValue, .tv)
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 9, unknownRatings: .block)
        _ = resolver.activateKid(identity: "episode-notification", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        #expect(fixture.library.presentationLease(for: identifier) != nil)
        let contentRevision = fixture.library.contentRevision
        let gate = AsyncGate()
        let center = TestNotificationCenter(status: .authorized, authorizationGate: gate)
        let finished = PhaseResult<Void>()
        let delivery = Task {
            await MobileNewEpisodeNotifications.deliverNotifications(
                state: fixture.state, library: fixture.library, context: fixture.context, center: center
            )
            await finished.complete(())
        }
        guard await waitForHeld(
            gate, task: delivery,
            phase: "episode-only notification did not reach authorization before exact revocation"
        ) else { return }
        _ = resolver.activateKid(identity: "episode-notification", policy: policy, approved: [])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        #expect(fixture.library.contentRevision == contentRevision)
        _ = resolver.activateKid(identity: "episode-notification", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        await gate.release()
        guard await waitForCompletion(
            finished, task: delivery, gate: gate,
            phase: "revoked episode-only notification did not finish after authorization release"
        ) != nil else { return }
        #expect(center.addCalls == 0)
        #expect(writes.current == 1, "revocation releases the claim without committing notification dedupe")

        await MobileNewEpisodeNotifications.deliverNotifications(
            state: fixture.state, library: fixture.library, context: fixture.context, center: center
        )
        #expect(center.addCalls == 1, "the restored authority retries with its newly minted exact lease")
        #expect(writes.current == 2)
        #expect(await sources.requests.count == 1,
                "revocation and restoration during claim settlement reuse the valid source result")
    }

    @Test("unrelated approval preserves an episode-only notification claim and source work")
    func unrelatedApprovalPreservesEpisodeOnlyNotification() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let sources = EpisodeSources([.sources([MobilePlaybackSource(id: "release", label: "1080p")])])
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing), sources: sources,
            writes: writes, seedTitle: false
        )
        let identifier = MediaIdentifier(series.rawValue, .tv)
        let unrelated = MediaIdentifier(999_901, .movie)
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 9, unknownRatings: .block)
        _ = resolver.activateKid(identity: "episode-notification", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let targetAuthority = fixture.library.presentationAuthorityRevision(for: identifier)
        let contentRevision = fixture.library.contentRevision
        let gate = AsyncGate()
        let center = TestNotificationCenter(status: .authorized, authorizationGate: gate)
        let finished = PhaseResult<Void>()
        let delivery = Task {
            await MobileNewEpisodeNotifications.deliverNotifications(
                state: fixture.state, library: fixture.library, context: fixture.context, center: center
            )
            await finished.complete(())
        }
        guard await waitForHeld(
            gate, task: delivery,
            phase: "episode-only notification did not reach authorization before unrelated approval"
        ) else { return }

        _ = resolver.activateKid(
            identity: "episode-notification", policy: policy, approved: [identifier, unrelated]
        )
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        #expect(fixture.library.presentationAuthorityRevision(for: identifier) == targetAuthority)
        #expect(fixture.library.contentRevision == contentRevision)
        await gate.release()
        guard await waitForCompletion(
            finished, task: delivery, gate: gate,
            phase: "episode-only notification did not finish after unrelated approval"
        ) != nil else { return }
        #expect(center.addCalls == 1)
        #expect(await sources.requests.count == 1,
                "an unrelated exact approval does not repeat episode source resolution")
        #expect(writes.current == 2, "one find and one successful notification commit are durable")
    }

    @Test("an accepted notification is withdrawn after exact revocation and remains retryable")
    func acceptedNotificationIsWithdrawnAfterRevocation() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let sources = EpisodeSources([.sources([MobilePlaybackSource(id: "release", label: "1080p")])])
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing), sources: sources,
            writes: writes, seedTitle: false
        )
        let identifier = MediaIdentifier(series.rawValue, .tv)
        let requestID = "new-episode-\(series.rawValue)-S1E2"
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 9, unknownRatings: .block)
        _ = resolver.activateKid(identity: "accepted-add", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))

        let addGate = AsyncGate()
        let center = TestNotificationCenter(status: .authorized, addGate: addGate)
        let finished = PhaseResult<Void>()
        let delivery = Task {
            await MobileNewEpisodeNotifications.deliverNotifications(
                state: fixture.state, library: fixture.library, context: fixture.context, center: center
            )
            await finished.complete(())
        }
        guard await waitForHeld(
            addGate, task: delivery,
            phase: "notification add was not accepted before exact revocation"
        ) else { return }
        #expect(center.activeRequestIDs == Set([requestID]))

        _ = resolver.activateKid(identity: "accepted-add", policy: policy, approved: [])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        await addGate.release()
        guard await waitForCompletion(
            finished, task: delivery, gate: addGate,
            phase: "accepted notification did not retire after exact revocation"
        ) != nil else { return }
        #expect(center.addCalls == 1)
        #expect(center.withdrawn == [requestID])
        #expect(center.activeRequestIDs.isEmpty)
        #expect(writes.current == 1, "withdrawal releases the claim without committing notification dedupe")

        _ = resolver.activateKid(identity: "accepted-add", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        await MobileNewEpisodeNotifications.deliverNotifications(
            state: fixture.state, library: fixture.library, context: fixture.context, center: center
        )
        #expect(center.addCalls == 2)
        #expect(center.activeRequestIDs == Set([requestID]))
        #expect(writes.current == 2, "the restored retry commits notification dedupe exactly once")
        #expect(await sources.requests.count == 1, "withdrawal retry reuses the durable found episode")

        await MobileNewEpisodeNotifications.deliverNotifications(
            state: fixture.state, library: fixture.library, context: fixture.context, center: center
        )
        #expect(center.addCalls == 2)
        #expect(writes.current == 2)
    }

    @Test("revocation during notification dedupe commit withdraws and retracts the stale receipt")
    func revocationDuringNotificationCommitIsWithdrawn() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let commitGate = AsyncGate()
        let sources = EpisodeSources([.sources([MobilePlaybackSource(id: "release", label: "1080p")])])
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing), sources: sources,
            writes: writes, newEpisodeWillCommitNotification: { await commitGate.hold() }, seedTitle: false
        )
        let identifier = MediaIdentifier(series.rawValue, .tv)
        let requestID = "new-episode-\(series.rawValue)-S1E2"
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 9, unknownRatings: .block)
        _ = resolver.activateKid(identity: "commit-revocation", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let center = TestNotificationCenter(status: .authorized)
        let finished = PhaseResult<Void>()
        let delivery = Task {
            await MobileNewEpisodeNotifications.deliverNotifications(
                state: fixture.state, library: fixture.library, context: fixture.context, center: center
            )
            await finished.complete(())
        }
        guard await waitForHeld(
            commitGate, task: delivery,
            phase: "accepted notification did not reach the held dedupe commit"
        ) else { return }
        #expect(center.activeRequestIDs == Set([requestID]))

        _ = resolver.activateKid(identity: "commit-revocation", policy: policy, approved: [])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        await commitGate.release()
        guard await waitForCompletion(
            finished, task: delivery, gate: commitGate,
            phase: "retired notification commit did not settle after release"
        ) != nil else { return }
        #expect(center.activeRequestIDs.isEmpty)
        #expect(center.withdrawn == [requestID])
        #expect(writes.current == 3, "find, stale dedupe commit, and exact receipt retraction are durable")

        _ = resolver.activateKid(identity: "commit-revocation", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        await MobileNewEpisodeNotifications.deliverNotifications(
            state: fixture.state, library: fixture.library, context: fixture.context, center: center
        )
        #expect(center.addCalls == 2)
        #expect(center.activeRequestIDs == Set([requestID]))
        #expect(writes.current == 4)
        #expect(await sources.requests.count == 1)
    }

    @Test("an accepted add with a removed monitor claim is withdrawn and retries once")
    func acceptedAddWithoutCommitReceiptIsWithdrawn() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let action = NotificationCommitActionBox()
        let sources = EpisodeSources([.sources([MobilePlaybackSource(id: "release", label: "1080p")])])
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing), sources: sources,
            writes: writes, newEpisodeWillCommitNotification: { await action.run() }
        )
        let requestID = "new-episode-\(series.rawValue)-S1E2"
        action.action = { [weak state = fixture.state] in
            guard let state, let episode = state.newEpisodes.first else { return }
            await state.completeNewEpisodeNotification(
                episode, delivered: false, context: fixture.context,
                sourceAuthority: state.playbackSourceAuthority(for: fixture.context)
            )
        }
        let center = TestNotificationCenter(status: .authorized)
        await MobileNewEpisodeNotifications.deliverNotifications(
            state: fixture.state, library: fixture.library, context: fixture.context, center: center
        )
        #expect(center.addCalls == 1)
        #expect(center.activeRequestIDs.isEmpty)
        #expect(center.withdrawn == [requestID])
        #expect(writes.current == 1, "a missing commit receipt writes no notification dedupe")

        action.action = nil
        await MobileNewEpisodeNotifications.deliverNotifications(
            state: fixture.state, library: fixture.library, context: fixture.context, center: center
        )
        #expect(center.addCalls == 2)
        #expect(center.activeRequestIDs == Set([requestID]))
        #expect(writes.current == 2)
        #expect(await sources.requests.count == 1)
        await MobileNewEpisodeNotifications.deliverNotifications(
            state: fixture.state, library: fixture.library, context: fixture.context, center: center
        )
        #expect(center.addCalls == 2)
    }

    @Test("revoking one episode-only candidate does not cancel another candidate held at source resolution")
    func candidateRevocationPreservesUnrelatedNotification() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let first = MediaIdentifier(series.rawValue, .tv)
        let second = MediaIdentifier(series.rawValue + 1, .tv)
        let sourceGate = AsyncGate()
        let source = MobilePlaybackSource(id: "release", label: "1080p")
        let sources = EpisodeSources(
            [.sources([source]), .sources([source]), .sources([source])],
            gate: sourceGate, gateIdentifier: second
        )
        let atlas = MultipleAiringLookup([first.id: airing, second.id: airing])
        let writes = Count()
        let fixture = try await makeTwoEpisodeOnlyFixture(
            suite: suite, identifiers: [first, second], atlas: atlas, sources: sources, writes: writes
        )
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 9, unknownRatings: .block)
        _ = resolver.activateKid(
            identity: "candidate-selectivity", policy: policy, approved: [first, second]
        )
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let center = TestNotificationCenter(status: .authorized)
        let finished = PhaseResult<Void>()
        let delivery = Task {
            await MobileNewEpisodeNotifications.deliverNotifications(
                state: fixture.state, library: fixture.library, context: fixture.context, center: center
            )
            await finished.complete(())
        }
        guard await waitForHeld(
            sourceGate, task: delivery,
            phase: "second candidate did not reach held source resolution"
        ) else { return }

        _ = resolver.activateKid(
            identity: "candidate-selectivity", policy: policy, approved: [second]
        )
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        await sourceGate.release()
        guard await waitForCompletion(
            finished, task: delivery, gate: sourceGate,
            phase: "unrelated candidate notification did not finish after first candidate revocation"
        ) != nil else { return }

        #expect(center.activeRequestIDs == ["new-episode-\(second.id.rawValue)-S1E2"])
        #expect(fixture.state.newEpisodes.map(\.identifier) == [second])
        let sourceRequests = await sources.requests.map(\.identifier)
        let firstRequestsBeforeRestore = sourceRequests.filter { $0 == first }.count
        #expect(sourceRequests.filter { $0 == second }.count == 1,
                "revoking another candidate must not repeat the held candidate's source work")
        #expect(firstRequestsBeforeRestore <= 1,
                "a revoked candidate is either already in flight or skipped before its source request")
        #expect(writes.current == 2, "one combined find and one unrelated notification commit are durable")

        _ = resolver.activateKid(
            identity: "candidate-selectivity", policy: policy, approved: [first, second]
        )
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let restored = await fixture.state.checkNewEpisodes(
            library: fixture.library, context: fixture.context
        )
        #expect(restored.map(\.identifier) == [first],
                "the retired candidate is not retained as an old-authority found result")
        let restoredRequests = await sources.requests.map(\.identifier)
        #expect(restoredRequests.filter { $0 == first }.count == firstRequestsBeforeRestore + 1,
                "restoring the retired candidate performs one fresh source resolution")
        #expect(restoredRequests.filter { $0 == second }.count == 1,
                "restoring another candidate does not repeat the unaffected candidate's source work")
        #expect(writes.current == 3)
    }

    @Test("restored exact authority starts a fresh flight while its pre-revocation source remains held")
    func restoredAuthorityDoesNotJoinStaleFlight() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let sourceGate = AsyncGate()
        let source = MobilePlaybackSource(id: "release", label: "1080p")
        let sources = EpisodeSources([.sources([source]), .sources([source])], gate: sourceGate)
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing), sources: sources,
            writes: writes, seedTitle: false
        )
        let identifier = MediaIdentifier(series.rawValue, .tv)
        let replacement = MediaIdentifier(999_902, .movie)
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 9, unknownRatings: .block)
        _ = resolver.activateKid(identity: "flight-epoch", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))

        let (stale, staleResult) = startCheck(fixture)
        guard await waitForHeld(
            sourceGate, task: stale,
            phase: "pre-revocation source flight was not held"
        ) else { return }
        _ = resolver.activateKid(identity: "flight-epoch", policy: policy, approved: [replacement])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        _ = resolver.activateKid(identity: "flight-epoch", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))

        let (restored, restoredResult) = startCheck(fixture)
        guard await sources.waitUntilRequestCount(2, for: .seconds(2)) else {
            stale.cancel(); restored.cancel()
            await sourceGate.release()
            Issue.record("restored exact authority joined the stale source flight")
            return
        }
        guard let recovered = await waitForCompletion(
            restoredResult, task: restored, gate: sourceGate,
            phase: "restored authority did not finish while the stale source remained held"
        ) else {
            stale.cancel()
            return
        }
        #expect(recovered.map(\.identifier) == [identifier])
        await sourceGate.release()
        guard let staleValue = await waitForCompletion(
            staleResult, task: stale, gate: sourceGate,
            phase: "pre-revocation source flight did not retire after release"
        ) else { return }
        #expect(staleValue.isEmpty)
        #expect(await sources.requests.count == 2)
        #expect(writes.current == 1, "only the restored per-title epoch commits monitor state")
    }

    @Test("exact revocation fences a held episode-only source result and remains retryable")
    func episodeOnlyRevocationFencesHeldSource() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let sourceGate = AsyncGate()
        let source = MobilePlaybackSource(id: "release", label: "1080p")
        let sources = EpisodeSources([.sources([source]), .sources([source])], gate: sourceGate)
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing), sources: sources,
            writes: writes, seedTitle: false
        )
        let identifier = MediaIdentifier(series.rawValue, .tv)
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 9, unknownRatings: .block)
        _ = resolver.activateKid(identity: "source-fence", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))

        let (held, heldResult) = startCheck(fixture)
        guard await waitForHeld(
            sourceGate, task: held,
            phase: "episode-only source result was not held before revocation"
        ) else { return }
        _ = resolver.activateKid(identity: "source-fence", policy: policy, approved: [])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        await sourceGate.release()
        guard let denied = await waitForCompletion(
            heldResult, task: held, gate: sourceGate,
            phase: "revoked episode-only source result did not finish"
        ) else { return }
        #expect(denied.isEmpty)
        #expect(writes.current == 0)
        #expect(fixture.state.newEpisodes.isEmpty)

        _ = resolver.activateKid(identity: "source-fence", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let recovered = await fixture.state.checkNewEpisodes(
            library: fixture.library, context: fixture.context
        )
        #expect(recovered.map(\.identifier) == [identifier])
        #expect(await sources.requests.count == 2)
        #expect(writes.current == 1)
    }

    @Test("Coming Up names a followed series that has no title record, from the pass's own items")
    func comingUpNamesASeriesWithoutATitleRecord() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        func day(_ offset: Int) -> Date {
            TMDBDate.parse(formatter.string(from: Calendar.current.date(byAdding: .day, value: offset, to: Date())!))!
        }
        let waiting = SeriesAiring(status: .running, service: "Paramount+",
                                   next: .init(season: 1, episode: 3, date: day(6)),
                                   previous: .init(season: 1, episode: 2, date: day(-1)), seasonPremiere: nil)
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: waiting), sources: EpisodeSources([]),
            writes: Count(), episodeCount: 2, seedTitle: false
        )
        let identifier = MediaIdentifier(series.rawValue, .tv)
        // Watched up to the newest aired episode: caught up, off the title library entirely.
        let dexter = MediaItem(identifier: identifier, title: "Dexter: Resurrection", overview: "",
                               posterPath: "/dexter.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil)
        #expect(try await fixture.episodes.record(series: dexter, season: 1, episode: 2, progress: 1))
        _ = await fixture.state.checkNewEpisodes(library: fixture.library, context: fixture.context)
        let row = NewEpisodePolicy.comingUpRow(fixture.state.followedAiring, now: Date()) {
            fixture.state.followedItems[$0]
        }
        #expect(row.map(\.item.identifier) == [identifier])
        #expect(row.first?.item.title == "Dexter: Resurrection")
        #expect(fixture.library.recordsByID[identifier] == nil, "no title record: the library cannot name it")
    }

    @Test("revocation before input capture scrubs persisted found and throttle state for immediate restore")
    func revocationBeforeInputCaptureScrubsPersistedMonitorState() async throws {
        let suite = suiteName()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let source = MobilePlaybackSource(id: "release", label: "1080p")
        let sources = EpisodeSources([.sources([source]), .sources([source])])
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing), sources: sources,
            writes: writes, seedTitle: false
        )
        let identifier = MediaIdentifier(series.rawValue, .tv)
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 9, unknownRatings: .block)
        _ = resolver.activateKid(identity: "initial-capture", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let seeded = await fixture.state.checkNewEpisodes(
            library: fixture.library, context: fixture.context
        )
        #expect(seeded.map(\.identifier) == [identifier])
        #expect(await sources.requests.count == 1)

        _ = resolver.activateKid(identity: "initial-capture", policy: policy, approved: [])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let denied = await fixture.state.checkNewEpisodes(
            library: fixture.library, context: fixture.context
        )
        #expect(denied.isEmpty)
        #expect(fixture.state.newEpisodes.isEmpty)
        #expect(fixture.state.followedAiring.isEmpty)
        #expect(await sources.requests.count == 1, "revoked input performs no source work")

        _ = resolver.activateKid(identity: "initial-capture", policy: policy, approved: [identifier])
        fixture.library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let restored = await fixture.state.checkNewEpisodes(
            library: fixture.library, context: fixture.context
        )
        #expect(restored.map(\.identifier) == [identifier])
        #expect(await sources.requests.count == 2,
                "revocation scrubbed the old checked throttle, so restoration resolves immediately")
    }

    private struct Fixture {
        let state: MobileAppState
        let library: LibraryModel
        let context: MobileContentContext
        let episodes: EpisodeLibraryModel
    }

    private struct SourceCase {
        let name: String
        let first: MobilePlaybackSourceResolution
        let expectedRequests: Int
    }

    private func makeFixture(suite: String, atlas: AiringLookup, sources: EpisodeSources, writes: Count,
                             newEpisodeWillCommitAiring: (@Sendable () async -> Void)? = nil,
                             newEpisodeWillCommitNotification: (@MainActor @Sendable () async -> Void)? = nil,
                             newEpisodeWillPublish: (@Sendable () async -> Void)? = nil,
                             newEpisodeWillReadStanding: (@Sendable () async -> Void)? = nil,
                             episodeCount: Int = 2, seedTitle: Bool = true) async throws
        -> Fixture {
        let episodes = try EpisodeLibraryModel(path: ":memory:", deviceID: "mobile-new-episode")
        let item = MediaItem(identifier: MediaIdentifier(series.rawValue, .tv), title: "Dexter: Resurrection",
                             overview: "", posterPath: "/dexter.jpg", backdropPath: nil,
                             voteAverage: 0, releaseDate: nil)
        try await episodes.note(detail(for: item, episodeCount: episodeCount))
        #expect(try await episodes.record(series: item, season: 1, episode: 1, progress: 1))
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: NoNetworkHTTP(), addonHTTP: NewEpisodeManifestHTTP(),
            playbackSources: sources,
            airing: { await atlas.lookup($0) }, newEpisodeSuiteName: suite,
            newEpisodeDidWrite: { writes.increment() },
            newEpisodeWillCommitAiring: newEpisodeWillCommitAiring,
            newEpisodeWillCommitNotification: newEpisodeWillCommitNotification,
            newEpisodeWillPublish: newEpisodeWillPublish,
            newEpisodeWillReadStanding: newEpisodeWillReadStanding,
            testingLibrarySeed: seedTitle
                ? [LibraryRecord(id: item.identifier, status: .watchlist, addedAt: Date(),
                                 title: item.title, posterPath: item.posterPath, at: Date())]
                : [],
            testingEpisodes: episodes
        )
        let library = try #require(state.library)
        await library.refresh()
        if seedTitle {
            #expect(library.watchlist.contains { $0.id == item.identifier },
                    "the production-path fixture must admit its seeded Watchlist series as a follow candidate")
        } else {
            #expect(library.recordsByID[item.identifier] == nil,
                    "the authority regression needs a real episode-only title with no library revision fallback")
        }
        return Fixture(
            state: state, library: library, context: MobileContentContext(state: state, library: library),
            episodes: episodes
        )
    }

    private func makeTwoEpisodeOnlyFixture(
        suite: String, identifiers: [MediaIdentifier], atlas: MultipleAiringLookup,
        sources: EpisodeSources, writes: Count
    ) async throws -> Fixture {
        let episodes = try EpisodeLibraryModel(path: ":memory:", deviceID: "mobile-new-episode-pair")
        for id in identifiers {
            let item = MediaItem(
                identifier: id, title: "Series \(id.id.rawValue)", overview: "",
                posterPath: "/\(id.id.rawValue).jpg", backdropPath: nil,
                voteAverage: 0, releaseDate: nil
            )
            try await episodes.note(detail(for: item))
            #expect(try await episodes.record(series: item, season: 1, episode: 1, progress: 1))
        }
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: NoNetworkHTTP(), playbackSources: sources,
            airing: { await atlas.lookup($0) }, newEpisodeSuiteName: suite,
            newEpisodeDidWrite: { writes.increment() }, testingLibrarySeed: [], testingEpisodes: episodes
        )
        let library = try #require(state.library)
        await library.refresh()
        #expect(identifiers.allSatisfy { library.recordsByID[$0] == nil })
        return Fixture(
            state: state, library: library,
            context: MobileContentContext(state: state, library: library), episodes: episodes
        )
    }

    private struct NotificationRig {
        let suite: String
        let fixture: Fixture
        let sources: EpisodeSources
        let writes: Count
    }

    private func notificationFixture() async throws -> NotificationRig {
        let suite = suiteName()
        let source = MobilePlaybackSource(id: "release", label: "1080p")
        let sources = EpisodeSources([.sources([source]), .sources([source])])
        let writes = Count()
        let fixture = try await makeFixture(
            suite: suite, atlas: AiringLookup(series: series, answer: airing), sources: sources, writes: writes
        )
        return NotificationRig(suite: suite, fixture: fixture, sources: sources, writes: writes)
    }

    private func suiteName() -> String { "den.mobile-new-episode.\(UUID().uuidString)" }

    private var airing: SeriesAiring {
        airingEpisode(2)
    }

    private func airingEpisode(_ episode: Int) -> SeriesAiring {
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return SeriesAiring(status: .running, service: "Paramount+", next: nil,
                            previous: .init(season: 1, episode: episode,
                                            date: TMDBDate.parse(formatter.string(from: yesterday))!),
                            seasonPremiere: nil)
    }

    private func detail(for item: MediaItem, episodeCount: Int = 2) -> MediaDetail {
        MediaDetail(identifier: item.identifier, title: item.title, overview: "", tagline: nil,
                    posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil, genres: [], runtime: 45,
                    status: "Returning Series", homepage: nil,
                    seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "",
                                     posterPath: nil, episodeCount: episodeCount, airDate: nil)],
                    originalLanguage: "en", lastEpisodeToAir: EpisodeCoord(season: 1, episode: 1))
    }
}

private final class Count: Sendable {
    private let value = Mutex(0)
    func increment() { value.withLock { $0 += 1 } }
    var current: Int { value.withLock { $0 } }
}

@MainActor
private final class NotificationCommitActionBox {
    var action: (@MainActor () async -> Void)?

    func run() async { await action?() }
}

private actor AsyncGate {
    private var open = false
    private var held = false
    private var blocked: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        guard !open else { return }
        held = true
        await withCheckedContinuation { blocked.append($0) }
    }

    func waitUntilHeld(for timeout: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !held, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return held
    }

    func release() {
        open = true
        let waiting = blocked
        blocked.removeAll()
        waiting.forEach { $0.resume() }
    }
}

private actor PhaseResult<Value: Sendable> {
    private var result: Value?

    func complete(_ value: Value) { result = value }

    func value(for timeout: Duration) async -> Value? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while result == nil, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return result
    }
}

private actor AiringLookup {
    private let series: TMDBID
    private var answer: SeriesAiring
    private let gate: AsyncGate?
    private(set) var calls = 0

    init(series: TMDBID, answer: SeriesAiring, gate: AsyncGate? = nil) {
        self.series = series
        self.answer = answer
        self.gate = gate
    }

    func lookup(_ refs: [AiringRef]) async -> [TMDBID: SeriesAiring] {
        calls += 1
        let answer = self.answer
        if calls == 1, let gate { await gate.hold() }
        return refs.contains(where: { $0.tmdb == series.rawValue }) ? [series: answer] : [:]
    }

    func replace(answer: SeriesAiring) { self.answer = answer }
}

private actor MultipleAiringLookup {
    private let answers: [TMDBID: SeriesAiring]
    private(set) var calls = 0

    init(_ answers: [TMDBID: SeriesAiring]) { self.answers = answers }

    func lookup(_ refs: [AiringRef]) -> [TMDBID: SeriesAiring] {
        calls += 1
        let identifiers = Set(refs.map(\.tmdb))
        return answers.filter { identifiers.contains($0.key.rawValue) }
    }
}

private actor EpisodeSources: MobilePlaybackSourceResolving {
    private var results: [MobilePlaybackSourceResolution]
    private let gate: AsyncGate?
    private let gateIdentifier: MediaIdentifier?
    private(set) var requests: [MobilePlaybackSourceRequest] = []

    init(_ results: [MobilePlaybackSourceResolution], gate: AsyncGate? = nil,
         gateIdentifier: MediaIdentifier? = nil) {
        self.results = results
        self.gate = gate
        self.gateIdentifier = gateIdentifier
    }

    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution {
        requests.append(request)
        if let gate,
           gateIdentifier.map({ $0 == request.identifier }) ?? (requests.count == 1) {
            await gate.hold()
        }
        return results.isEmpty ? .failed("No fixture result") : results.removeFirst()
    }

    func waitUntilRequestCount(_ count: Int, for timeout: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while requests.count < count, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return requests.count >= count
    }

    func availability(_ request: MobilePlaybackSourceRequest) async -> StreamAvailabilityState { .unknown }
}

@MainActor
private final class TestNotificationCenter: MobileNewEpisodeNotificationCenter {
    enum Failure: Error { case add }

    var status: UNAuthorizationStatus
    private var failures: Int
    private let authorizationGate: AsyncGate?
    private let addGate: AsyncGate?
    private(set) var addCalls = 0
    private(set) var withdrawn: [String] = []
    private(set) var activeRequestIDs = Set<String>()

    init(status: UNAuthorizationStatus, failures: Int = 0,
         authorizationGate: AsyncGate? = nil, addGate: AsyncGate? = nil) {
        self.status = status
        self.failures = failures
        self.authorizationGate = authorizationGate
        self.addGate = addGate
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        if let authorizationGate { await authorizationGate.hold() }
        return status
    }

    func add(_ request: UNNotificationRequest) async throws {
        addCalls += 1
        if failures > 0 {
            failures -= 1
            throw Failure.add
        }
        activeRequestIDs.insert(request.identifier)
        if let addGate { await addGate.hold() }
    }

    func withdraw(_ identifier: String) async {
        withdrawn.append(identifier)
        activeRequestIDs.remove(identifier)
    }
}

private struct NoNetworkHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        return (Data("{}".utf8), response)
    }
}

/// Authority-rotation fixtures install arbitrary example hosts; every one still crosses real manifest validation.
private struct NewEpisodeManifestHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        return (Data(#"{"id":"org.den.new-episode-test","resources":["stream"]}"#.utf8), response)
    }
}
