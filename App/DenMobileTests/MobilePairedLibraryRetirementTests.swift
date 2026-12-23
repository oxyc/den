@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Testing

@Suite("Mobile paired library retirement", .serialized)
@MainActor
struct MobilePairedLibraryRetirementTests {
    @Test("a forgotten household fences its late constructor failure")
    func lateHouseholdOpenFailureIsStale() async throws {
        let secure = InMemorySecureStore()
        let household = try #require(HouseholdSession(
            host: "Stale household", hostDeviceID: nil,
            linkKey: Data(repeating: 0x44, count: 32), libraryKey: Data(repeating: 0x55, count: 32)
        ))
        #expect(HouseholdSessionStore(secure: secure).save(household))
        let local = FileManager.default.temporaryDirectory.appending(path: "stale-open-local-\(UUID())")
        let paired = FileManager.default.temporaryDirectory.appending(path: "stale-open-paired-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: local)
            try? FileManager.default.removeItem(at: paired)
        }
        let gate = HouseholdOpenFailureGate()
        let state = MobileAppState(
            secure: secure, http: MobileCommandEdge(), edgeURL: URL(string: "https://stale-open.test")!,
            localLibraryDirectory: local, pairedLibraryRootDirectory: paired
        )
        state.testingHouseholdOpenProbe = { _ in try await gate.failWhenReleased() }
        let start = Task { await state.start() }
        await gate.waitForArrival()

        state.forgetHousehold()
        #expect(state.sessionState == .missing)
        await gate.release()
        await start.value

        #expect(state.householdOpenError == nil,
                "the retired household's late error must not cover its replacement authority")
        #expect(state.sessionState == .missing)
    }

    @Test("a protected key reset blocks Forget before authority or storage changes")
    func keyResetBlocksForget() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        #expect(fixture.secure.set("protected-reset", for: .libraryKeyPending))
        let session = try #require(fixture.state.pairedLibrarySession)

        fixture.state.forgetHousehold()

        #expect(fixture.state.pairedLibrarySession === session)
        #expect(fixture.state.sessionState == .available)
        #expect(FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.pairedRoot.appending(path: "Retired").path))
        #expect(fixture.state.sessionNotice?.contains("Finish the saved household operation") == true)
    }

    @Test("Kid journal ownership blocks its household but does not trap a different household")
    func kidJournalProtectionIsHouseholdScoped() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        let current = PairedLibrarySession.namespaceID(for: fixture.household)
        #expect(fixture.secure.set(try kidJournal(owner: current), for: .kidProfileCreationJournal))

        fixture.state.forgetHousehold()
        #expect(fixture.state.sessionState == .available)
        #expect(fixture.state.sessionNotice?.contains("saved household operation") == true)

        #expect(fixture.secure.set(try kidJournal(owner: "another-household"),
                                   for: .kidProfileCreationJournal))
        fixture.state.forgetHousehold()
        #expect(fixture.state.sessionState == .missing)
        #expect(fixture.secure.hasValue(for: .kidProfileCreationJournal))
    }

    @Test("relink accepts only the household that owns the preserved Kid journal")
    func kidJournalConstrainsRelink() throws {
        let secure = InMemorySecureStore()
        let owner = try #require(HouseholdSession(
            host: "Owner", hostDeviceID: nil, linkKey: Data(repeating: 0x11, count: 32),
            libraryKey: Data(repeating: 0x12, count: 32)
        ))
        let foreign = try #require(HouseholdSession(
            host: "Foreign", hostDeviceID: nil, linkKey: Data(repeating: 0x21, count: 32),
            libraryKey: Data(repeating: 0x22, count: 32)
        ))
        #expect(secure.set(try kidJournal(owner: PairedLibrarySession.namespaceID(for: owner)),
                           for: .kidProfileCreationJournal))
        let state = MobileAppState(secure: secure)
        let store = HouseholdSessionStore(secure: secure)

        #expect(store.save(foreign))
        #expect(!state.validateKidJournalOwner(foreign))
        #expect(store.load() == .missing)
        #expect(store.save(owner))
        #expect(state.validateKidJournalOwner(owner))
    }

    @Test("a failed quarantine keeps the household linked and a retry retires it")
    func quarantineFailureRetries() async throws {
        let files = FaultingPairedCacheFiles()
        let fixture = try await MobileCommandFixture.open(pairedCacheFiles: files)
        defer { fixture.close() }
        files.failMove = true

        fixture.state.forgetHousehold()
        #expect(fixture.state.sessionState == .available)
        #expect(FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(fixture.state.sessionNotice?.contains("link was kept") == true)

        files.failMove = false
        fixture.state.forgetHousehold()
        #expect(fixture.state.sessionState == .missing)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(FileManager.default.fileExists(atPath: fixture.pairedRoot.appending(path: "Retired").path))
    }

    @Test("a secure-session removal failure restores the live namespace and remains retryable")
    func secureRemovalFailureRestoresCache() async throws {
        let secure = RemoveFailingSecureStore()
        let fixture = try await MobileCommandFixture.open(secure: secure)
        defer { fixture.close() }
        secure.failSessionRemoval = true

        fixture.state.forgetHousehold()
        #expect(fixture.state.sessionState == .available)
        #expect(FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(fixture.state.sessionNotice?.contains("secure session couldn’t be removed") == true)
        for _ in 0..<200 where fixture.state.pairedLibrarySession == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(fixture.state.pairedLibrarySession != nil)

        secure.failSessionRemoval = false
        fixture.state.forgetHousehold()
        #expect(fixture.state.sessionState == .missing)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
    }

    @Test("Forget quarantines live SQLite storage before an old command is released and immediate relink stays separate")
    func heldCommandForgetAndRelink() async throws {
        let fixture = try await MobileCommandFixture.open()
        defer { fixture.close() }
        let oldLibrary = try #require(fixture.state.library)
        await fixture.edge.holdSearch()
        let command = Task { await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")) }
        await fixture.edge.waitForSearch()

        let forgetStarted = ContinuousClock.now
        fixture.state.forgetHousehold()
        let forgetMilliseconds = Perf.milliseconds(forgetStarted.duration(to: .now))
        #expect(fixture.state.sessionState == .missing)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        let retired = fixture.pairedRoot.appending(path: "Retired")
        #expect(FileManager.default.fileExists(atPath: retired.path))
        #expect(FileManager.default.fileExists(atPath: fixture.localDirectory.path),
                "forgetting a household must not retire the local-only library")

        let relinkStarted = ContinuousClock.now
        #expect(HouseholdSessionStore(secure: fixture.secure).save(fixture.household))
        fixture.state.useHouseholdLibrary()
        for _ in 0..<200 where fixture.state.pairedLibrarySession == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let relinked = try #require(fixture.state.pairedLibrarySession)
        for _ in 0..<200 where relinked.status == .opening || relinked.status == .checkingHousehold {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(FileManager.default.fileExists(atPath: retired.path),
                "same-process relink must not unlink files that an old retained model still has open")
        #expect(await relinked.selectProfile(MobileCommandFixture.owner, ownerPIN: "1234") == .activated)
        let relinkMilliseconds = Perf.milliseconds(relinkStarted.duration(to: .now))

        let releaseStarted = ContinuousClock.now
        await fixture.edge.releaseSearch()
        #expect(await command.value == false)
        let oldSettleMilliseconds = Perf.milliseconds(releaseStarted.duration(to: .now))
        print("DEN555_TIMING forget_ms=\(forgetMilliseconds) relink_ms=\(relinkMilliseconds) "
              + "old_operation_settle_ms=\(oldSettleMilliseconds)")
        #expect(await oldLibrary.store.item(MobileCommandFixture.titleID) == nil)
        #expect(await DenSystemCommandCenter.perform(.addToWatchlist("Command Movie")))
        #expect(try await fixture.read(MobileCommandFixture.owner).first?.status.value == .watchlist)
        #expect(await oldLibrary.store.item(MobileCommandFixture.titleID) == nil,
                "new authority must not write through the quarantined old store")
    }

    @Test("retired cache deletion reports failure and retries without touching the active or local namespace")
    func deletionFailureRetries() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "paired-retirement-\(UUID())")
        let local = FileManager.default.temporaryDirectory.appending(path: "local-retirement-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: local)
        }
        let files = FaultingPairedCacheFiles()
        let store = PairedLibraryCacheStore(root: root, files: files)
        let active = try store.activeDirectory(namespace: "household")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: active.appending(path: "library.sqlite"))
        let stagedCache = try store.stage(namespace: "household")
        let staged = try #require(stagedCache)
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: active.appending(path: "library.sqlite"))

        files.failRemove = true
        #expect(throws: (any Error).self) { try store.removeRetired() }
        #expect(FileManager.default.fileExists(atPath: active.path))
        #expect(FileManager.default.fileExists(atPath: local.path))
        files.failRemove = false
        try store.removeRetired()
        #expect(!FileManager.default.fileExists(atPath: staged.retired.path))
        #expect(String(data: try Data(contentsOf: active.appending(path: "library.sqlite")), encoding: .utf8) == "new")
        #expect(FileManager.default.fileExists(atPath: local.path))
    }

    @Test("launch reports a retained-cache deletion failure and the next process retries it")
    func launchCleanupFailureRetries() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "paired-launch-cleanup-\(UUID())")
        let localA = FileManager.default.temporaryDirectory.appending(path: "local-launch-cleanup-a-\(UUID())")
        let localB = FileManager.default.temporaryDirectory.appending(path: "local-launch-cleanup-b-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: localA)
            try? FileManager.default.removeItem(at: localB)
        }
        let retired = root.appending(path: "Retired/old")
        try FileManager.default.createDirectory(at: retired, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: retired.appending(path: "library.sqlite"))
        let files = FaultingPairedCacheFiles()
        files.failRemove = true
        let first = MobileAppState(
            secure: InMemorySecureStore(), http: MobileCommandEdge(),
            edgeURL: URL(string: "https://cleanup-first.test")!, localLibraryDirectory: localA,
            pairedLibraryRootDirectory: root, pairedLibraryCacheFiles: files
        )
        await first.start()
        #expect(first.sessionNotice?.contains("couldn’t finish erasing") == true)
        #expect(FileManager.default.fileExists(atPath: retired.path))

        files.failRemove = false
        let relaunched = MobileAppState(
            secure: InMemorySecureStore(), http: MobileCommandEdge(),
            edgeURL: URL(string: "https://cleanup-second.test")!, localLibraryDirectory: localB,
            pairedLibraryRootDirectory: root, pairedLibraryCacheFiles: files
        )
        await relaunched.start()
        #expect(relaunched.sessionNotice == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "Retired").path))
    }

    @Test("launch removes only the exact legacy diagnostics report")
    func launchDeletesLegacyDiagnosticsOnly() async throws {
        let documents = FileManager.default.temporaryDirectory.appending(path: "legacy-diagnostics-\(UUID())")
        let local = FileManager.default.temporaryDirectory.appending(path: "legacy-diagnostics-local-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: documents)
            try? FileManager.default.removeItem(at: local)
        }
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let legacy = documents.appending(path: "atlas-debug.txt")
        let sibling = documents.appending(path: "viewer-owned.txt")
        try Data("private old report".utf8).write(to: legacy)
        try Data("keep".utf8).write(to: sibling)

        let state = MobileAppState(
            secure: InMemorySecureStore(), http: MobileCommandEdge(),
            edgeURL: URL(string: "https://diagnostics-cleanup.test")!, localLibraryDirectory: local,
            retiredDiagnosticsDirectory: documents
        )
        await state.start()

        #expect(state.didStart)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        #expect(FileManager.default.fileExists(atPath: sibling.path))
    }

    @Test("an absent legacy report stays absent without removal work")
    func absentLegacyDiagnosticsIsIdempotent() async throws {
        let documents = FileManager.default.temporaryDirectory.appending(path: "absent-diagnostics-\(UUID())")
        let local = FileManager.default.temporaryDirectory.appending(path: "absent-diagnostics-local-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: documents)
            try? FileManager.default.removeItem(at: local)
        }
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let files = FaultingPairedCacheFiles()
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: MobileCommandEdge(),
            edgeURL: URL(string: "https://diagnostics-absent.test")!, localLibraryDirectory: local,
            retiredDiagnosticsDirectory: documents, retiredDiagnosticsFiles: files
        )

        await state.start()
        await state.retryRetiredDiagnosticsCleanupIfNeeded()
        await state.retryRetiredDiagnosticsCleanupIfNeeded()

        #expect(files.removeAttempts == 0)
        #expect(state.sessionNotice?.contains("old diagnostics file") != true)
    }

    @Test("protected legacy diagnostics deletion retries after unlock")
    func protectedDiagnosticsDeletionRetriesAfterUnlock() async throws {
        let documents = FileManager.default.temporaryDirectory.appending(path: "protected-diagnostics-\(UUID())")
        let local = FileManager.default.temporaryDirectory.appending(path: "protected-diagnostics-local-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: documents)
            try? FileManager.default.removeItem(at: local)
        }
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let legacy = documents.appending(path: "atlas-debug.txt")
        try Data("private old report".utf8).write(to: legacy)
        let files = FaultingPairedCacheFiles()
        files.failRemove = true
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: MobileCommandEdge(),
            edgeURL: URL(string: "https://diagnostics-retry.test")!, localLibraryDirectory: local,
            retiredDiagnosticsDirectory: documents, retiredDiagnosticsFiles: files
        )

        await state.start()
        #expect(state.didStart, "cleanup failure does not block launch")
        #expect(FileManager.default.fileExists(atPath: legacy.path))
        #expect(files.removeAttempts == 1)
        #expect(state.sessionNotice?.contains("old diagnostics file") == true)

        files.failRemove = false
        await state.retryRetiredDiagnosticsCleanupIfNeeded()
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        #expect(files.removeAttempts == 2)
        #expect(state.sessionNotice?.contains("old diagnostics file") != true)
    }
}

