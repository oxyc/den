import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den
// swiftlint:disable file_length

@MainActor
private func waitForTVCondition(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(3))
    while !condition(), clock.now < deadline {
        try? await Task.sleep(for: .milliseconds(2))
    }
    return condition()
}

@MainActor
private final class TVContentPermission {
    var allowed = true
}

@MainActor
private final class TVFinalReceiptGate {
    private let holdsFirst: Bool
    private var decisions: [Bool]
    private var arrivals = 0
    private var completions = 0
    private var continuation: CheckedContinuation<Void, Never>?

    init(holdsFirst: Bool = false, decisions: [Bool]) {
        self.holdsFirst = holdsFirst
        self.decisions = decisions
    }

    func persist(_ operation: @escaping @MainActor @Sendable () async -> Bool) async -> Bool {
        arrivals += 1
        if holdsFirst, arrivals == 1 { await withCheckedContinuation { continuation = $0 } }
        let decision = decisions.isEmpty ? true : decisions.removeFirst()
        let accepted = decision ? await operation() : false
        completions += 1
        return accepted
    }

    func waitForArrivals(_ count: Int) async {
        guard await waitForTVCondition({ self.arrivals >= count }) else {
            Issue.record("Timed out waiting for receipt persistence arrival \(count); observed \(arrivals)")
            return
        }
    }
    func waitForCompletions(_ count: Int) async {
        guard await waitForTVCondition({ self.completions >= count }) else {
            Issue.record("Timed out waiting for receipt persistence completion \(count); observed \(completions)")
            return
        }
    }
    func release() { continuation?.resume(); continuation = nil }
    func count() -> Int { arrivals }
}

@MainActor
private final class TVNextLookupGate {
    private var arrivals = 0
    private var completions = 0
    private var continuation: CheckedContinuation<BingeCoordinator.NextUp, Never>?

    func resolve() async -> BingeCoordinator.NextUp {
        arrivals += 1
        let outcome = await withCheckedContinuation { continuation = $0 }
        completions += 1
        return outcome
    }

    func waitForArrival() async {
        guard await waitForTVCondition({ self.arrivals >= 1 }) else {
            Issue.record("Timed out waiting for next-episode lookup arrival; observed \(arrivals)")
            return
        }
    }
    func waitForCompletion() async {
        guard await waitForTVCondition({ self.completions >= 1 }) else {
            Issue.record("Timed out waiting for next-episode lookup completion; observed \(completions)")
            return
        }
    }
    func release(_ outcome: BingeCoordinator.NextUp) {
        continuation?.resume(returning: outcome)
        continuation = nil
    }
}

@MainActor
private final class TVParentalGate {
    private var arrivals = 0
    private var continuation: CheckedContinuation<Bool, Never>?

    func check(_ identifier: MediaIdentifier) async -> Bool {
        _ = identifier
        arrivals += 1
        return await withCheckedContinuation { continuation = $0 }
    }

    func waitForArrivals(_ count: Int) async {
        guard await waitForTVCondition({ self.arrivals >= count && self.continuation != nil }) else {
            Issue.record("Timed out waiting for parental gate arrival \(count); observed \(arrivals), request held: \(continuation != nil)")
            return
        }
    }

    func release(blocked: Bool) {
        continuation?.resume(returning: blocked)
        continuation = nil
    }
}

