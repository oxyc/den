import Compression
import CryptoKit
@testable import Den
@testable import DenKit
import DenLibraryClient
import Foundation
import SQLite3
import Testing

/// Real application/session/store composition; only the HTTP service is replaced.
@MainActor
struct MobileCommandFixture {
    static let owner = ProfileDirectory.ProfileID(rawValue: "00112233445566778899aabbccddeeff")
    static let otherKid = ProfileDirectory.ProfileID(rawValue: "22223333444455556666777788889999")
    static let kid = ProfileDirectory.ProfileID(rawValue: "11112222333344445555666677778888")
    static let titleID = MediaIdentifier(482_001, .movie)
    static let deniedID = MediaIdentifier(482_002, .movie)
    static let seriesID = MediaIdentifier(482_003, .tv)
    let state: MobileAppState
    let runtime: MobileAppRuntime
    let edge: MobileCommandEdge
    let directory: URL
    let localDirectory: URL
    let pairedRoot: URL
    let secure: any SecureStore
    let household: HouseholdSession
    private let libraryKey: Data

    // Keep the real profile/wire setup together so test authority is explicit.
    // swiftlint:disable:next function_body_length
    static func open(kidTitle: Bool = false, deniedTitle: Bool = false, kidSeries: Bool = false,
                     kidSeriesTitleRecord: Bool = true, addonManifest: URL? = nil,
                     addonHTTP: (any HTTPClient)? = nil,
                     playbackSources: (any MobilePlaybackSourceResolving)? = nil,
                     pairedCacheFiles: any PairedLibraryCacheFileManaging = FileManager.default,
                     secure suppliedSecure: (any SecureStore)? = nil) async throws -> Self {
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let edge = MobileCommandEdge()
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: key))
        let ownerKey = Data(repeating: 0x11, count: 32)
        let otherKidKey = Data(repeating: 0x33, count: 32)
        let kidKey = Data(repeating: 0x22, count: 32)
        let profiles = [
            profile(owner, "owner", ownerKey, clock: 1),
            profile(otherKid, "kid", otherKidKey, clock: 10),
            profile(kid, "kid", kidKey, clock: 20),
        ].joined(separator: ",")
        let document = """
        {"format":4,"kind":"profiles","schema":1,"owner":"\(owner.rawValue)",
         "migration":{"version":1,"attempt":"0123456789abcdef0123456789abcdef",
          "source":{"generation":7,"head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          "backup":{"id":"backup-7","digest":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
          "ownerProfile":"\(owner.rawValue)",
          "ownerHead":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},
         "profiles":{\(profiles)}}
        """
        try await seed(document, name: "profiles", keys: keys, edge: edge)
        let pin = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        let settings = SettingsRow(name: "keys", managed: ["parentalPIN": .string(pin)],
                                   device: "a1b2c3d4e5f60718", known: nil, now: Date(timeIntervalSince1970: 1))
        let sealedSettings = try LibraryWire.seal(.settings(settings), keys: keys)
        await edge.inject(library: keys.id, k: sealedSettings.k, v: sealedSettings.v)
        if let addonManifest {
            let plugins = SettingsRow(
                name: "plugins", managed: [addonManifest.absoluteString: .bool(true)],
                device: "a1b2c3d4e5f60718", known: nil, now: Date(timeIntervalSince1970: 2)
            )
            let sealedPlugins = try LibraryWire.seal(.settings(plugins), keys: keys)
            await edge.inject(library: keys.id, k: sealedPlugins.k, v: sealedPlugins.v)
        }
        if kidTitle || kidSeries {
            var approvals: [String] = []
            if kidTitle { approvals.append(#""movie:482001":{"value":"allow","at":[50,0,"a1b2c3d4e5f60718"]}"#) }
            if kidSeries { approvals.append(#""tv:482003":{"value":"allow","at":[50,0,"a1b2c3d4e5f60718"]}"#) }
            let approval = """
            {"format":4,"kind":"kid-title-approvals","schema":1,"kid":"\(kid.rawValue)",
             "approvals":{\(approvals.joined(separator: ","))}}
            """
            try await seed(approval, name: KidTitleApprovals.logicalName(kid: kid.rawValue), keys: keys, edge: edge)
            let kidKeys = LibraryWire.Keys(libraryKey: SymmetricKey(data: kidKey))
            var records: [LibraryRecord] = []
            if kidTitle { records.append(syncedRecord) }
            if deniedTitle { records.append(deniedRecord) }
            if kidSeries && kidSeriesTitleRecord { records.append(syncedSeriesRecord) }
            for record in records {
                let sealed = try LibraryWire.seal(.document(try LibraryDocument.title(
                    TitleRow(record: record, device: "a1b2c3d4e5f60718", known: nil), over: nil
                )), keys: kidKeys)
                await edge.inject(library: kidKeys.id, k: sealed.k, v: sealed.v)
            }
        }
        let secure = suppliedSecure ?? InMemorySecureStore()
        let household = try #require(HouseholdSession(
            host: "Command test", hostDeviceID: nil, linkKey: Data(repeating: 0x44, count: 32), libraryKey: key
        ))
        #expect(HouseholdSessionStore(secure: secure).save(household))
        let localDirectory = FileManager.default.temporaryDirectory.appending(path: "command-local-\(UUID())")
        try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
        let pairedRoot = FileManager.default.temporaryDirectory.appending(path: "command-paired-\(UUID())")
        let directory = pairedRoot.appending(path: PairedLibrarySession.namespaceID(for: household))
        if kidTitle || kidSeries {
            let profileDirectory = directory.appending(path: "Profiles/\(kid.rawValue)")
            try FileManager.default.createDirectory(at: profileDirectory, withIntermediateDirectories: true)
            let store = try SQLiteLibraryStore(path: profileDirectory.appending(path: "library.sqlite").path)
            if kidTitle { try await store.upsert(syncedRecord) }
            if deniedTitle { try await store.upsert(deniedRecord) }
            if kidSeries && kidSeriesTitleRecord { try await store.upsert(syncedSeriesRecord) }
        }
        let state = MobileAppState(
            secure: secure, http: edge, edgeURL: URL(string: "https://command-\(UUID()).test")!,
            addonHTTP: addonHTTP, playbackSources: playbackSources,
            localLibraryDirectory: localDirectory,
            pairedLibraryRootDirectory: pairedRoot, pairedLibraryCacheFiles: pairedCacheFiles
        )
        await state.start()
        let session = try #require(state.pairedLibrarySession)
        try #require(session.status == .profileSelectionRequired)
        try #require(await session.selectProfile(kidTitle || kidSeries ? kid : owner, ownerPIN: "1234") == .activated)
        if kidTitle {
            try #require(state.library?.record(titleID)?.title == "Command Movie")
        }
        return Self(
            state: state, runtime: MobileAppRuntime(state: state), edge: edge, directory: directory,
            localDirectory: localDirectory, pairedRoot: pairedRoot, secure: secure, household: household,
            libraryKey: key
        )
    }

    private static var syncedRecord: LibraryRecord {
        LibraryRecord(id: titleID, status: .watched, addedAt: Date(timeIntervalSince1970: 1),
                      title: "Command Movie", posterPath: "/command.jpg", voteAverage: 8,
                      at: Date(timeIntervalSince1970: 1))
    }

    private static var deniedRecord: LibraryRecord {
        LibraryRecord(id: deniedID, status: .watched, addedAt: Date(timeIntervalSince1970: 1),
                      title: "Restricted Movie", posterPath: "/restricted.jpg", voteAverage: 8,
                      at: Date(timeIntervalSince1970: 1))
    }

    private static var syncedSeriesRecord: LibraryRecord {
        LibraryRecord(id: seriesID, status: .inProgress, progress: 0.4,
                      addedAt: Date(timeIntervalSince1970: 1), title: "Command Series",
                      posterPath: "/series.jpg", voteAverage: 8, at: Date(timeIntervalSince1970: 1))
    }

    func read(_ profile: ProfileDirectory.ProfileID) async throws -> [LibraryRecord] {
        let path = directory.appending(path: "Profiles/\(profile.rawValue)/library.sqlite").path
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        return await (try SQLiteLibraryStore(path: path)).allIncludingTombstones()
    }

    func events(_ profile: ProfileDirectory.ProfileID) async throws -> [TrackerEvent] {
        if let session = state.pairedLibrarySession, session.activeProfile?.id == profile,
           let library = session.library {
            return try await library.store.trackerEvents()
        }
        return try await SQLiteLibraryStore(path: directory.appending(path: "Profiles/\(profile.rawValue)/library.sqlite").path).trackerEvents()
    }

    func replaceKidTitleApprovals(_ identifiers: Set<MediaIdentifier>) async throws {
        let approvals = identifiers.map { identifier in
            "\"\(identifier.mediaType.rawValue):\(identifier.id.rawValue)\":" +
                "{\"value\":\"allow\",\"at\":[60,0,\"a1b2c3d4e5f60718\"]}"
        }.joined(separator: ",")
        let document = """
        {"format":4,"kind":"kid-title-approvals","schema":1,"kid":"\(Self.kid.rawValue)",
         "approvals":{\(approvals)}}
        """
        try await Self.seed(
            document, name: KidTitleApprovals.logicalName(kid: Self.kid.rawValue),
            keys: LibraryWire.Keys(libraryKey: SymmetricKey(data: libraryKey)), edge: edge
        )
    }

    /// Offers exactly these plugins through the household settings log, newer than the opening snapshot.
    func replacePlugins(_ manifests: [URL]) async throws {
        let plugins = SettingsRow(
            name: "plugins", managed: Dictionary(uniqueKeysWithValues: manifests.map { ($0.absoluteString, .bool(true)) }),
            device: "a1b2c3d4e5f60718", known: nil, now: Date(timeIntervalSince1970: 60)
        )
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: libraryKey))
        let sealed = try LibraryWire.seal(.settings(plugins), keys: keys)
        await edge.inject(library: keys.id, k: sealed.k, v: sealed.v)
    }

    func rejectWrites(_ rejected: Bool) throws {
        let path = directory.appending(path: "Profiles/\(Self.owner.rawValue)/library.sqlite").path
        var connection: OpaquePointer?
        try #require(sqlite3_open(path, &connection) == SQLITE_OK)
        defer { sqlite3_close(connection) }
        let sql = rejected
            ? "CREATE TRIGGER reject_command BEFORE INSERT ON records BEGIN SELECT RAISE(ABORT, 'test write refusal'); END;"
            : "DROP TRIGGER reject_command;"
        try #require(sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK)
    }

    func close() {
        state.pairedLibrarySession?.deactivate()
        DenSystemCommandCenter.handler = nil
        // Retain isolated fixture stores for failure evidence; do not unlink still-retiring SQLite handles.
    }

    private static func profile(_ id: ProfileDirectory.ProfileID, _ role: String, _ key: Data, clock: Int) -> String {
        let age = role == "kid" ? "9" : "null"
        let unknown = role == "kid" ? "block" : "allow"
        return """
        "\(id.rawValue)":{"id":"\(id.rawValue)","role":"\(role)",
         "display":{"value":{"name":"\(role)"},"at":[\(clock),0,"a1b2c3d4e5f60718"]},
         "library":{"value":{"keyVersion":1,"key":"\(key.base64EncodedString())"},"at":[\(clock),1,"a1b2c3d4e5f60718"]},
         "policy":{"value":{"maximumAge":\(age),"unknownRatings":"\(unknown)"},"at":[\(clock),2,"a1b2c3d4e5f60718"]},
         "deleted":{"value":false,"at":[\(clock),3,"a1b2c3d4e5f60718"]}}
        """
    }

    private static func seed(_ json: String, name: String, keys: LibraryWire.Keys, edge: MobileCommandEdge) async throws {
        let source = Data(json.utf8)
        var compressed = [UInt8](repeating: 0, count: 8_192)
        let count = source.withUnsafeBytes { bytes in
            compression_encode_buffer(&compressed, compressed.count, bytes.bindMemory(to: UInt8.self).baseAddress!,
                                      source.count, nil, COMPRESSION_ZLIB)
        }
        try #require(count > 0)
        let sealed = try LibraryWire.seal(Data([0]) + compressed.prefix(count), name: name, keys: keys)
        await edge.inject(library: keys.id, k: sealed.k, v: sealed.v)
    }
}