private func kidJournal(owner: String) throws -> String {
    let authority: [String: Any] = [
        "profile": "00112233445566778899aabbccddeeff",
        "key": Data(repeating: 0x44, count: 32).base64EncodedString(),
        "maximumAge": 9,
        "display": ["value": ["name": "Sam"], "at": ["d": String(owner.prefix(16))]],
    ]
    let journal: [String: Any] = [
        "householdID": owner,
        "state": "journaled",
        "authority": authority,
        "candidateRetired": false,
    ]
    return try JSONSerialization.data(withJSONObject: journal).base64EncodedString()
}

private actor HouseholdOpenFailureGate {
    struct Expected: Error {}
    private var arrived = false
    private var released = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func failWhenReleased() async throws {
        arrived = true
        arrivalWaiters.forEach { $0.resume() }
        arrivalWaiters.removeAll()
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
        throw Expected()
    }

    func waitForArrival() async {
        if arrived { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func release() {
        released = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }
}

private final class FaultingPairedCacheFiles: PairedLibraryCacheFileManaging {
    var failRemove = false
    var failMove = false
    private(set) var removeAttempts = 0

    func fileExists(atPath path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
    func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool,
                         attributes: [FileAttributeKey: Any]?) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: createIntermediates, attributes: attributes
        )
    }
    func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if failMove { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.moveItem(at: srcURL, to: dstURL)
    }
    func removeItem(at url: URL) throws {
        removeAttempts += 1
        if failRemove { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.removeItem(at: url)
    }
    func url(for directory: FileManager.SearchPathDirectory, in domain: FileManager.SearchPathDomainMask,
             appropriateFor url: URL?, create shouldCreate: Bool) throws -> URL {
        try FileManager.default.url(for: directory, in: domain, appropriateFor: url, create: shouldCreate)
    }
}

private final class RemoveFailingSecureStore: SecureStore, @unchecked Sendable {
    private let base = InMemorySecureStore()
    var failSessionRemoval = false

    func string(for key: SecretKey) -> String? { base.string(for: key) }
    func read(_ key: SecretKey) -> SecureRead { base.read(key) }
    func set(_ value: String?, for key: SecretKey) -> Bool {
        if failSessionRemoval, key == .mobileHouseholdSession, value == nil { return false }
        return base.set(value, for: key)
    }
    func insertIfMissing(_ value: String, for key: SecretKey) -> SecureInsert {
        base.insertIfMissing(value, for: key)
    }
    func replace(_ value: String, replacing expected: String, for key: SecretKey) -> SecureReplace {
        base.replace(value, replacing: expected, for: key)
    }
    func removeAll() { base.removeAll() }
}