@MainActor
@Suite("tvOS dismissed final progress")
struct TVDismissedProgressReceiptTests {
    @Test("movie dismissal retries one-at-a-time through durable storage", .timeLimit(.minutes(1)))
    func movieRetryRecovery() async throws {
        try await withFixture("movie-retry") { fixture in
            let movie = MediaIdentifier(629_001, .movie)
            let item = MediaItem(identifier: movie, title: "Receipt movie", overview: "", posterPath: nil,
                                 backdropPath: nil, voteAverage: 0, releaseDate: nil)
            #expect(await fixture.session.library.addToWatchlist(item))
            let gate = TVFinalReceiptGate(decisions: [false, false, true])
            let receipt = self.receipt(
                fixture, id: movie, progress: 0.6, seconds: 1_440, persist: gate.persist
            )
            let router = Router()

            router.submitFinalProgress(receipt)
            router.submitFinalProgress(receipt)
            await gate.waitForCompletions(1)
            await waitForRecovery(router)
            #expect(router.dismissedProgressRetryAvailable)

            router.retryDismissedProgress()
            router.retryDismissedProgress()
            await gate.waitForCompletions(2)
            await waitForRecovery(router)
            #expect(router.dismissedProgressRetryAvailable,
                    "a second refusal must restore a focusable recovery choice")

            router.retryDismissedProgress()
            router.retryDismissedProgress()
            await gate.waitForCompletions(3)
            await waitForRecoveryDismissal(router)

            let reopened = try SQLiteLibraryStore(path: fixture.libraryPath)
            let saved = try #require(await reopened.item(movie))
            #expect(saved.progress.value == 0.6)
            #expect(saved.timeSeconds == 1_440)
            #expect(saved.playing == false)
            #expect(gate.count() == 3, "duplicate close and Retry actions each coalesce to one attempt")
        }
    }

    @Test("Leave Unsaved abandons the receipt without writing", .timeLimit(.minutes(1)))
    func abandonRecovery() async throws {
        try await withFixture("abandon") { fixture in
            let movie = MediaIdentifier(629_002, .movie)
            let gate = TVFinalReceiptGate(decisions: [false])
            let router = Router()
            router.submitFinalProgress(receipt(
                fixture, id: movie, progress: 0.4, seconds: 900, persist: gate.persist
            ))
            await gate.waitForCompletions(1)
            await waitForRecovery(router)
            router.abandonDismissedProgress()

            #expect(!router.dismissedProgressRecoveryPresented)
            #expect(!router.dismissedProgressRetryAvailable)
            #expect(await fixture.session.library.durableRecord(movie) == nil)
        }
    }

    @Test("a held rejection cannot republish recovery after the profile shell resets", .timeLimit(.minutes(1)))
    func profileResetInvalidatesHeldRejection() async throws {
        try await withFixture("profile-reset") { fixture in
            let gate = TVFinalReceiptGate(holdsFirst: true, decisions: [false])
            let router = Router()
            router.submitFinalProgress(receipt(
                fixture, id: MediaIdentifier(629_003, .movie), progress: 0.4, seconds: 900,
                persist: gate.persist
            ))
            await gate.waitForArrivals(1)
            #expect(router.dismissedProgressAttemptsInFlight == 1)
            router.prepareForProfileSwitch()
            #expect(router.dismissedProgressAttemptsInFlight == 0,
                    "profile reset must cancel and release the shell-owned attempt")
            gate.release()
            await gate.waitForCompletions(1)
            for _ in 0..<20 { await Task.yield() }

            #expect(!router.dismissedProgressRecoveryPresented)
            #expect(!router.dismissedProgressRetryAvailable)
        }
    }

    @Test("profile replacement refuses a held final write without publishing recovery", .timeLimit(.minutes(1)))
    func profileReplacementRefusesHeldWrite() async throws {
        try await withFixture("profile-authority") { fixture in
            let movie = MediaIdentifier(629_008, .movie)
            let gate = TVFinalReceiptGate(holdsFirst: true, decisions: [true])
            let router = Router()
            router.submitFinalProgress(receipt(
                fixture, id: movie, progress: 0.45, seconds: 1_080, persist: gate.persist
            ))
            await gate.waitForArrivals(1)

            fixture.replaceProfileAuthority()
            gate.release()
            await gate.waitForCompletions(1)
            for _ in 0..<20 { await Task.yield() }

            #expect(!router.dismissedProgressRecoveryPresented)
            #expect(!router.dismissedProgressRetryAvailable)
            #expect(await fixture.session.library.store.item(movie) == nil)
        }
    }

    @Test("a held old rejection cannot cover or clear a newer playback receipt", .timeLimit(.minutes(1)))
    func newerPlaybackOwnsRecovery() async throws {
        try await withFixture("newer-playback") { fixture in
            let oldID = MediaIdentifier(629_004, .movie)
            let newID = MediaIdentifier(629_005, .movie)
            let oldGate = TVFinalReceiptGate(holdsFirst: true, decisions: [false])
            let newGate = TVFinalReceiptGate(decisions: [false, true])
            let router = Router()
            router.submitFinalProgress(receipt(
                fixture, id: oldID, progress: 0.3, seconds: 600, persist: oldGate.persist
            ))
            await oldGate.waitForArrivals(1)

            router.submitFinalProgress(receipt(
                fixture, id: newID, progress: 0.7, seconds: 1_800, persist: newGate.persist
            ))
            await newGate.waitForCompletions(1)
            await waitForRecovery(router)
            oldGate.release()
            await oldGate.waitForCompletions(1)
            for _ in 0..<20 { await Task.yield() }
            #expect(router.dismissedProgressRecoveryPresented,
                    "the old completion cannot dismiss the newer receipt's recovery")

            router.retryDismissedProgress()
            await newGate.waitForCompletions(2)
            await waitForRecoveryDismissal(router)
            #expect(newGate.count() == 2, "Retry remains bound to the newest receipt")
            #expect(oldGate.count() == 1)
            #expect(await fixture.session.library.durableRecord(newID)?.progress.value == 0.7)
            #expect(await fixture.session.library.durableRecord(oldID) == nil)
        }
    }

    @Test("episode dismissal retries through the canonical on-disk row", .timeLimit(.minutes(1)))
    func episodeRetryDurableReadback() async throws {
        try await withFixture("episode-retry") { fixture in
            let series = MediaIdentifier(629_006, .tv)
            let gate = TVFinalReceiptGate(decisions: [false, true])
            let receipt = DismissedPlaybackReceipt(
                target: PlaybackProgressTarget(fixture.session, subject: series), mediaID: series,
                season: 1, episode: 2, seriesItem: MediaItem(
                    identifier: series, title: "Receipt series", overview: "", posterPath: nil,
                    backdropPath: nil, voteAverage: 0, releaseDate: nil
                ), episodeStillPath: "/still.jpg", chosenStreamID: "release-629",
                progress: 0.55, seconds: 1_320, persistReceipt: gate.persist
            )
            let router = Router()
            router.submitFinalProgress(receipt)
            await gate.waitForCompletions(1)
            await waitForRecovery(router)
            router.retryDismissedProgress()
            await gate.waitForCompletions(2)
            await waitForRecoveryDismissal(router)

            let reopened = EpisodeProgressStore(path: fixture.episodePath, defaults: fixture.defaults)
            let saved = try #require(reopened.playbackReceipt(series: series, season: 1, episode: 2))
            #expect(saved.progress == 0.55)
            #expect(saved.seconds == 1_320)
            #expect(saved.playing == false)
        }
    }

    @Test("persistent paired profile retries through its production SQLite store", .timeLimit(.minutes(1)))
    func pairedProfileRetry() async throws {
        try await withFixture("paired-retry", paired: true) { fixture in
            let movie = MediaIdentifier(629_007, .movie)
            let gate = TVFinalReceiptGate(decisions: [false, true])
            let router = Router()
            router.submitFinalProgress(receipt(
                fixture, id: movie, progress: 0.65, seconds: 1_560, persist: gate.persist
            ))
            await gate.waitForCompletions(1)
            await waitForRecovery(router)
            router.retryDismissedProgress()
            await gate.waitForCompletions(2)
            await waitForRecoveryDismissal(router)

            #expect(fixture.session.capabilities == .persistentOwner)
            let reopened = try SQLiteLibraryStore(path: fixture.libraryPath)
            let saved = try #require(await reopened.item(movie))
            #expect(saved.progress.value == 0.65)
            #expect(saved.timeSeconds == 1_560)
            #expect(saved.playing == false)
        }
    }

    @Test("recovery and lookup copy is translated in every supported non-English locale")
    func localizedRecoveryCopy() throws {
        let appBundle = Bundle.main
        let esURL = try #require(appBundle.url(forResource: "es", withExtension: "lproj"))
        let svURL = try #require(appBundle.url(forResource: "sv", withExtension: "lproj"))
        let es = try #require(Bundle(url: esURL))
        let sv = try #require(Bundle(url: svURL))

        #expect(es.localizedString(forKey: "Progress not saved", value: nil, table: nil)
                == "El progreso no se guardó")
        #expect(es.localizedString(forKey: "Try Again", value: nil, table: nil) == "Inténtalo de nuevo")
        #expect(es.localizedString(forKey: "Leave Unsaved", value: nil, table: nil) == "Dejar sin guardar")
        #expect(sv.localizedString(forKey: "Progress not saved", value: nil, table: nil)
                == "Förloppet sparades inte")
        #expect(sv.localizedString(forKey: "Try Again", value: nil, table: nil) == "Försök igen")
        #expect(sv.localizedString(forKey: "Leave Unsaved", value: nil, table: nil) == "Lämna osparat")
        let message = "Your progress couldn’t be saved. Try again before continuing."
        #expect(es.localizedString(forKey: message, value: nil, table: nil)
                == "No se pudo guardar tu progreso. Inténtalo de nuevo antes de continuar.")
        #expect(sv.localizedString(forKey: message, value: nil, table: nil)
                == "Ditt förlopp kunde inte sparas. Försök igen innan du fortsätter.")
        let lookup = "Checking for the next episode…"
        #expect(es.localizedString(forKey: lookup, value: nil, table: nil)
                == "Comprobando si hay un episodio siguiente…")
        #expect(sv.localizedString(forKey: lookup, value: nil, table: nil)
                == "Letar efter nästa avsnitt…")
    }

    @Test("a retained receipt does not retain retired profile stores")
    func receiptIsIndependentOfRetiredResources() async {
        let rig = ReceiptLifetimeRig.make()
        let receipt = rig.receipt
        rig.household.activate(Fixture.replacementSession(defaults: rig.defaults))
        for _ in 0..<20 where rig.references.session != nil || rig.references.library != nil
            || rig.references.episodes != nil {
            await Task.yield()
        }

        #expect(rig.references.session == nil)
        #expect(rig.references.library == nil)
        #expect(rig.references.episodes == nil)
        #expect(await receipt.attempt() == .authorityLost)
        rig.defaults.removePersistentDomain(forName: rig.defaultsName)
    }

    @Test("play-elsewhere pause does not freeze the later dismissal position", .timeLimit(.minutes(1)))
    func nonterminalPauseThenFinalPosition() async throws {
        try await withFixture("pause-then-dismiss") { fixture in
            let series = MediaIdentifier(629_010, .tv)
            let url = try #require(URL(string: "https://media.example/s01e02.mkv"))
            let model = PlayerModel(candidates: [url])
            model.sourceEverPlayed = true
            model.progress = PlaybackProgress(time: 600, duration: 2_400)
            let view = PlayerView(candidates: [url], mediaID: series, seasonNumber: 1, episodeNumber: 2)
            let target = PlaybackProgressTarget(fixture.session, subject: series)

            #expect(view.persistProgress(model: model, target: target),
                    "the nonterminal play-elsewhere pause saves ordinary progress")
            #expect(view.finalProgressReceipt == nil, "a live paused player must not freeze a final receipt")

            model.progress = PlaybackProgress(time: 1_800, duration: 2_400)
            let final = view.captureFinalProgressReceipt(
                target: target, mediaID: series,
                fraction: 0.75, seconds: 1_800, chosenStreamID: nil
            )
            #expect(await final.attempt() == .accepted)
            let saved = try #require(fixture.session.episodeProgress.playbackReceipt(
                series: series, season: 1, episode: 2
            ))
            #expect(saved.progress == 0.75)
            #expect(saved.seconds == 1_800)
            #expect(saved.playing == false)
        }
    }

    private func receipt(_ fixture: Fixture, id: MediaIdentifier, progress: Double, seconds: Double,
                         persist: @escaping TVFinalReceiptPersistence) -> DismissedPlaybackReceipt {
        DismissedPlaybackReceipt(
            target: PlaybackProgressTarget(fixture.session, subject: id), mediaID: id,
            season: nil, episode: nil, seriesItem: nil, episodeStillPath: nil,
            chosenStreamID: nil, progress: progress, seconds: seconds, persistReceipt: persist
        )
    }

    private func waitForRecovery(_ router: Router) async {
        await waitUntil("the rejected receipt recovery to appear") {
            router.dismissedProgressRecoveryPresented
        }
    }

    private func waitForRecoveryDismissal(_ router: Router) async {
        await waitUntil("the settled receipt recovery to disappear") {
            !router.dismissedProgressRecoveryPresented
        }
    }

    private func waitUntil(_ description: String, condition: @escaping @MainActor () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while !condition(), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        if !condition() { Issue.record("Timed out waiting for \(description)") }
    }

    private func withFixture(_ label: String, paired: Bool = false,
                             run: (Fixture) async throws -> Void) async throws {
        let fixture = try await Fixture.open(label, paired: paired)
        do {
            try await run(fixture)
        } catch {
            await fixture.retireAndRemove()
            throw error
        }
        await fixture.retireAndRemove()
    }
}