/// Separate wire logs per key, with a deterministic barrier at the actual discovery HTTP boundary.
actor MobileCommandEdge: HTTPClient {
    private struct Entry { let k: String; let seq: Int; let v: String }
    private struct Log { var rows: [String: Entry] = [:]; var head = 0 }
    private struct Write: Decodable { let k: String; let base: Int; let v: String }
    private struct Envelope: Decodable { let writes: [Write] }
    private var logs: [String: Log] = [:]
    private(set) var discoveryRequests = 0
    private(set) var detailRequests = 0
    private var held = false
    private var responseStatus = 200
    private var searchDelay: Duration?
    private var changesTimeOut = false
    private var release: CheckedContinuation<Void, Never>?
    private var entered: [CheckedContinuation<Void, Never>] = []

    func holdSearch(status: Int = 200) { held = true; responseStatus = status }
    /// Every library pull fails as a slow away-from-home network does: `NSURLErrorTimedOut`.
    func timeOutChanges(_ value: Bool) { changesTimeOut = value }
    private func failIfChangesTimeOut() throws {
        if changesTimeOut { throw URLError(.timedOut) }
    }
    func delaySearch(by delay: Duration?) { searchDelay = delay }
    func releaseSearch() { held = false; release?.resume(); release = nil }
    func waitForSearch() async {
        if release != nil { return }
        await withCheckedContinuation { entered.append($0) }
    }
    func inject(library: String, k: String, v: String) {
        var log = logs[library] ?? Log()
        log.head += 1
        log.rows[k] = Entry(k: k, seq: log.head, v: v)
        logs[library] = log
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        if url.path.contains("/search/") {
            discoveryRequests += 1
            if let searchDelay { try await Task.sleep(for: searchDelay) }
            if held {
                held = false
                await withCheckedContinuation { continuation in
                    release = continuation
                    entered.forEach { $0.resume() }; entered.removeAll()
                }
            }
            return answer(url, status: responseStatus, body: ["page": 1, "total_pages": 1, "total_results": 1,
                "results": [["id": 482_001, "media_type": "movie", "title": "Command Movie",
                             "overview": "", "vote_average": 8, "adult": false]]])
        }
        if url.path.hasSuffix("/tv/482003") {
            detailRequests += 1
            return answer(url, body: [
                "id": 482_003, "name": "Command Series", "overview": "", "tagline": "",
                "poster_path": "/series.jpg", "backdrop_path": NSNull(), "vote_average": 8,
                "first_air_date": "2020-01-01", "genres": [], "episode_run_time": [45],
                "status": "Returning Series", "homepage": NSNull(),
                "last_episode_to_air": ["id": 1, "season_number": 1, "episode_number": 2,
                                        "name": "Second", "air_date": "2020-01-02"],
                "seasons": [["id": 1, "season_number": 1, "name": "Season 1", "overview": "",
                             "poster_path": NSNull(), "episode_count": 2, "air_date": "2020-01-01"]],
                "content_ratings": ["results": []], "watch/providers": ["results": [:]],
                "external_ids": ["imdb_id": "tt4820003"],
            ])
        }
        if url.path.hasSuffix("/external_ids") {
            return answer(url, body: ["imdb_id": "tt0482001"])
        }
        let library = url.deletingLastPathComponent().lastPathComponent
        if url.path.hasSuffix("/changes") { return try changes(url, library: library) }
        if url.path.hasSuffix("/batch") { return try batch(request, url, library: library) }
        if url.path.hasSuffix("/member") { return answer(url, body: ["ok": true]) }
        return answer(url, status: 404, body: ["error": "not_found"])
    }

    private func changes(_ url: URL, library: String) throws -> (Data, HTTPURLResponse) {
        try failIfChangesTimeOut()
        let log = logs[library] ?? Log()
        let since = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "since" }?.value.flatMap(Int.init) ?? 0
        let rows = log.rows.values.filter { $0.seq > since }.sorted { $0.seq < $1.seq }
            .map { ["k": $0.k, "seq": $0.seq, "v": $0.v] as [String: Any] }
        return answer(url, body: ["entries": rows, "head": log.head, "more": false, "generation": "gen1"])
    }

    private func batch(_ request: URLRequest, _ url: URL, library: String) throws -> (Data, HTTPURLResponse) {
        let writes = try JSONDecoder().decode(Envelope.self, from: request.httpBody ?? Data()).writes
        var log = logs[library] ?? Log()
        var applied: [[String: Any]] = []
        var conflicts: [[String: Any]] = []
        for write in writes {
            if let old = log.rows[write.k], old.seq != write.base {
                conflicts.append(["k": old.k, "seq": old.seq, "v": old.v])
            } else {
                log.head += 1
                log.rows[write.k] = Entry(k: write.k, seq: log.head, v: write.v)
                applied.append(["k": write.k, "seq": log.head])
            }
        }
        logs[library] = log
        return answer(url, body: ["head": log.head, "applied": applied, "conflicts": conflicts, "generation": "gen1"])
    }

    private func answer(_ url: URL, status: Int = 200, body: [String: Any]) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["x-den-generation": "gen1", "x-den-wire-min": "4",
                                                      "Cache-Control": "no-store"])!
        return ((try? JSONSerialization.data(withJSONObject: body)) ?? Data(), response)
    }
}
