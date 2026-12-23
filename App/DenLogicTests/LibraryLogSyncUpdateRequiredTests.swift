import DenKit
import Foundation
import Testing
@testable import Den

private actor CancellableScheduledSleep {
    private var continuation: CheckedContinuation<Void, any Error>?

    func wait(_ duration: Duration) async throws {
        guard duration > .zero else { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (held: CheckedContinuation<Void, any Error>) in
                guard !Task.isCancelled else {
                    held.resume(throwing: CancellationError())
                    return
                }
                continuation = held
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    private func cancel() {
        let held = continuation
        continuation = nil
        held?.resume(throwing: CancellationError())
    }
}

/// A terminal 426 (wire update required) on the TV's record log: what it retires, and what may lift it.
extension LibraryLogSyncTests {
    @Test("a terminal 426 retires the production host before delivery, recovery, held retry, or another timer")
    func updateRequiredRetiresHostWork() async throws {
        try await withRetiredSQLiteFixture { try SQLiteTestRoot(prefix: "library-log-update-required") } operation: { fixture in
            let edge = LogEdge()
            let (tv, _) = await tvWithLibrary(edge, fixture: fixture)
            let sleep = CancellableScheduledSleep()
            tv.scheduledSleepForTesting = { try await sleep.wait($0) }
            var heldServerRetries = 0
            tv.beforeSync = { heldServerRetries += 1 }
            var heldRemovalPublications = 0
            tv.onHeldRemovals = { _ in heldRemovalPublications += 1 }
            var formats: [LibraryFormat] = []
            tv.onFormat = { format, _ in formats.append(format) }
            let deliveryRounds = tv.deliveryRoundsForTesting
            let recoveryRequests = edge.recoveryRequests

            tv.scheduleSync()
            #expect(tv.hasScheduledWorkForTesting)
            edge.refuseWireThrough = 5
            await tv.sync()

            #expect(formats.last?.updateRequired == true)
            #expect(tv.deliveryRoundsForTesting == deliveryRounds,
                    "the production host must not enter tracker delivery after the refusing log pass")
            #expect(edge.recoveryRequests == recoveryRequests,
                    "the production host must not ask recovery after the refusing log pass")
            #expect(heldRemovalPublications == 1,
                    "retirement clears stale held-removal presentation without reading another route")
            #expect(!tv.hasScheduledWorkForTesting, "the already-owned debounce task must retire at the latch")
            #expect(!tv.reconciliationDue(playing: false))

            let requests = edge.requestCount
            let heldRetries = heldServerRetries
            await tv.sync()
            tv.scheduleSync(immediately: true)
            await tv.scheduledSyncFinishedForTesting()
            #expect(edge.requestCount == requests, "the same host must make no request after terminal compatibility")
            #expect(heldServerRetries == heldRetries, "a persisted latch must stop held-server recovery before it runs")
            #expect(!tv.hasScheduledWorkForTesting)
        }
    }

    @Test("a 426 first seen by a direct recovery write retires the host and all auxiliary roots immediately")
    func directRecoveryRefusalRetiresHost() async throws {
        try await withRetiredSQLiteFixture { try SQLiteTestRoot(prefix: "library-log-direct-426") } operation: { fixture in
            let edge = LogEdge()
            let (tv, _) = await tvWithLibrary(edge, fixture: fixture)
            let sleep = CancellableScheduledSleep()
            tv.scheduledSleepForTesting = { try await sleep.wait($0) }
            var formats: [LibraryFormat] = []
            tv.onFormat = { format, _ in formats.append(format) }
            tv.scheduleSync()
            let log = try #require(await tv.openLog())
            let row = SettingsRow(schema: 2, name: "recovery", values: [:])

            edge.refuseWireThrough = 5
            #expect(!(await log.writeRecovery(row, basedOn: 0)))

            #expect(formats.last?.updateRequired == true,
                    "the direct operation must promote its latch without a later ordinary sync")
            #expect(!tv.hasScheduledWorkForTesting)
            #expect(await tv.recoveryKeeper() == nil)
            #expect(await tv.assistantConnections() == nil)
            let requests = edge.requestCount
            await tv.sync()
            #expect(edge.requestCount == requests,
                    "recovery and assistant production roots must not issue a request after promotion")
        }
    }

    @Test("a profile administration refusal promotes through the TV household authority")
    func administrationRefusalRetiresHost() async throws {
        try await withRetiredSQLiteFixture { try SQLiteTestRoot(prefix: "library-log-admin-426") } operation: { fixture in
            let edge = LogEdge()
            let (tv, _) = await tvWithLibrary(edge, fixture: fixture)
            var formats: [LibraryFormat] = []
            tv.onFormat = { format, _ in formats.append(format) }
            _ = try #require(await tv.openLog())

            await tv.rememberUpdateRequired(nil)

            #expect(formats.last?.updateRequired == true)
            #expect(await tv.recoveryKeeper() == nil)
            #expect(!tv.reconciliationDue(playing: false))
            let requests = edge.requestCount
            await tv.sync()
            #expect(edge.requestCount == requests)
        }
    }

    @Test("a destination scratch-log refusal retires the TV owner that admitted the move")
    func moveScratchRefusalRetiresOwner() async throws {
        try await withRetiredSQLiteFixture { try SQLiteTestRoot(prefix: "library-log-move-426") } operation: { fixture in
            let edge = LogEdge()
            let keychain = InMemorySecureStore()
            let (tv, _) = await tvWithLibrary(edge, fixture: fixture, keychain: keychain)
            let old = try #require(keychain.string(for: .libraryKey))
            let successor = Data(repeating: 0x6a, count: 32).base64EncodedString()
            var formats: [LibraryFormat] = []
            tv.onFormat = { format, _ in formats.append(format) }
            edge.refuseMemberRoutes = true

            #expect(!(await tv.move(from: old, to: successor, joining: false)))
            #expect(formats.last?.updateRequired == true)
            #expect(await tv.recoveryKeeper() == nil)
            let requests = edge.requestCount
            await tv.sync()
            #expect(edge.requestCount == requests,
                    "promotion through the old owner must suppress every later request")
        }
    }

    @Test("a late 426 from a replaced library key cannot retire its successor host")
    func replacedLogRefusalCannotRetireSuccessor() async throws {
        try await withRetiredSQLiteFixture { try SQLiteTestRoot(prefix: "library-log-stale-426") } operation: { fixture in
            let edge = LogEdge()
            let keychain = InMemorySecureStore()
            let (tv, _) = await tvWithLibrary(edge, fixture: fixture, keychain: keychain)
            let oldLog = try #require(await tv.openLog())
            let oldLibraryID = oldLog.libraryID
            let oldGeneration = tv.compatibilityAuthorityGeneration
            tv.setProfileRuntimeActive(false)
            tv.setProfileRuntimeActive(true)
            await tv.rememberUpdateRequired(nil, for: oldLibraryID, generation: oldGeneration)
            let afterStaleGeneration = edge.requestCount
            await tv.sync()
            #expect(edge.requestCount > afterStaleGeneration,
                    "a late refusal from a retired host generation must not latch its successor")

            _ = keychain.set(Data(repeating: 0x71, count: 32).base64EncodedString(), for: .libraryKey)
            await tv.sync()

            await tv.rememberUpdateRequired(nil, for: oldLibraryID)
            let afterStalePromotion = edge.requestCount
            await tv.sync()
            #expect(edge.requestCount > afterStalePromotion,
                    "a late short-lived-client refusal must not latch the replacement runtime")

            edge.refuseWireThrough = 5
            let row = SettingsRow(schema: 2, name: "recovery", values: [:])
            #expect(!(await oldLog.writeRecovery(row, basedOn: 0)))
            edge.refuseWireThrough = nil
            let requests = edge.requestCount
            await tv.sync()

            #expect(edge.requestCount > requests,
                    "identity fencing must leave the replacement authority able to synchronize")
        }
    }

    @Test("a newer production host recovers the latch before resuming auxiliary work and queued delivery")
    func newerWireRecoversTerminalHost() async throws {
        try await withRetiredSQLiteFixture { try SQLiteTestRoot(prefix: "library-log-update-recovery") } operation: { fixture in
            let edge = LogEdge()
            let keychain = InMemorySecureStore()
            let defaults = UserDefaults(suiteName: "library-log-update-recovery-\(UUID())")!
            let path = fixture.root.appending(path: "log.sqlite").path
            let library = LibraryModel(store: InMemoryLibraryStore())
            let refused = LibraryLogSync(
                library: library, http: edge, statePath: path, secure: keychain, defaults: defaults,
                wireVersion: 5
            )
            fixture.observe(refused) { [refused] in await refused.retireTestFixtureWork() }
            await library.addToWatchlist(MediaItem(
                identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
                posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
            ))
            await refused.sync()
            let key = try #require(keychain.string(for: .libraryKey))
            let id = Self.id(key)
            let rowsBeforeQueuedEdit = edge.count(id)

            edge.refuseWireThrough = 5
            await refused.sync()
            await library.addToWatchlist(MediaItem(
                identifier: MediaIdentifier(603, .movie), title: "The Matrix", overview: "",
                posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
            ))
            #expect(edge.count(id) == rowsBeforeQueuedEdit, "the incompatible host must retain the local edit")

            edge.refuseWireThrough = nil
            let compatible = LibraryLogSync(
                library: library, http: edge, statePath: path, secure: keychain, defaults: defaults,
                wireVersion: 6
            )
            fixture.observe(compatible) { [compatible] in await compatible.retireTestFixtureWork() }
            var heldServerRetries = 0
            compatible.beforeSync = { heldServerRetries += 1 }
            var formats: [LibraryFormat] = []
            compatible.onFormat = { format, _ in formats.append(format) }

            await compatible.sync()
            #expect(formats.last?.updateRequired == false)
            #expect(heldServerRetries == 0,
                    "the one newer-wire recovery pass must not run auxiliary held-server work first")
            #expect(edge.count(id) > rowsBeforeQueuedEdit, "the compatible pass must deliver the queued local edit")

            await compatible.sync()
            #expect(heldServerRetries == 1, "ordinary auxiliary work resumes only after recovery reached the head")
        }
    }
}