@MainActor
@Suite("tvOS owned next-episode handoff")
struct TVNextEpisodeHandoffTests { // swiftlint:disable:this type_body_length
    @Test("a held lookup is single-flight and cannot publish after dismissal", .timeLimit(.minutes(1)))
    func heldLookupCancellation() async throws {
        let gate = TVNextLookupGate()
        let request = TVNextEpisodeRequest()
        let next = PlayRoute(
            candidates: [try #require(URL(string: "https://media.example/s01e02.mkv"))],
            mediaID: MediaIdentifier(504_001, .tv), seasonNumber: 1, episodeNumber: 2
        )
        var received: [PlayRoute] = []
        let firstStarted = request.start(resolve: gate.resolve, receive: { outcome in
            if case .ready(let route) = outcome { received.append(route) }
        })
        let duplicateStarted = request.start(resolve: { .finale }, receive: { _ in })
        #expect(firstStarted)
        #expect(!duplicateStarted, "duplicate Next shares the owned request")
        await gate.waitForArrival()

        request.cancel()
        gate.release(.ready(next))
        await gate.waitForCompletion()

        #expect(received.isEmpty, "a resolver that completes after cancellation cannot publish its route")
        #expect(!request.isRunning)
    }

    @Test("accepted local episode receipt releases only after the old cover closes", .timeLimit(.minutes(1)))
    func acceptedLocalEpisode() async throws {
        try await withFixture("next-accepted") { fixture in
            let series = MediaIdentifier(504_002, .tv)
            let gate = TVFinalReceiptGate(holdsFirst: true, decisions: [true])
            let router = Router()
            let current = route(series, episode: 1)
            let next = route(series, episode: 2, automatic: true)
            router.play(current)
            let claim = try #require(router.claimPlaybackForNextEpisode(current.id))
            let receipt = episodeReceipt(fixture, series: series, episode: 1, gate: gate)

            router.queueAutoAdvance(next, after: receipt, owning: claim)
            await gate.waitForArrivals(1)
            router.playRoute = nil
            router.playerClosed(current.id)
            #expect(router.playRoute == nil, "the next route waits for durable acceptance")

            gate.release()
            await gate.waitForCompletions(1)
            await waitForRoute(next.id, in: router)
            let saved = try #require(fixture.session.episodeProgress.playbackReceipt(
                series: series, season: 1, episode: 1
            ))
            #expect(saved.progress == 0.75 && saved.seconds == 1_800 && saved.playing == false)
            #expect(router.consecutiveAutoAdvances == 1)
        }
    }

    @Test("paired-store rejection stays held until Retry accepts", .timeLimit(.minutes(1)))
    func pairedRetry() async throws {
        try await withFixture("next-paired-retry", paired: true) { fixture in
            let series = MediaIdentifier(504_003, .tv)
            let gate = TVFinalReceiptGate(decisions: [false, true])
            let router = Router()
            let current = route(series, episode: 4)
            let next = route(series, episode: 5)
            router.play(current)
            let claim = try #require(router.claimPlaybackForNextEpisode(current.id))
            router.queueAutoAdvance(next, after: episodeReceipt(
                fixture, series: series, episode: 4, gate: gate
            ), owning: claim)
            router.playRoute = nil
            router.playerClosed(current.id)

            await gate.waitForCompletions(1)
            await waitForRecovery(router)
            #expect(router.playRoute == nil)
            router.retryDismissedProgress()
            router.retryDismissedProgress()
            await gate.waitForCompletions(2)
            await waitForRoute(next.id, in: router)
            #expect(gate.count() == 2, "repeated Retry cannot start parallel persistence")

            let reopened = EpisodeProgressStore(path: fixture.episodePath, defaults: fixture.defaults)
            let saved = try #require(reopened.playbackReceipt(series: series, season: 1, episode: 4))
            #expect(saved.progress == 0.75 && saved.seconds == 1_800)
        }
    }

    @Test("Leave Unsaved releases the exact held route", .timeLimit(.minutes(1)))
    func abandonRecovery() async throws {
        try await withFixture("next-abandon") { fixture in
            let series = MediaIdentifier(504_004, .tv)
            let gate = TVFinalReceiptGate(decisions: [false])
            let router = Router()
            let current = route(series, episode: 7)
            let next = route(series, episode: 8)
            router.play(current)
            let claim = try #require(router.claimPlaybackForNextEpisode(current.id))
            router.queueAutoAdvance(next, after: episodeReceipt(
                fixture, series: series, episode: 7, gate: gate
            ), owning: claim)
            router.playRoute = nil
            router.playerClosed(current.id)
            await gate.waitForCompletions(1)
            await waitForRecovery(router)

            router.abandonDismissedProgress()
            await waitForRoute(next.id, in: router)
            #expect(!router.dismissedProgressRecoveryPresented)
            #expect(fixture.session.episodeProgress.playbackReceipt(
                series: series, season: 1, episode: 7
            ) == nil)
        }
    }

    @Test("a newer playback invalidates the old continuation but keeps its receipt recoverable",
          .timeLimit(.minutes(1)))
    func newerPlaybackWins() async throws {
        try await withFixture("next-newer-playback") { fixture in
            let series = MediaIdentifier(504_005, .tv)
            let gate = TVFinalReceiptGate(holdsFirst: true, decisions: [false])
            let router = Router()
            let current = route(series, episode: 1)
            let abandoned = route(series, episode: 2)
            let newer = PlayRoute(
                candidates: [try #require(URL(string: "https://media.example/movie-b.mkv"))],
                mediaID: MediaIdentifier(504_006, .movie)
            )
            router.play(current)
            let claim = try #require(router.claimPlaybackForNextEpisode(current.id))
            router.queueAutoAdvance(abandoned, after: episodeReceipt(
                fixture, series: series, episode: 1, gate: gate
            ), owning: claim)
            await gate.waitForArrivals(1)
            router.playRoute = nil
            router.playerClosed(current.id)
            router.play(newer)

            gate.release()
            await gate.waitForCompletions(1)
            await waitForRecovery(router)
            router.abandonDismissedProgress()

            #expect(router.playRoute?.id == newer.id)
            router.advanceIfPending()
            #expect(router.playRoute?.id == newer.id, "old A is never queued behind newer B")
        }
    }

    @Test("profile replacement cancels a held continuation and its late completion", .timeLimit(.minutes(1)))
    func profileReplacement() async throws {
        try await withFixture("next-profile") { fixture in
            let series = MediaIdentifier(504_007, .tv)
            let gate = TVFinalReceiptGate(holdsFirst: true, decisions: [true])
            let router = Router()
            let current = route(series, episode: 1)
            router.play(current)
            let claim = try #require(router.claimPlaybackForNextEpisode(current.id))
            router.queueAutoAdvance(route(series, episode: 2), after: episodeReceipt(
                fixture, series: series, episode: 1, gate: gate
            ), owning: claim)
            await gate.waitForArrivals(1)

            router.prepareForProfileSwitch()
            fixture.replaceProfileAuthority()
            gate.release()
            await gate.waitForCompletions(1)
            for _ in 0..<20 { await Task.yield() }

            #expect(router.playRoute == nil)
            #expect(!router.dismissedProgressRecoveryPresented)
            router.advanceIfPending()
            #expect(router.playRoute == nil)
        }
    }

    @Test("terminal receipt acceptance is cached across a later handoff", .timeLimit(.minutes(1)))
    func acceptedReceiptIsCached() async throws {
        try await withFixture("next-cached-receipt") { fixture in
            let series = MediaIdentifier(504_008, .tv)
            let gate = TVFinalReceiptGate(decisions: [true])
            let router = Router()
            let current = route(series, episode: 1)
            let next = route(series, episode: 2)
            let receipt = episodeReceipt(fixture, series: series, episode: 1, gate: gate)
            router.play(current)
            router.submitFinalProgress(receipt)
            await gate.waitForCompletions(1)
            await waitUntil("the first accepted receipt attempt to retire") {
                router.dismissedProgressAttemptsInFlight == 0
            }
            let claim = try #require(router.claimPlaybackForNextEpisode(current.id))
            router.queueAutoAdvance(next, after: receipt, owning: claim)
            router.playRoute = nil
            router.playerClosed(current.id)
            await waitForRoute(next.id, in: router)

            #expect(await receipt.attempt() == .accepted)
            #expect(gate.count() == 1, "a settled handoff adds no duplicate persistence")
            #expect(!receipt.canRetry)
        }
    }

    @Test("Still Watching Continue retains the barrier through Retry and Leave Unsaved",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func stillWatchingRecovery(abandon: Bool) async throws {
        try await withFixture(abandon ? "prompt-abandon" : "prompt-retry") { fixture in
            let series = MediaIdentifier(abandon ? 504_009 : 504_010, .tv)
            let gate = TVFinalReceiptGate(decisions: abandon ? [false] : [false, true])
            let router = Router()
            let current = route(series, episode: 2)
            let next = route(series, episode: 3, automatic: true)
            router.play(current)
            router.askStillWatching(next)
            let claim = try #require(router.claimPlaybackForNextEpisode(current.id))
            router.continueWatching(after: episodeReceipt(
                fixture, series: series, episode: 2, gate: gate
            ), owning: claim)
            router.playRoute = nil
            router.playerClosed(current.id)
            await gate.waitForCompletions(1)
            await waitForRecovery(router)
            #expect(router.playRoute == nil)

            if abandon {
                router.abandonDismissedProgress()
            } else {
                router.retryDismissedProgress()
                await gate.waitForCompletions(2)
            }
            await waitForRoute(next.id, in: router)
            #expect(router.consecutiveAutoAdvances == 0,
                    "Continue is deliberate even when its final receipt needed recovery")
        }
    }

    @Test("accepted continuation still passes the parental gate before presentation", .timeLimit(.minutes(1)))
    func parentalGateAfterReceipt() async throws {
        try await withFixture("next-parental") { fixture in
            let series = MediaIdentifier(504_011, .tv)
            let receiptGate = TVFinalReceiptGate(decisions: [true])
            let parental = TVParentalGate()
            let router = Router()
            router.parentalGate = parental.check
            let current = route(series, episode: 1)
            let next = route(series, episode: 2, automatic: true)
            router.play(current)
            let firstAdmission = try #require(router.gateCheck)
            await parental.waitForArrivals(1)
            parental.release(blocked: false)
            await firstAdmission.value
            let claim = try #require(router.claimPlaybackForNextEpisode(current.id))
            router.queueAutoAdvance(next, after: episodeReceipt(
                fixture, series: series, episode: 1, gate: receiptGate
            ), owning: claim)
            router.playRoute = nil
            router.playerClosed(current.id)
            await receiptGate.waitForCompletions(1)

            await parental.waitForArrivals(2)
            #expect(router.playRoute == nil, "receipt acceptance cannot bypass the policy decision")
            parental.release(blocked: true)
            await router.gateCheck?.value
            #expect(router.playRoute == nil && router.blockedPlay?.id == next.id)
            router.resumeBlockedPlay()
            #expect(router.playRoute?.id == next.id)
        }
    }

    @Test("a newer manual play fences a receipt-released route held in the parental gate", .timeLimit(.minutes(1)))
    func newerPlayWhileParentalGateIsHeld() async throws {
        try await withFixture("next-parental-newer") { fixture in
            let series = MediaIdentifier(504_012, .tv)
            let receiptGate = TVFinalReceiptGate(decisions: [true])
            let parental = TVParentalGate()
            let router = Router()
            let current = route(series, episode: 1)
            let abandoned = route(series, episode: 2, automatic: true)
            let newer = PlayRoute(
                candidates: [try #require(URL(string: "https://media.example/newer-sample.mkv"))]
            )
            router.play(current)
            let claim = try #require(router.claimPlaybackForNextEpisode(current.id))
            router.parentalGate = parental.check
            router.queueAutoAdvance(abandoned, after: episodeReceipt(
                fixture, series: series, episode: 1, gate: receiptGate
            ), owning: claim)
            router.playRoute = nil
            router.playerClosed(current.id)
            await receiptGate.waitForCompletions(1)
            await parental.waitForArrivals(1)
            let abandonedAdmission = router.gateCheck

            router.play(newer)
            parental.release(blocked: false)
            await abandonedAdmission?.value

            #expect(router.playRoute?.id == newer.id)
            router.advanceIfPending()
            #expect(router.playRoute?.id == newer.id,
                    "an allowed late policy result cannot publish abandoned A behind newer B")
        }
    }

    @Test("content authority lost while the receipt is held drops the continuation", .timeLimit(.minutes(1)))
    func contentAuthorityLost() async throws {
        try await withFixture("next-content-authority") { fixture in
            let series = MediaIdentifier(504_013, .tv)
            let receiptGate = TVFinalReceiptGate(holdsFirst: true, decisions: [true])
            let router = Router()
            let contentPermission = TVContentPermission()
            router.permitsContent = { contentPermission.allowed }
            let current = route(series, episode: 1)
            router.play(current)
            let claim = try #require(router.claimPlaybackForNextEpisode(current.id))
            router.queueAutoAdvance(route(series, episode: 2), after: episodeReceipt(
                fixture, series: series, episode: 1, gate: receiptGate
            ), owning: claim)
            await receiptGate.waitForArrivals(1)
            router.playRoute = nil
            router.playerClosed(current.id)

            contentPermission.allowed = false
            receiptGate.release()
            await receiptGate.waitForCompletions(1)
            await waitUntil("the accepted receipt attempt to retire after content authority loss") {
                router.dismissedProgressAttemptsInFlight == 0
            }
            #expect(router.playRoute == nil)

            contentPermission.allowed = true
            router.advanceIfPending()
            #expect(router.playRoute == nil, "restoring admission cannot revive the discarded continuation")
        }
    }

    @Test("finale, unaired, no-source and lookup failures remain typed without a route")
    func typedNonReadyOutcomes() async {
        let request = TVNextEpisodeRequest()
        let outcomes: [BingeCoordinator.NextUp] = [
            .finale, .unaired(Date(timeIntervalSince1970: 1_800_000_000)),
            .noSources(season: 2, episode: 9), .lookupFailed,
        ]
        var received = 0
        for outcome in outcomes {
            let delivered = await withCheckedContinuation { continuation in
                let started = request.start(resolve: { outcome }, receive: { value in
                    if case .ready = value { Issue.record("a non-ready outcome invented a route") }
                    received += 1
                    continuation.resume(returning: true)
                })
                if !started { continuation.resume(returning: false) }
            }
            #expect(delivered)
        }
        #expect(received == outcomes.count)
    }

    @Test("natural completion recovers only lookup and known no-source failures")
    func naturalRecoveryPolicy() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let route = PlayRoute(candidates: [try #require(URL(string: "https://media.example/next.mkv"))])
        #expect(NaturalNextEpisodeRecovery(.lookupFailed) == .lookupFailed)
        #expect(NaturalNextEpisodeRecovery(.noSources(season: 3, episode: 7))
                == .noSources(season: 3, episode: 7))
        #expect(NaturalNextEpisodeRecovery(.ready(route)) == nil)
        #expect(NaturalNextEpisodeRecovery(.finale) == nil)
        #expect(NaturalNextEpisodeRecovery(.unaired(date)) == nil)
    }

    @Test("a natural lookup failure releases the owned request for a successful retry")
    func naturalLookupRetry() async throws {
        let router = Router()
        let current = route(MediaIdentifier(504_014, .tv), episode: 1)
        let next = route(MediaIdentifier(504_014, .tv), episode: 2, automatic: true)
        router.play(current)
        let claim = try #require(router.claimPlaybackForNextEpisode(current.id))
        let request = TVNextEpisodeRequest()
        var recovery: NaturalNextEpisodeRecovery?

        await withCheckedContinuation { continuation in
            let started = request.start(resolve: { .lookupFailed }, receive: { outcome in
                guard router.ownsPlayback(claim) else { return }
                recovery = NaturalNextEpisodeRecovery(outcome)
                continuation.resume()
            })
            #expect(started)
            if !started { continuation.resume() }
        }
        #expect(recovery == .lookupFailed)
        #expect(!request.isRunning, "the visible Retry must be able to start a fresh lookup")

        await withCheckedContinuation { continuation in
            let started = request.start(resolve: { .ready(next) }, receive: { outcome in
                guard router.ownsPlayback(claim), case .ready(let route) = outcome else { return }
                recovery = nil
                router.queueAutoAdvance(route, after: nil, owning: claim)
                continuation.resume()
            })
            #expect(started)
            if !started { continuation.resume() }
        }
        router.playRoute = nil
        router.playerClosed(current.id)

        #expect(recovery == nil)
        #expect(router.playRoute?.id == next.id)
    }

    private func route(_ series: MediaIdentifier, episode: Int,
                       automatic: Bool = false) -> PlayRoute {
        PlayRoute(
            candidates: [URL(string: "https://media.example/s01e\(episode).mkv")!],
            mediaID: series, seasonNumber: 1, episodeNumber: episode, isAutoAdvance: automatic
        )
    }

    private func episodeReceipt(_ fixture: Fixture, series: MediaIdentifier, episode: Int,
                                gate: TVFinalReceiptGate) -> DismissedPlaybackReceipt {
        DismissedPlaybackReceipt(
            target: PlaybackProgressTarget(fixture.session, subject: series), mediaID: series,
            season: 1, episode: episode, seriesItem: MediaItem(
                identifier: series, title: "Handoff series", overview: "", posterPath: nil,
                backdropPath: nil, voteAverage: 0, releaseDate: nil
            ), episodeStillPath: "/still.jpg", chosenStreamID: "release-504",
            progress: 0.75, seconds: 1_800, persistReceipt: gate.persist
        )
    }

    private func waitForRecovery(_ router: Router) async {
        await waitUntil("the rejected receipt recovery to appear") {
            router.dismissedProgressRecoveryPresented
        }
    }

    private func waitForRoute(_ id: UUID, in router: Router) async {
        await waitUntil("route \(id) to be presented") { router.playRoute?.id == id }
    }

    private func waitUntil(_ description: String, condition: @escaping @MainActor () -> Bool) async {
        if !(await waitForTVCondition(condition)) { Issue.record("Timed out waiting for \(description)") }
    }

    private func withFixture(_ label: String, paired: Bool = false,
                             run: (Fixture) async throws -> Void) async throws {
        let fixture = try await Fixture.open(label, paired: paired)
        do {
            try await run(fixture)
        } catch {
            await fixture.retireAndRemove()
            throw error
        }
        await fixture.retireAndRemove()
    }
}

