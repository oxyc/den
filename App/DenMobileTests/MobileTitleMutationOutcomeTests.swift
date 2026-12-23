@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import SQLite3
import SwiftUI
import Synchronization
import Testing
import UIKit

@Suite("Mobile title-menu mutation outcomes", .serialized)
@MainActor
struct MobileTitleMutationOutcomeTests {
    @Test("poster cards allocate no mutation receipt until their first write")
    func lazyReceiptAllocation() {
        var stored: MobileTitleMutationOutcome?
        #expect(stored == nil)

        let first = MobileTitleMutationOutcome.acquire(&stored)
        let second = MobileTitleMutationOutcome.acquire(&stored)
        #expect(stored === first)
        #expect(second === first, "one card reuses the receipt that owns its alert and exact Retry")
    }

    @Test("a refusal exposes the exact action and Retry is consumed exactly once")
    func refusalAndExactlyOnceRetry() async {
        let outcome = MobileTitleMutationOutcome()
        var attempts = 0
        outcome.perform(action: .reaction, whileCurrent: { true }, operation: {
            attempts += 1
            return attempts == 2
        })
        await settle { outcome.failure != nil }
        #expect(outcome.failure?.action == .reaction)
        #expect(attempts == 1)

        outcome.retry()
        outcome.retry()
        await settle { !outcome.isSaving }
        #expect(attempts == 2)
        #expect(outcome.failure == nil)
    }

    @Test("replacement suppresses a stale refusal and a newer success wins")
    func replacementAndNewerSuccess() async {
        let outcome = MobileTitleMutationOutcome()
        var oldReply: CheckedContinuation<Bool, Never>?
        outcome.perform(action: .watchlist, whileCurrent: { true }, operation: {
            await withCheckedContinuation { oldReply = $0 }
        })
        await settle { oldReply != nil }

        outcome.perform(action: .seen, whileCurrent: { true }, operation: { true })
        await settle { !outcome.isSaving }
        oldReply?.resume(returning: false)
        await Task.yield()
        #expect(outcome.failure == nil, "the older refusal must not overwrite the newer success")

        var replacedReply: CheckedContinuation<Bool, Never>?
        outcome.perform(action: .comingUp, whileCurrent: { true }, operation: {
            await withCheckedContinuation { replacedReply = $0 }
        })
        await settle { replacedReply != nil }
        outcome.retire()
        #expect(!outcome.isSaving, "authority retirement must immediately release the card")
        replacedReply?.resume(returning: false)
        await Task.yield()
        #expect(outcome.failure == nil, "a retired profile/title cannot publish its outcome")
        #expect(!outcome.isSaving, "a stale completion cannot put the retired card back into a busy state")

        let authorityIsCurrent = Mutex(true)
        var staleAuthorityReply: CheckedContinuation<Bool, Never>?
        outcome.perform(action: .reaction, whileCurrent: { authorityIsCurrent.withLock { $0 } }, operation: {
            await withCheckedContinuation { staleAuthorityReply = $0 }
        })
        await settle { staleAuthorityReply != nil }
        authorityIsCurrent.withLock { $0 = false }
        staleAuthorityReply?.resume(returning: false)
        await settle { !outcome.isSaving }
        #expect(outcome.failure == nil, "a stale authority answer is retired without publishing a refusal")
    }

    @Test("desired Seen and reaction states use the visible state of tombstones")
    func desiredStateResurrectsTombstones() async throws {
        let timestamp = Date(timeIntervalSince1970: 609)
        let seenItem = movie(MediaIdentifier(609_010, .movie))
        var deletedSeen = LibraryRecord(
            id: seenItem.identifier, status: .watched, addedAt: timestamp, title: seenItem.title, at: timestamp
        )
        deletedSeen.isDeleted = Stamped(true, at: timestamp.addingTimeInterval(1))
        let reactionItem = movie(MediaIdentifier(609_011, .movie))
        var deletedReaction = LibraryRecord(
            id: reactionItem.identifier, addedAt: timestamp, title: reactionItem.title, at: timestamp
        )
        deletedReaction.reaction = Stamped(.love, at: timestamp)
        deletedReaction.isDeleted = Stamped(true, at: timestamp.addingTimeInterval(1))
        let store = InMemoryLibraryStore([deletedSeen, deletedReaction])
        let library = LibraryModel(store: store)
        await library.refresh()

        #expect(await library.setWatched(seenItem, watched: false))
        #expect(await store.item(seenItem.identifier)?.isActive == false, "Unseen is already visible on a tombstone")
        #expect(await library.setWatched(seenItem, watched: true))
        #expect(await store.item(seenItem.identifier)?.isActive == true)
        #expect(await store.item(seenItem.identifier)?.status.value == .watched)

        #expect(await library.react(reactionItem, .love))
        #expect(await store.item(reactionItem.identifier)?.isActive == true)
        #expect(await store.item(reactionItem.identifier)?.reaction.value == .love)
    }

