import Foundation
import SQLite3
import Testing
@testable import DenKit

private let viewingCASBenchmarkEnabled = ProcessInfo.processInfo.environment["DEN_VIEWING_CAS_BENCH"] == "1"

/// M4-02 — proves the library is **persistent** (survives a fresh store instance / relaunch),
/// the exact gap the audit flagged (`InMemoryLibraryStore` lost everything on restart).
@Suite("SQLite library store (M4-02 persistence)")
struct SQLiteLibraryStoreTests {
    private enum SQLiteTestError: Error {
        case open(String)
        case execute(String)
    }

    private func tempLibrary() throws -> (directory: URL, path: String) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-lib-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, directory.appendingPathComponent("library.sqlite").path)
    }

    private func tempPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("den-lib-\(UUID().uuidString).sqlite").path
    }

    private func executeSQLite(_ sql: String, at path: String) throws {
        var database: OpaquePointer?
        guard sqlite3_open(path, &database) == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(database)
            throw SQLiteTestError.open(message)
        }
        defer { sqlite3_close(database) }
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &error) == SQLITE_OK else {
            defer { sqlite3_free(error) }
            throw SQLiteTestError.execute(error.map { String(cString: $0) } ?? "exec failed")
        }
    }

    private func viewing(_ number: Int, progress: Double, seconds: Double, at: TimeInterval) -> LibraryRecord {
        let stamp = Date(timeIntervalSince1970: at)
        var record = LibraryRecord(
            id: id, status: .inProgress, progress: progress, timeSeconds: seconds, playing: false,
            addedAt: t, title: "Fight Club", at: stamp
        )
        record.viewing = number
        return record
    }

    private func staleEOF(from record: LibraryRecord, at: TimeInterval) -> LibraryRecord {
        var eof = LibraryStateMachine.updateProgress(
            record, to: 1, at: Date(timeIntervalSince1970: at)
        )
        eof.timeSeconds = 2_400
        eof.playing = false
        return eof
    }
    private let id = MediaIdentifier(550, .movie)
    private let t = Date(timeIntervalSince1970: 1000)

    @Test("a saved record survives a brand-new store instance over the same file (AC1)")
    func test_sqliteStore_persistsAcrossLaunch() async throws {
        let path = tempPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        do {   // "first launch" — write, then drop the instance
            let store = try SQLiteLibraryStore(path: path)
            let record = LibraryRecord(id: id, status: .watchlist, addedAt: t, title: "Fight Club", at: t)
            try? await store.upsert(record)
        }

        // "second launch" — a different instance with its own connection, no shared memory.
        let reopened = try SQLiteLibraryStore(path: path)
        let loaded = await reopened.item(id)
        #expect(loaded?.title == "Fight Club")
        #expect(await reopened.watchlist().map(\.id) == [id])
    }

    @Test("upsertAll merges in one go and counts only the records it actually changed")
    func test_sqliteStore_upsertAllSkipsUnchanged() async throws {
        let store = try SQLiteLibraryStore(path: tempPath())
        let a = LibraryRecord(id: MediaIdentifier(1, .movie), status: .watchlist, addedAt: t, at: t)
        let b = LibraryRecord(id: MediaIdentifier(2, .movie), status: .watchlist, addedAt: t, at: t)
        #expect(try await store.upsertAll([a, b]) == 2)
        #expect(try await store.upsertAll([a, b]) == 0, "the same records again change nothing")
        let later = Date(timeIntervalSince1970: 5000)
        let watched = LibraryStateMachine.markWatched(a, at: later)
        #expect(try await store.upsertAll([watched, b]) == 1)
        #expect(await store.item(a.id)?.status.value == .watched)
    }

    @Test("upsert reconcile-merges (field-LWW) — newest stamp wins, on disk")
    func test_sqliteStore_upsertReconciles() async throws {
        let store = try SQLiteLibraryStore(path: tempPath())
        let t1 = Date(timeIntervalSince1970: 1000)
        let t2 = Date(timeIntervalSince1970: 2000)
        let older = LibraryRecord(id: id, reaction: .dislike, addedAt: t1, at: t1)
        let newer = LibraryRecord(id: id, reaction: .love, addedAt: t1, at: t2)
        try? await store.upsert(older)
        try? await store.upsert(newer)
        #expect(await store.item(id)?.reaction.value == .love)
    }

    @Test("continueWatching persists + returns only in-progress")
    func test_sqliteStore_continueWatching() async throws {
        let store = try SQLiteLibraryStore(path: tempPath())
        let rec = LibraryStateMachine.updateProgress(
            LibraryRecord(id: id, addedAt: t, at: t), to: 0.4, at: t)
        try? await store.upsert(rec)
        #expect(await store.continueWatching().map(\.id) == [id])
        #expect(await store.watchlist().isEmpty)
    }

    @Test("tombstoned (removed) records drop out of active queries but stay for sync")
    func test_sqliteStore_tombstone() async throws {
        let store = try SQLiteLibraryStore(path: tempPath())
        let added = LibraryRecord(id: id, status: .watchlist, addedAt: t, at: t)
        try? await store.upsert(added)
        var removed = added
        removed.isDeleted = Stamped(true, at: t.addingTimeInterval(60))
        try? await store.upsert(removed)
        #expect(await store.allActive().isEmpty)
        #expect(await store.item(id) != nil)   // still on disk (tombstone) for field-LWW sync
    }

    @Test("new playback reactivates a tombstoned movie and survives reopen")
    func test_sqliteStore_playbackReactivatesTombstone() async throws {
        let path = tempPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let removedAt = t.addingTimeInterval(10)
        let playedAt = t.addingTimeInterval(20)

        do {
            let store = try SQLiteLibraryStore(path: path)
            var removed = LibraryRecord(
                id: id, status: .watched, progress: 1, addedAt: t,
                title: "Fight Club", posterPath: "/fight-club.jpg", at: t
            )
            removed.isDeleted = Stamped(true, at: removedAt)
            try await store.upsert(removed)
            let replayed = LibraryStateMachine.updateProgress(removed, to: 0.4, at: playedAt)
            try await store.upsert(replayed)
            #expect(await store.continueWatching().map(\.id) == [id])
        }

        do {
            let reopened = try SQLiteLibraryStore(path: path)
            let durable = try #require(await reopened.item(id))
            #expect(!durable.isDeleted.value)
            #expect(durable.status.value == .inProgress)
            #expect(durable.progress.value == 0.4)
            #expect(await reopened.allActive().map(\.id) == [id])
            #expect(await reopened.continueWatching().map(\.id) == [id])
        }
    }

    @Test("a stale conditional write from another handle cannot replace a newer viewing")
    func conditionalWriteRejectsStaleViewingAcrossHandles() async throws {
        let fixture = try tempLibrary()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let staleHandle = try SQLiteLibraryStore(path: fixture.path)
        let currentHandle = try SQLiteLibraryStore(path: fixture.path)
        let viewing5 = viewing(5, progress: 0.6, seconds: 1_440, at: 5)
        try await staleHandle.upsert(viewing5)

        let captured = try #require(await staleHandle.item(id))
        #expect(captured.viewing == 5)
        let viewing6 = viewing(6, progress: 0.1, seconds: 240, at: 6)
        try await currentHandle.upsert(viewing6)
        let committedRevision = try #require(await currentHandle.revision())

        #expect(!(try await staleHandle.upsert(staleEOF(from: captured, at: 7), ifViewing: 5)))
        let kept = try #require(await staleHandle.item(id))
        #expect(kept.viewing == 6)
        #expect(kept.progress.value == 0.1)
        #expect(kept.status.value == .inProgress)
        #expect(kept.timeSeconds == 240)
        #expect(await staleHandle.revision() == committedRevision,
                "a rejected transaction must not move the file revision")
    }

    @Test("a matching conditional write commits one record revision and survives reopen")
    func conditionalWriteCommitsOnceAndPersists() async throws {
        let fixture = try tempLibrary()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let writer = try SQLiteLibraryStore(path: fixture.path)
        let viewing6 = viewing(6, progress: 0.1, seconds: 240, at: 6)
        try await writer.upsert(viewing6)
        let before = try #require(await writer.revision())
        var cadence = viewing(6, progress: 0.4, seconds: 960, at: 7)
        cadence.playing = true

        #expect(try await writer.upsert(cadence, ifViewing: 6))
        #expect(await writer.revision() == before + 1,
                "one accepted receipt writes one record and advances its revision once")

        let reopened = try SQLiteLibraryStore(path: fixture.path)
        let saved = try #require(await reopened.item(id))
        #expect(saved.viewing == 6)
        #expect(saved.progress.value == 0.4)
        #expect(saved.status.value == .inProgress)
        #expect(saved.timeSeconds == 960)
        #expect(saved.playing == true)
        #expect(await reopened.revision() == before + 1)
    }

    @Test("an accepted conditional write reconciles the row checked inside its transaction")
    func conditionalWriteReconcilesCheckedRow() async throws {
        let fixture = try tempLibrary()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try SQLiteLibraryStore(path: fixture.path)
        var existing = viewing(6, progress: 0.1, seconds: 240, at: 6)
        existing.reaction = Stamped(.love, at: Date(timeIntervalSince1970: 6))
        existing.posterPath = "/preserved.jpg"
        existing.year = 1999
        existing.genreIDs = [18, 53]
        existing.voteAverage = 8.4
        try await store.upsert(existing)
        let before = try #require(await store.revision())
        var cadence = LibraryRecord(
            id: id, status: .inProgress, progress: 0.4, timeSeconds: 960, playing: true,
            addedAt: t, at: Date(timeIntervalSince1970: 7)
        )
        cadence.viewing = 6
        cadence.reaction = Stamped(nil, at: Date(timeIntervalSince1970: 5))

        #expect(try await store.upsert(cadence, ifViewing: 6))
        #expect(await store.revision() == before + 1)
        let saved = try #require(await store.item(id))
        #expect(saved.progress.value == 0.4)
        #expect(saved.timeSeconds == 960)
        #expect(saved.playing == true)
        #expect(saved.reaction.value == .love)
        #expect(saved.title == "Fight Club")
        #expect(saved.posterPath == "/preserved.jpg")
        #expect(saved.year == 1999)
        #expect(saved.genreIDs == [18, 53])
        #expect(saved.voteAverage == 8.4)
    }

    /// Opt-in because this measures thousands of real WAL commits. Use the printed matched samples rather than a
    /// timing threshold: CI filesystem load is not a correctness signal. The populated row is the production shape
    /// whose duplicate JSON decode #635 removes, while the public store call keeps transaction and encode costs in
    /// the measurement.
    @Test("benchmark: accepted viewing CAS on a populated SQLite row",
          .enabled(if: viewingCASBenchmarkEnabled))
    func acceptedViewingCASBenchmark() async throws {
        let iterations = Int(ProcessInfo.processInfo.environment["DEN_VIEWING_CAS_BENCH_ITERATIONS"] ?? "") ?? 2_000
        let samples = Int(ProcessInfo.processInfo.environment["DEN_VIEWING_CAS_BENCH_SAMPLES"] ?? "") ?? 7
        var cpuSamples: [Double] = []
        var wallSamples: [Double] = []

        for sample in 0..<samples {
            let fixture = try tempLibrary()
            do {
                let store = try SQLiteLibraryStore(path: fixture.path)
                var receipt = LibraryRecord(
                    id: id, status: .inProgress, progress: 0.1, timeSeconds: 240, playing: true,
                    reaction: .love, addedAt: t, watchedAt: Date(timeIntervalSince1970: 900),
                    title: "The Representative Populated Movie Record", posterPath: "/posters/populated.jpg",
                    year: 2026, genreIDs: [12, 18, 28, 35, 53, 80, 878], voteAverage: 8.7,
                    at: Date(timeIntervalSince1970: 1_000)
                )
                receipt.viewing = 11
                receipt.displayCheckedAt = Date(timeIntervalSince1970: 950)
                try await store.upsert(receipt)

                // Settle statement allocation, WAL creation and page-cache faults outside the measured interval.
                for index in 0..<50 {
                    receipt.progress = Stamped(0.11 + Double(index) / 10_000, at: Date(timeIntervalSince1970: 1_001 + Double(index)))
                    #expect(try await store.upsert(receipt, ifViewing: 11))
                }

                let cpuStarted = Self.processCPUSeconds()
                let wallStarted = DispatchTime.now().uptimeNanoseconds
                for index in 0..<iterations {
                    receipt.progress = Stamped(
                        0.2 + Double(index) / Double(iterations * 2),
                        at: Date(timeIntervalSince1970: 2_000 + Double(index))
                    )
                    receipt.timeSeconds = 480 + Double(index)
                    #expect(try await store.upsert(receipt, ifViewing: 11))
                }
                let wall = Double(DispatchTime.now().uptimeNanoseconds - wallStarted) / 1_000_000_000
                let cpu = Self.processCPUSeconds() - cpuStarted
                cpuSamples.append(cpu)
                wallSamples.append(wall)
                print(String(format: "BENCH viewing CAS sample %d: %d writes, cpu %.6f s, wall %.6f s",
                             sample + 1, iterations, cpu, wall))
            }
            try FileManager.default.removeItem(at: fixture.directory)
        }

        let cpuMedian = cpuSamples.sorted()[samples / 2]
        let wallMedian = wallSamples.sorted()[samples / 2]
        print(String(format: "BENCH viewing CAS median: %d samples x %d writes, cpu %.6f s, wall %.6f s",
                     samples, iterations, cpuMedian, wallMedian))
    }

    /// Process CPU time (user + system), independent of filesystem waits.
    private static func processCPUSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    @Test("a concrete fenced conditional write reaches SQLite and rejects a stale viewing")
    func fencedConditionalWriteDispatchesToSQLite() async throws {
        let fixture = try tempLibrary()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try SQLiteLibraryStore(path: fixture.path)
        let initial = viewing(6, progress: 0.1, seconds: 240, at: 6)
        try await store.upsert(initial)
        let before = try #require(await store.revision())
        let fence = LibraryRuntimeWriteFence()
        let generation = fence.setActive(true)
        let token = try #require(fence.token(for: id, requiring: generation))

        #expect(try await store.upsert(
            viewing(6, progress: 0.4, seconds: 960, at: 7),
            ifViewing: 6, fence: fence, token: token
        ))
        let accepted = try #require(await store.item(id))
        #expect(accepted.progress.value == 0.4)
        #expect(!(try await store.upsert(
            viewing(5, progress: 1, seconds: 2_400, at: 8),
            ifViewing: 5, fence: fence, token: token
        )))
        #expect(await store.item(id) == accepted)
        #expect(await store.revision() == before + 1)
    }

    @Test("a failed conditional write rolls back and leaves the database usable")
    func conditionalWriteRollsBackAfterSQLiteError() async throws {
        let fixture = try tempLibrary()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try SQLiteLibraryStore(path: fixture.path)
        let viewing6 = viewing(6, progress: 0.1, seconds: 240, at: 6)
        try await store.upsert(viewing6)
        let before = try #require(await store.revision())
        let cadence = viewing(6, progress: 0.4, seconds: 960, at: 7)
        try executeSQLite(
            "CREATE TRIGGER reject_conditional BEFORE INSERT ON records "
                + "BEGIN SELECT RAISE(ABORT, 'conditional write refused'); END;",
            at: fixture.path
        )

        await #expect(throws: (any Error).self) {
            _ = try await store.upsert(cadence, ifViewing: 6)
        }
        #expect(await store.item(id) == viewing6)
        #expect(await store.revision() == before, "the aborted insert and revision trigger both roll back")

        try executeSQLite("DROP TRIGGER reject_conditional;", at: fixture.path)
        #expect(try await store.upsert(cadence, ifViewing: 6),
                "the same connection accepts a later transaction after rollback")
        #expect(await store.item(id)?.progress.value == 0.4)
        #expect(await store.revision() == before + 1)
    }
}