@MainActor
private final class Fixture {
    private struct Opened {
        let session: ProfileSession
        let defaults: UserDefaults
        let libraryPath: String
        let episodePath: String
        let defaultsDomains: [String]
    }

    let root: URL
    let libraryPath: String
    let episodePath: String
    let defaults: UserDefaults
    private let defaultsDomains: [String]
    private var heldSession: ProfileSession?
    private var household: HouseholdModel?

    var session: ProfileSession { heldSession! }

    private init(root: URL, libraryPath: String, episodePath: String, defaults: UserDefaults,
                 defaultsDomains: [String], session: ProfileSession, household: HouseholdModel) {
        self.root = root
        self.libraryPath = libraryPath
        self.episodePath = episodePath
        self.defaults = defaults
        self.defaultsDomains = defaultsDomains
        heldSession = session
        self.household = household
    }

    static func open(_ label: String, paired: Bool) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("den-629-\(label)-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let prefix = "den-629-\(label)-\(UUID())"
        let opened: Opened
        if paired {
            let entry = try persistentOwnerEntry()
            let domain = "\(prefix).\(entry.id.rawValue)"
            let defaults = UserDefaults(suiteName: domain)!
            let storage = try PersistentProfileStorage(
                root: root, defaultsPrefix: prefix, syncDefaults: defaults
            )
            let session = try storage.open(entry, ownerPolicy: nil)
            await session.episodeProgress.ready()
            let profileRoot = root.appendingPathComponent(entry.id.rawValue)
            opened = Opened(
                session: session, defaults: defaults,
                libraryPath: profileRoot.appendingPathComponent("library.sqlite").path,
                episodePath: profileRoot.appendingPathComponent("episodes.sqlite").path,
                defaultsDomains: [prefix, domain]
            )
        } else {
            let defaults = UserDefaults(suiteName: prefix)!
            let libraryPath = root.appendingPathComponent("library.sqlite").path
            let episodePath = root.appendingPathComponent("episodes.sqlite").path
            let library = LibraryModel(store: try SQLiteLibraryStore(path: libraryPath))
            let episodes = EpisodeProgressStore(path: episodePath, defaults: defaults)
            let trackers = WatchSync([])
            let session = ProfileSession(
                identity: ProfileIdentity(rawValue: prefix),
                store: ExistingProfileStore(
                    library: library, episodeProgress: episodes, watchSync: trackers,
                    pushOutbox: PushOutbox(sync: trackers, requireJournal: true)
                ),
                preferences: UserPreferences(defaults: defaults), capabilities: .visitor
            )
            opened = Opened(session: session, defaults: defaults, libraryPath: libraryPath,
                            episodePath: episodePath, defaultsDomains: [prefix])
        }
        // Receipt tests exercise the real stores and runtime fences. Network delivery is covered by log-sync suites.
        opened.session.library.onChange = nil
        opened.session.episodeProgress.onChange = nil
        let household = HouseholdModel(activeProfile: opened.session)
        return Fixture(root: root, libraryPath: opened.libraryPath, episodePath: opened.episodePath,
                       defaults: opened.defaults, defaultsDomains: opened.defaultsDomains,
                       session: opened.session, household: household)
    }