    @Test("local SQLite refusal leaves the card state and rails unchanged, then Retry survives reopen")
    func localSQLiteRefusalAndDurableRetry() async throws {
        try await withRetiredMobileSQLiteFixture(
            { try await MobileLocalSQLiteFixture.open(prefix: "den-title-menu") },
            operation: { fixture in
                let state = fixture.state
                let library = fixture.library
                let item = movie(MediaIdentifier(609_001, .movie))
                let beforeRevision = library.contentRevision
                try setLibraryWriteRefusal(true, root: fixture.root)

                let outcome = MobileTitleMutationOutcome()
                outcome.perform(
                    action: .watchlist,
                    whileCurrent: {
                        MobileContentContext(state: state, library: library).isCurrent(in: state, library: library)
                    },
                    operation: { await library.setWatchlist(item, listed: true) }
                )
                await settle { outcome.failure != nil }
                #expect(outcome.failure?.action == .watchlist)
                #expect(library.record(item.identifier) == nil)
                #expect(library.contentRevision == beforeRevision, "a refused write must not rebuild the library rails")
                #expect(await library.store.item(item.identifier) == nil)

                try setLibraryWriteRefusal(false, root: fixture.root)
                outcome.retry()
                await settle { !outcome.isSaving }
                #expect(outcome.failure == nil)
                #expect(library.isInWatchlist(item.identifier))
                let reopened = try SQLiteLibraryStore(path: fixture.root.appendingPathComponent("library.sqlite").path)
                fixture.observe(reopened)
                #expect(await reopened.item(item.identifier)?.status.value == .watchlist)
                #expect((try await reopened.trackerEvents()).count == 1, "Retry commits the original intent once")
            })
    }

    @Test("paired refusals report every menu action and Coming Up does no failed readback")
    func pairedRefusals() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        let library = try #require(fixture.state.library)
        let context = MobileContentContext(state: fixture.state, library: library)
        let item = movie(MobileCommandFixture.titleID)
        let outcome = MobileTitleMutationOutcome()
        try fixture.rejectWrites(true)
        try await assertPairedLibraryRefusals(
            outcome: outcome, library: library, fixture: fixture, context: context, item: item
        )

        let episodes = try #require(fixture.state.pairedLibrarySession?.episodes)
        let series = MediaItem(
            identifier: MediaIdentifier(609_003, .tv), title: "Paired Menu Series", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        _ = try await episodes.record(series: series, season: 1, episode: 1, progress: 0.3)
        let presentation = try #require(library.presentationLease(for: series.identifier))
        let episodePath = fixture.directory
            .appendingPathComponent("Profiles/\(MobileCommandFixture.owner.rawValue)/episodes.sqlite").path
        try execute(
            "CREATE TRIGGER reject_paired_dismiss BEFORE INSERT ON episode_projection "
                + "BEGIN SELECT RAISE(ABORT, 'paired dismissal refusal'); END;",
            path: episodePath
        )
        var comingUpReadbacks = 0
        outcome.perform(
            action: .comingUp,
            whileCurrent: { context.isCurrent(in: fixture.state, library: library) },
            operation: {
                guard await MobileContinueWatching.dismiss(
                    series.identifier, state: fixture.state, library: library, context: context,
                    presentation: presentation
                ) else { return false }
                comingUpReadbacks += 1
                return true
            }
        )
        await settle { outcome.failure != nil }
        #expect(outcome.failure?.action == .comingUp)
        #expect(comingUpReadbacks == 0, "a failed Coming Up removal cannot run the success readback")
        #expect(await episodes.continueEntry(for: series.identifier, library: []) != nil)

        try execute("DROP TRIGGER reject_paired_dismiss;", path: episodePath)
        outcome.retry()
        await settle { !outcome.isSaving }
        #expect(outcome.failure == nil)
        #expect(comingUpReadbacks == 1)

        try fixture.rejectWrites(false)
        #expect(await library.setWatchlist(item, listed: true))
        #expect(try await fixture.read(MobileCommandFixture.owner).first?.status.value == .watchlist)
    }

