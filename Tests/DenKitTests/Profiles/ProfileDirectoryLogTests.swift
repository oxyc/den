import Compression
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import DenKit

private final class ApprovalDiagnosticsCapture: LogSink, @unchecked Sendable {
    private let storage = Mutex<[LogEvent]>([])
    func write(_ event: LogEvent) { storage.withLock { $0.append(event) } }
    var messages: [String] { storage.withLock { $0.map(\.message) } }
}

private actor RefusingProfileActivityStore: LibraryStore {
    func item(_ id: MediaIdentifier) -> LibraryRecord? { nil }
    func upsert(_ item: LibraryRecord) throws { throw LibraryStoreError() }
    func allActive() -> [LibraryRecord] { [] }
    func allIncludingTombstones() -> [LibraryRecord] { [] }
    func watchlist() -> [LibraryRecord] { [] }
    func continueWatching() -> [LibraryRecord] { [] }
    func revision() -> Int? { nil }
    func durableRevision() -> Int? { nil }
}

private actor DirectoryAwareSettings: SettingsSyncing {
    private(set) var observedState: ProfileDirectoryState = .absent
    private(set) var emittedPersonalBeforeDirectory = false

    func settings() -> [String: [String: ConfigValue?]] {
        if observedState == .absent { emittedPersonalBeforeDirectory = true }
        return ["prefs": ["den.hideAnime": .bool(true)]]
    }

    func apply(_ changes: [String: [String: ConfigValue?]]) {}

    func observeProfileDirectory(_ state: ProfileDirectoryState) {
        observedState = state
    }
}

@Suite("Profile directory household row")
struct ProfileDirectoryLogTests: LibraryV4Testing {
    private let ownerID = "00112233445566778899aabbccddeeff"
    private let kidID = "11112222333344445555666677778888"
    private let ownerKey = "ERERERERERERERERERERERERERERERERERERERERERE="
    private let kidKey = "IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI="
    private let rotatedKidKey = "MzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzM="

    @Test("the authenticated profiles row crosses den-core and remains outside activity rows")
    func wireRecognition() throws {
        let document = try directory(name: "Owner", extensionValue: "kept")
        let sealed = try seal(document)

        guard case .profileDirectory(let projected) = LibraryWire.openEntry(
            k: sealed.k, v: sealed.v, keys: keys
        ) else {
            Issue.record("profiles did not open as a validated directory")
            return
        }
        #expect(projected.ownerID.rawValue == ownerID)
        #expect(projected.canonicalDocument.object?["futureDirectoryFact"] == .string("kept"))

        let misnamed = try seal(document, name: "profiles-shadow")
        #expect(LibraryWire.openEntry(k: misnamed.k, v: misnamed.v, keys: keys) == .unreadable("identity"))

        let uncommitted = try directory(includeMigration: false)
        let invalid = try seal(uncommitted)
        #expect(LibraryWire.openEntry(k: invalid.k, v: invalid.v, keys: keys) == .invalidProfileDirectory)
    }