    func retireAndRemove() async {
        let retired = heldSession.map(ReceiptLifetimeReferences.init)
        heldSession?.librarySync = nil
        if let household { household.activate(Self.replacementSession(defaults: defaults)) }
        heldSession = nil
        household = nil
        for _ in 0..<20 where retired?.session != nil || retired?.library != nil || retired?.episodes != nil {
            await Task.yield()
        }
        guard retired?.session == nil, retired?.library == nil, retired?.episodes == nil else {
            Issue.record("profile stores remained live; preserving \(root.path) instead of unlinking open SQLite files")
            return
        }
        defaultsDomains.forEach { defaults.removePersistentDomain(forName: $0) }
        do {
            try FileManager.default.removeItem(at: root)
        } catch {
            Issue.record("Failed to remove retired fixture root \(root.path): \(error)")
        }
    }

    func replaceProfileAuthority() {
        household?.activate(Self.replacementSession(defaults: defaults))
    }

    static func replacementSession(defaults: UserDefaults) -> ProfileSession {
        let name = "den-629-retired-\(UUID())"
        let trackers = WatchSync([])
        return ProfileSession(
            identity: ProfileIdentity(rawValue: name),
            store: ExistingProfileStore(
                library: LibraryModel(store: InMemoryLibraryStore()),
                episodeProgress: EpisodeProgressStore(defaults: defaults), watchSync: trackers,
                pushOutbox: PushOutbox(sync: trackers, requireJournal: true)
            ), preferences: UserPreferences(defaults: defaults), capabilities: .visitor
        )
    }