    @Test("failed Continue/Coming Up dismissal does not publish removal or run readback")
    func failedDismissalKeepsRows() async throws {
        try await withRetiredMobileSQLiteFixture(
            { try await MobileLocalSQLiteFixture.open(prefix: "den-title-dismiss") },
            operation: { fixture in
                let state = fixture.state
                let library = fixture.library
                let episodes = fixture.episodes
                let series = MediaItem(
                    identifier: MediaIdentifier(609_002, .tv), title: "Menu Series", overview: "", posterPath: nil, backdropPath: nil, voteAverage: 0,
                    releaseDate: nil)
                #expect(try await episodes.record(series: series, season: 1, episode: 1, progress: 0.4))
                await state.publishLocalEpisodeChanges(from: episodes)
                let context = MobileContentContext(state: state, library: library)
                let presentation = try #require(library.presentationLease(for: series.identifier))
                let published = state.localEpisodeRevision
                try setEpisodeWriteRefusal(true, root: fixture.root)

                #expect(
                    !(await MobileContinueWatching.dismiss(series.identifier, state: state, library: library, context: context, presentation: presentation)))
                #expect(state.localEpisodeRevision == published, "failure publishes no removal/readback revision")
                #expect(await episodes.continueEntry(for: series.identifier, library: []) != nil)

                try setEpisodeWriteRefusal(false, root: fixture.root)
                #expect(context.isCurrent(in: state, library: library))
                #expect(library.permitsPresentation(presentation))
                #expect(await MobileContinueWatching.dismiss(series.identifier, state: state, library: library, context: context, presentation: presentation))
                #expect(state.localEpisodeRevision > published)
                #expect(await episodes.continueEntry(for: series.identifier, library: []) == nil)
                let reopened = try EpisodeLibraryModel(path: fixture.root.appendingPathComponent("episodes.sqlite").path, deviceID: "reopen609000001")
                fixture.observe(reopened)
                #expect(await reopened.followStanding(library: [])?.dismissed.contains(series.identifier) == true)
            })
    }

    @Test("local episode actions retry refused title parity and hydration repairs a complete series")
    // swiftlint:disable:next function_body_length
    func localEpisodeTitleParityRetries() async throws {
        try await withRetiredMobileSQLiteFixture(
            { try await MobileLocalSQLiteFixture.open(prefix: "den-episode-title-parity") },
            operation: { fixture in
                let state = fixture.state
                let library = fixture.library
                let episodes = fixture.episodes
                let series = MediaItem(
                    identifier: MediaIdentifier(609_003, .tv), title: "Parity Series", overview: "", posterPath: nil, backdropPath: nil, voteAverage: 0,
                    releaseDate: nil)
                let detail = MediaDetail(
                    identifier: series.identifier, title: series.title, overview: "", tagline: nil, posterPath: nil, backdropPath: nil, voteAverage: 0,
                    releaseDate: nil, genres: [], runtime: 45, status: nil, homepage: nil,
                    seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "", posterPath: nil, episodeCount: 2, airDate: nil)],
                    lastEpisodeToAir: EpisodeCoord(season: 1, episode: 2))
                #expect(await library.setWatchlist(series, listed: true))
                #expect(try await episodes.record(series: series, season: 1, episode: 1, progress: 1))
                #expect(try await episodes.record(series: series, season: 1, episode: 2, progress: 0.2))
                await state.publishLocalEpisodeChanges(from: episodes)
                let context = MobileContentContext(state: state, library: library)
                let lease = try #require(library.presentationLease(for: series.identifier))
                #expect(context.isCurrent(in: state, library: library))
                #expect(library.permitsPresentation(lease))
                let model = MobileEpisodePresentation()
                let initialSelection = await model.configure(
                    state: state, library: library, detail: detail, context: context, allowsDiscovery: false, heldSelection: nil)
                #expect(initialSelection != nil)
                #expect(model.validCoords == Set([EpisodeCoord(season: 1, episode: 1), EpisodeCoord(season: 1, episode: 2)]))
                #expect(await episodes.seriesState(for: series.identifier)?.totalCount == 2)

                try setLibraryWriteRefusal(true, root: fixture.root)
                #expect(
                    !(await model.setWatched(
                        true, coord: EpisodeCoord(season: 1, episode: 2), state: state, library: library,
                        detail: detail, context: context, presentation: lease))
                )
                #expect(await episodes.seriesState(for: series.identifier)?.isComplete == true)
                #expect(!library.isWatched(series.identifier))
                try setLibraryWriteRefusal(false, root: fixture.root)
                #expect(
                    await model.setWatched(
                        true, coord: EpisodeCoord(season: 1, episode: 2), state: state, library: library, detail: detail, context: context, presentation: lease)
                )
                #expect(library.isWatched(series.identifier))

                try setLibraryWriteRefusal(true, root: fixture.root)
                #expect(
                    !(await model.setWatched(
                        false, coord: EpisodeCoord(season: 1, episode: 2), state: state, library: library, detail: detail, context: context, presentation: lease
                    )))
                #expect(library.isWatched(series.identifier))
                try setLibraryWriteRefusal(false, root: fixture.root)
                #expect(
                    await model.setWatched(
                        false, coord: EpisodeCoord(season: 1, episode: 2), state: state, library: library, detail: detail, context: context, presentation: lease
                    ))
                #expect(!library.isWatched(series.identifier))

                try setLibraryWriteRefusal(true, root: fixture.root)
                #expect(!(await model.markSeries(state: state, library: library, detail: detail, context: context, presentation: lease)))
                #expect(!library.isWatched(series.identifier))
                try setLibraryWriteRefusal(false, root: fixture.root)
                #expect(await model.markSeries(state: state, library: library, detail: detail, context: context, presentation: lease))
                #expect(await model.resetSeries(state: state, library: library, detail: detail, context: context, presentation: lease))

                let outcome = MobileTitleMutationOutcome()
                let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
                let window = UIWindow(windowScene: scene)
                let section = MobileEpisodeSection(
                    state: state, library: library, detail: detail, context: context, allowsDiscovery: false, selectedEpisode: .constant(nil), playTargets: [],
                    canDownloadSeason: false, downloadPhase: .idle, onPlay: { _ in }, onPlayOnTV: { _, _ in }, onSources: { _ in }, onRecheckSources: { _ in },
                    onBrowseSources: {}, onDownloadSeason: { _ in }, onDownload: nil, downloadedEpisodes: [], model: model, mutationOutcomeForTesting: outcome)
                window.rootViewController = UIHostingController(rootView: ScrollView { section })
                window.makeKeyAndVisible()
                await settle { window.rootViewController?.viewIfLoaded?.window === window }
                try setLibraryWriteRefusal(true, root: fixture.root)
                section.setSelectedSeasonWatchedForTesting(true)
                await settle { outcome.failure != nil }
                #expect(outcome.failure?.action == .seasonSeen)
                #expect(!library.isWatched(series.identifier))
                try setLibraryWriteRefusal(false, root: fixture.root)
                outcome.retry()
                await settle { outcome.failure == nil && !outcome.isSaving && library.isWatched(series.identifier) }
                #expect(library.isWatched(series.identifier))
                window.isHidden = true
                window.rootViewController = nil

                #expect(await library.markUnwatched(series.identifier, whilePresenting: lease))
                let hydration = MobileEpisodePresentation()
                try setLibraryWriteRefusal(true, root: fixture.root)
                #expect(
                    await hydration.configure(state: state, library: library, detail: detail, context: context, allowsDiscovery: false, heldSelection: nil)
                        == nil)
                #expect(!library.isWatched(series.identifier))
                try setLibraryWriteRefusal(false, root: fixture.root)
                #expect(
                    await hydration.configure(state: state, library: library, detail: detail, context: context, allowsDiscovery: false, heldSelection: nil)
                        != nil)
                #expect(library.isWatched(series.identifier))

                let reopenedLibrary = try SQLiteLibraryStore(path: fixture.root.appendingPathComponent("library.sqlite").path)
                fixture.observe(reopenedLibrary)
                #expect(await reopenedLibrary.allIncludingTombstones().first { $0.id == series.identifier }?.status.value == .watched)
                let reopenedEpisodes = try EpisodeLibraryModel(path: fixture.root.appendingPathComponent("episodes.sqlite").path, deviceID: "parity609000001")
                fixture.observe(reopenedEpisodes)
                #expect(await reopenedEpisodes.seriesState(for: series.identifier)?.isComplete == true)
            })
    }

    @Test("failure copy is complete in English, Spanish and Swedish")
    func localization() {
        for action in [
            MobileTitleMutationAction.watchlist, .seen, .reaction, .continueWatching, .comingUp,
        ] {
            for language in ["en", "es", "sv"] {
                let value = MobileLocalization.string(
                    action.failureMessageKey, locale: Locale(identifier: language)
                )
                #expect(!value.isEmpty)
                if language != "en" { #expect(value != action.failureMessageKey) }
            }
        }
        #expect(MobileLocalization.string("Retry", locale: Locale(identifier: "es")) == "Reintentar")
        #expect(MobileLocalization.string("Retry", locale: Locale(identifier: "sv")) == "Försök igen")
    }

    private func settle(_ condition: @escaping @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    private func assertPairedLibraryRefusals(
        outcome: MobileTitleMutationOutcome,
        library: LibraryModel,
        fixture: MobileCommandFixture,
        context: MobileContentContext,
        item: MediaItem
    ) async throws {
        let operations: [(MobileTitleMutationAction, @MainActor () async -> Bool)] = [
            (.watchlist, { await library.setWatchlist(item, listed: true) }),
            (.seen, { await library.setWatched(item, watched: true) }),
            (.reaction, { await library.react(item, .love) }),
        ]
        for (action, operation) in operations {
            outcome.perform(
                action: action,
                whileCurrent: { context.isCurrent(in: fixture.state, library: library) },
                operation: operation
            )
            await settle { outcome.failure != nil }
            #expect(outcome.failure?.action == action)
            outcome.dismissFailure()
        }
        #expect(library.record(item.identifier) == nil)
        #expect(try await fixture.read(MobileCommandFixture.owner).isEmpty)
        #expect(try await fixture.events(MobileCommandFixture.owner).isEmpty)
    }

    private func movie(_ id: MediaIdentifier) -> MediaItem {
        MediaItem(identifier: id, title: "Title \(id.id.rawValue)", overview: "", posterPath: nil,
                  backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    private func setLibraryWriteRefusal(_ refused: Bool, root: URL) throws {
        try execute(
            refused
                ? "CREATE TRIGGER reject_title_menu BEFORE INSERT ON records "
                    + "BEGIN SELECT RAISE(ABORT, 'title menu refusal'); END;"
                : "DROP TRIGGER reject_title_menu;",
            path: root.appendingPathComponent("library.sqlite").path
        )
    }

    private func setEpisodeWriteRefusal(_ refused: Bool, root: URL) throws {
        try execute(
            refused
                ? "CREATE TRIGGER reject_title_dismiss BEFORE INSERT ON episode_projection "
                    + "BEGIN SELECT RAISE(ABORT, 'title dismissal refusal'); END;"
                : "DROP TRIGGER reject_title_dismiss;",
            path: root.appendingPathComponent("episodes.sqlite").path
        )
    }

    private func execute(_ sql: String, path: String) throws {
        var connection: OpaquePointer?
        // The app's own writes (a background hydration repair, a sync pass) can hold the write lock; the busy
        // timeout makes this second connection's trigger change wait its turn instead of failing at once.
        try #require(sqlite3_open(path, &connection) == SQLITE_OK && sqlite3_busy_timeout(connection, 5_000) == SQLITE_OK)
        defer { sqlite3_close(connection) }
        try #require(sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK)
    }
}