    @Test("a directory pulled this pass fences legacy personal settings before write-back")
    func directoryObservationPrecedesSettingsWriteBack() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 4)
        inject(try seal(directory()), into: edge)
        let settings = DirectoryAwareSettings()
        let household = try log(edge, settings: settings)

        _ = await household.sync()

        guard case .valid = await settings.observedState else {
            Issue.record("the settings writer did not observe the authenticated directory")
            return
        }
        #expect(!(await settings.emittedPersonalBeforeDirectory),
                "the same sync pass must not recreate a personal preference after the topology rewrite")
    }

    @Test("a newer invalid directory deactivates the prior one and stays closed after relaunch")
    func invalidReplacementPersists() async throws {
        try await withLibraryLogFixture(prefix: "profiles-log") { fixture in
            let edge = FakeLibraryEdge(wireMinimum: 4)
            inject(try seal(directory()), into: edge)
            let first = try fixture.log { try log(edge, statePath: $0) }

            #expect(await first.pull() == 1)
            guard case .valid(let initial) = await first.profileDirectoryState else {
                Issue.record("initial directory was not selectable")
                return
            }
            #expect(initial.liveEntry(id: .init(rawValue: kidID)) != nil)
            #expect(await first.known.isEmpty, "household control state must not project as activity")

            inject(try seal(directory(includeMigration: false)), into: edge)
            #expect(await first.pull() == 1)
            #expect(await first.profileDirectoryState == .invalid)

            let relaunched = try fixture.log { try log(edge, statePath: $0) }
            #expect(await relaunched.profileDirectoryState == .invalid)
            #expect(await relaunched.head == edge.state.withLock(\.head),
                    "an invalid latest row is remembered, not retried as Owner")
            let cache = try KeyValueTable(path: fixture.statePath, table: "library_log_\(keys.id)")
            let cached = try #require(cache.all()["profileDirectory"])
            #expect(!String(decoding: cached, as: UTF8.self).contains("Owner"),
                    "the cache retains ciphertext, not profile keys or names")
        }
    }

    @Test("directory safety does not wait behind a failing activity store")
    func controlStatePrecedesActivity() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 4)
        inject(try seal(directory()), into: edge)
        let household = try log(edge, store: RefusingProfileActivityStore())
        _ = await household.pull()
        guard case .valid = await household.profileDirectoryState else {
            Issue.record("initial directory missing")
            return
        }

        inject(try seal(directory(includeMigration: false)), into: edge)
        inject(try LibraryWire.seal(.document(title(550)), keys: keys), into: edge)
        _ = await household.pull()

        #expect(await household.profileDirectoryState == .invalid)
        #expect(await household.head == 1, "the failed activity page retries without reviving the older directory")
    }

    @Test("tombstones and key rotations replace every prior selectable entry")
    func replacementInvalidatesSelections() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 4)
        inject(try seal(directory()), into: edge)
        let household = try log(edge)
        _ = await household.pull()

        inject(try seal(directory(options: .init(kidDeleted: true, kidKeyVersion: 2,
                                                 kidLibraryKey: rotatedKidKey))), into: edge)
        #expect(await household.pull() == 1)
        guard case .valid(let replaced) = await household.profileDirectoryState else {
            Issue.record("replacement directory did not validate")
            return
        }
        let kid = try #require(replaced.entries[.init(rawValue: kidID)])
        #expect(kid.isDeleted)
        #expect(kid.library.keyVersion == 2)
        #expect(kid.library.key == Data(repeating: 0x33, count: 32))
        #expect(replaced.liveEntry(id: kid.id) == nil)
    }

    @Test("a store generation change cannot retain the old directory")
    func generationResetClearsDirectory() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 4)
        inject(try seal(directory()), into: edge)
        let household = try log(edge)
        _ = await household.pull()
        guard case .valid = await household.profileDirectoryState else {
            Issue.record("initial directory missing")
            return
        }

        edge.state.withLock { state in
            state.rows = [:]
            state.head = 0
            state.generation = "gen2"
        }
        _ = await household.pull()
        #expect(await household.profileDirectoryState == .absent)
        let snapshot = await household.profileDirectorySnapshot
        #expect(snapshot == ProfileDirectorySnapshot(state: .absent, generation: "gen2"))
    }

    @Test("duplicate live keys fail closed but tombstones retain their historical key")
    func duplicateLiveKeyFailsClosed() throws {
        let duplicate = try seal(directory(options: .init(kidLibraryKey: ownerKey)))
        #expect(LibraryWire.openEntry(k: duplicate.k, v: duplicate.v, keys: keys) == .invalidProfileDirectory)

        let tombstone = try seal(directory(options: .init(kidDeleted: true, kidLibraryKey: ownerKey)))
        guard case .profileDirectory(let projected) = LibraryWire.openEntry(
            k: tombstone.k, v: tombstone.v, keys: keys
        ) else {
            Issue.record("a deleted profile may retain its old library reference")
            return
        }
        #expect(projected.entries[.init(rawValue: kidID)]?.isDeleted == true)
    }

    private struct DirectoryOptions {
        var kidDeleted = false
        var kidKeyVersion = 1
        var kidLibraryKey: String?
    }

    // MARK: Per-Kid title approvals (profiles-v1 §5.1)

    private func approvals(kid: String? = nil, _ entries: String) throws -> JSONValue {
        let json = """
        {"format":4,"kind":"kid-title-approvals","schema":1,"kid":"\(kid ?? kidID)","approvals":{\(entries)}}
        """
        return try JSONValue.parse(Data(json.utf8))
    }

    private func allow(_ key: String, at clock: Int) -> String {
        "\"\(key)\":{\"value\":\"allow\",\"at\":[\(clock),0,\"a1b2c3d4e5f60718\"]}"
    }

    private func tombstone(_ key: String, at clock: Int) -> String {
        "\"\(key)\":{\"value\":\"tombstone\",\"at\":[\(clock),0,\"a1b2c3d4e5f60718\"]}"
    }

    private func sealApprovals(_ document: JSONValue, kid: String? = nil) throws -> (k: String, v: String) {
        try seal(document, name: "kid-title-approvals:\(kid ?? kidID)")
    }

    @Test("an approval row is attributed to its Kid by its key, and a misnamed one is unreadable")
    func approvalWireRecognition() throws {
        let document = try approvals(allow("movie:550", at: 20))
        let sealed = try sealApprovals(document)
        #expect(LibraryWire.openEntry(k: sealed.k, v: sealed.v, keys: keys)
            == .kidTitleApprovals(kid: kidID, document: document))
        let misnamed = try seal(document, name: "kid-title-approvals:\(ownerID)")
        #expect(LibraryWire.openEntry(k: misnamed.k, v: misnamed.v, keys: keys) == .unreadable("identity"))
    }

    @Test("an owner-approved title is admitted for that Kid only; a tombstone and a stale allow approve nothing")
    func approvalsAreEffectiveForOneKid() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 4)
        inject(try seal(directory()), into: edge)
        inject(try sealApprovals(try approvals(allow("movie:550", at: 20) + "," + tombstone("tv:1399", at: 21)
            + "," + allow("movie:7", at: 22))), into: edge)
        let household = try log(edge)
        _ = await household.pull()

        #expect(await household.approvedTitles(forKid: kidID) == [MediaIdentifier(550, .movie),
                                                                  MediaIdentifier(7, .movie)])
        #expect(await household.approvedTitles(forKid: ownerID).isEmpty, "no approval document for Owner")
        #expect(await household.approvedTitles(forKid: "99999999999999999999999999999999").isEmpty)

        // The Owner later withdraws one: a fresh tombstone, retaining the key.
        inject(try sealApprovals(try approvals(tombstone("movie:550", at: 30) + "," + allow("movie:7", at: 22))),
               into: edge)
        _ = await household.pull()
        #expect(await household.approvedTitles(forKid: kidID) == [MediaIdentifier(7, .movie)])
    }

    @Test("approvals survive a relaunch, and die with the Kid or with a directory den-core refuses")
    func approvalsPersistAndFollowTheDirectory() async throws {
        try await withLibraryLogFixture(prefix: "approvals-log") { fixture in
            let edge = FakeLibraryEdge(wireMinimum: 4)
            inject(try seal(directory()), into: edge)
            inject(try sealApprovals(try approvals(allow("movie:550", at: 20))), into: edge)
            let first = try fixture.log { try log(edge, statePath: $0) }
            _ = await first.pull()
            #expect(await first.approvedTitles(forKid: kidID) == [MediaIdentifier(550, .movie)])

            let relaunched = try fixture.log { try log(edge, statePath: $0) }
            #expect(await relaunched.approvedTitles(forKid: kidID) == [MediaIdentifier(550, .movie)],
                    "read back from the state table, not asked of den-edge again")

            inject(try seal(directory(options: .init(kidDeleted: true))), into: edge)
            _ = await relaunched.pull()
            #expect(await relaunched.approvedTitles(forKid: kidID).isEmpty,
                    "deleting the Kid makes its approvals ineffective")

            inject(try seal(directory(includeMigration: false)), into: edge)
            _ = await relaunched.pull()
            #expect(await relaunched.approvedTitles(forKid: kidID).isEmpty,
                    "an invalid directory approves nothing")
        }
    }

    @Test("a document den-core refuses approves nothing")
    func invalidApprovalDocumentApprovesNothing() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 4)
        inject(try seal(directory()), into: edge)
        // `movie:0` is outside the packed title identity bound.
        inject(try sealApprovals(try approvals(allow("movie:0", at: 20) + "," + allow("movie:550", at: 21))), into: edge)
        let household = try log(edge)
        _ = await household.pull()
        #expect(await household.approvedTitles(forKid: kidID).isEmpty)
    }

    @Test("an approval refusal reaches every diagnostics sink without profile, title, document, or core error facts")
    func invalidApprovalDiagnosticIsContentFree() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 4)
        inject(try seal(directory()), into: edge)
        inject(try sealApprovals(try approvals(allow("movie:0åäö", at: 20)
            + "," + allow("movie:550", at: 21))), into: edge)
        let household = try log(edge)
        _ = await household.pull()

        let diagnostics = ApprovalDiagnosticsCapture()
        let remote = ApprovalDiagnosticsCapture()
        let ring = RingBufferSink(capacity: 10)
        let log = DenLog(sinks: [diagnostics, ring, remote], minLevel: .debug)
        #expect(await household.approvedTitles(forKid: kidID, diagnostics: log).isEmpty)
        log.flush()

        let expected = ["kid title approvals: validation_refused; none apply"]
        #expect(diagnostics.messages == expected)
        #expect(remote.messages == expected)
        #expect(ring.snapshot().map(\.message) == expected)
        let joined = diagnostics.messages.joined(separator: "\n")
        for privateValue in [kidID, "movie:0åäö", "movie:550", "den-core input", "åäö"] {
            #expect(!joined.contains(privateValue))
        }
    }

    private func directory(name: String = "Owner", includeMigration: Bool = true,
                           extensionValue: String = "root", options: DirectoryOptions = .init()) throws -> JSONValue {
        let migration = includeMigration ? """
        ,"migration":{"version":1,"attempt":"0123456789abcdef0123456789abcdef",
          "source":{"generation":7,"head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          "backup":{"id":"backup-7","digest":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
          "ownerProfile":"\(ownerID)",
          "ownerHead":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}
        """ : ""
        let json = """
        {"format":4,"kind":"profiles","schema":1,"owner":"\(ownerID)",
         "futureDirectoryFact":"\(extensionValue)"\(migration),"profiles":{
          "\(ownerID)":\(entry(id: ownerID, role: "owner", name: name, key: ownerKey,
                                   options: .init(age: "null", unknown: "allow", clock: 1))),
          "\(kidID)":\(entry(id: kidID, role: "kid", name: "Kid", key: options.kidLibraryKey ?? kidKey,
                                 options: .init(keyVersion: options.kidKeyVersion, age: "12", unknown: "block",
                                                deleted: options.kidDeleted, clock: 10)))}}
        """
        return try JSONValue.parse(Data(json.utf8))
    }

    private struct EntryOptions {
        var keyVersion = 1
        var age: String
        var unknown: String
        var deleted = false
        var clock: Int
    }

    private func entry(id: String, role: String, name: String, key: String, options: EntryOptions) -> String {
        """
        {"id":"\(id)","role":"\(role)","futureEntryFact":{"kept":true},
         "display":{"value":{"name":"\(name)"},"at":[\(options.clock),0,"a1b2c3d4e5f60718"]},
         "library":{"value":{"keyVersion":\(options.keyVersion),"key":"\(key)"},
                    "at":[\(options.clock),1,"a1b2c3d4e5f60718"]},
         "policy":{"value":{"maximumAge":\(options.age),"unknownRatings":"\(options.unknown)","futurePolicy":true},
                   "at":[\(options.clock),2,"a1b2c3d4e5f60718"]},
         "deleted":{"value":\(options.deleted),"at":[\(options.clock),3,"a1b2c3d4e5f60718"]}}
        """
    }

    private func seal(_ document: JSONValue, name: String = "profiles") throws -> (k: String, v: String) {
        let source = try JSONEncoder().encode(document)
        var compressed = [UInt8](repeating: 0, count: max(4096, source.count * 2))
        let written = source.withUnsafeBytes { sourceBytes in
            compression_encode_buffer(&compressed, compressed.count,
                                      sourceBytes.bindMemory(to: UInt8.self).baseAddress!, source.count,
                                      nil, COMPRESSION_ZLIB)
        }
        guard written > 0 else { throw CompressionError.failed }
        return try LibraryWire.seal(Data([0]) + compressed.prefix(written), name: name, keys: keys)
    }

    private enum CompressionError: Error { case failed }
}