    private static func persistentOwnerEntry() throws -> ProfileDirectory.Entry {
        let owner = "00112233445566778899aabbccddeeff"
        let json = """
        {"format":4,"kind":"profiles","schema":1,"owner":"\(owner)",
         "migration":{"version":1,"attempt":"0123456789abcdef0123456789abcdef",
          "source":{"generation":7,"head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          "backup":{"id":"backup-7","digest":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
          "ownerProfile":"\(owner)",
          "ownerHead":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},
         "profiles":{"\(owner)":{"id":"\(owner)","role":"owner",
          "display":{"value":{"name":"Owner"},"at":[1,0,"a1b2c3d4e5f60718"]},
          "library":{"value":{"keyVersion":1,
           "key":"ERERERERERERERERERERERERERERERERERERERERERE="},"at":[1,1,"a1b2c3d4e5f60718"]},
          "policy":{"value":{"maximumAge":null,"unknownRatings":"allow"},
           "at":[1,2,"a1b2c3d4e5f60718"]},
          "deleted":{"value":false,"at":[1,3,"a1b2c3d4e5f60718"]}}}}
        """
        return try ProfileDirectory.read(JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))).owner
    }
}

@MainActor
private final class ReceiptLifetimeReferences {
    weak var session: ProfileSession?
    weak var library: LibraryModel?
    weak var episodes: EpisodeProgressStore?

    init(_ session: ProfileSession) {
        self.session = session
        library = session.library
        episodes = session.episodeProgress
    }
}

@MainActor
private struct ReceiptLifetimeRig {
    let receipt: DismissedPlaybackReceipt
    let household: HouseholdModel
    let references: ReceiptLifetimeReferences
    let defaults: UserDefaults
    let defaultsName: String

    static func make() -> ReceiptLifetimeRig {
        let defaultsName = "den-629-lifetime-\(UUID())"
        let defaults = UserDefaults(suiteName: defaultsName)!
        let trackers = WatchSync([])
        let session = ProfileSession(
            identity: ProfileIdentity(rawValue: "receipt-lifetime"),
            store: ExistingProfileStore(
                library: LibraryModel(store: InMemoryLibraryStore()),
                episodeProgress: EpisodeProgressStore(defaults: defaults), watchSync: trackers,
                pushOutbox: PushOutbox(sync: trackers, requireJournal: true)
            ), preferences: UserPreferences(defaults: defaults), capabilities: .visitor
        )
        let household = HouseholdModel(activeProfile: session)
        let receipt = DismissedPlaybackReceipt(
            target: PlaybackProgressTarget(session), mediaID: MediaIdentifier(629_009, .movie),
            season: nil, episode: nil, seriesItem: nil, episodeStillPath: nil,
            chosenStreamID: nil, progress: 0.5, seconds: 1_200
        )
        return ReceiptLifetimeRig(receipt: receipt, household: household,
                                  references: ReceiptLifetimeReferences(session), defaults: defaults,
                                  defaultsName: defaultsName)
    }
}
