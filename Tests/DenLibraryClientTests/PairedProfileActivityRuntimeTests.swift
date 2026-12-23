import CryptoKit
@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Synchronization
import Testing

@MainActor
@Suite("Paired profile activity runtime")
struct PairedProfileActivityRuntimeTests {
    private struct PreparationObservation {
        let directory: URL
        let hasLibrary: Bool
        let hasEpisodes: Bool
        let hasLog: Bool
    }

    private let profileID = ProfileDirectory.ProfileID(rawValue: "11112222333344445555666677778888")
    private let profileKey = Data(repeating: 0x42, count: 32)
    private let edgeURL = URL(string: "https://edge.test/runtime")!
    private let deviceID = "0000000000000001"

    @Test("factory uses stable profile paths and reapplies platform protection after SQLite creation")
    func stablePathsAndPreparation() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var observations: [PreparationObservation] = []
        let factory = factory(root: root, edge: RuntimeEdge()) { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            observations.append(PreparationObservation(
                directory: directory,
                hasLibrary: FileManager.default.fileExists(
                    atPath: directory.appendingPathComponent("library.sqlite").path
                ),
                hasEpisodes: FileManager.default.fileExists(
                    atPath: directory.appendingPathComponent("episodes.sqlite").path
                ),
                hasLog: FileManager.default.fileExists(
                    atPath: directory.appendingPathComponent("activity-log.sqlite").path
                )
            ))
        }

        let runtime = try await factory.open(entry())
        let expected = root.appendingPathComponent("Profiles", isDirectory: true)
            .appendingPathComponent(profileID.rawValue, isDirectory: true)

        #expect(runtime.directory == expected)
        #expect(observations.count == 1,
                "episode and activity-log restoration is deferred until after cached title presentation")
        #expect(observations[0].directory == expected)
        #expect(!observations[0].hasLibrary && !observations[0].hasEpisodes && !observations[0].hasLog)

        #expect(await runtime.synchronize() == .completed(changed: 0))
        #expect(observations.count == 2)
        #expect(observations[1].hasLibrary && observations[1].hasEpisodes && observations[1].hasLog,
                "the second platform pass sees and can protect every late-created SQLite file")
    }

    @Test("profile activity uses the authenticated entry key and announces wire 4")
    func exactKeyAndWire() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let edge = RuntimeEdge()
        let transport = HeaderRecordingHTTP(base: edge)
        let runtime = try await factory(root: root, edge: transport).open(entry())
        let item = MediaItem(identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
                             posterPath: "/poster.jpg", backdropPath: nil, voteAverage: 8,
                             releaseDate: nil)

        await runtime.library.addToWatchlist(item)
        #expect(await runtime.synchronize() == .completed(changed: 0))

        let exact = LibraryWire.Keys(libraryKey: SymmetricKey(data: profileKey))
        let wrong = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 0x24, count: 32)))
        #expect(edge.containsDocument(named: "title:movie:550", keys: exact))
        #expect(!edge.containsDocument(named: "title:movie:550", keys: wrong))
        #expect(transport.wireVersions() == Set(["4"]))
        #expect(LibraryLogClient.wireVersion == 4)
    }

    @Test("deactivation cancels an owned sync and prevents late publication or later requests")
    func deactivationFence() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = RequestGate()
        let edge = RuntimeEdge(existing: true, gate: gate)
        let runtime = try await factory(root: root, edge: edge).open(entry())
        let remote = try LibraryDocument(body: [
            "format": .number(4), "kind": .string("title"),
            "title": .object(["type": .string("movie"), "id": .number(550)]),
            "status": .object(["value": .string("watchlist"),
                               "at": .array([.number(1_789_000_000_000), .number(0),
                                             .string("web0000000000001")])]),
        ])
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: profileKey))
        let sealed = try LibraryWire.seal(.document(remote), keys: keys, write: true)
        edge.inject(k: sealed.k, v: sealed.v)
        var changes = 0
        runtime.library.onChange = { changes += 1 }

        let pass = Task { await runtime.synchronize(waitForDisplay: true) }
        await gate.waitUntilEntered()
        runtime.deactivate()
        await gate.release()

        #expect(await pass.value == .inactive)
        #expect(!runtime.isActive)
        #expect(runtime.library.contentRevision == 0)
        #expect(runtime.library.watchlist.isEmpty)
        let requests = edge.requestCount()
        #expect(await runtime.synchronize() == .inactive)
        #expect(edge.requestCount() == requests)
        await runtime.library.addToWatchlist(item(603, "The Matrix"))
        #expect(changes == 0, "deactivation removes the scheduling callback owned by the parent session")
    }

    @Test("Visitor activity is visit-local and makes no profile or tracker request")
    func visitorIsLocalOnly() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let edge = RuntimeEdge()
        let factory = factory(root: root, edge: edge)
        let visit = UUID()
        let first = try await factory.openVisitor(id: visit, owner: entry(role: .owner))

        await first.library.addToWatchlist(item(550, "Fight Club"))
        #expect(await first.synchronize() == .completed(changed: 0))
        #expect(first.library.watchlist.map(\.id) == [MediaIdentifier(550, .movie)])
        #expect(edge.requestCount() == 0)
        #expect(await first.assistantConnections() == nil)
        #expect(await first.authenticatedRemotePlays() == nil)
        #expect(first.playbackReceiptLog() == nil)

        first.deactivate()
        let reopened = try await factory.openVisitor(id: visit, owner: entry(role: .owner))
        #expect(await reopened.synchronize() == .completed(changed: 0))
        #expect(reopened.library.watchlist.map(\.id) == [MediaIdentifier(550, .movie)])
        #expect(edge.requestCount() == 0)
    }

    @Test("Visitor retirement is an exact reversible namespace move")
    func visitorRetirement() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let factory = factory(root: root, edge: RuntimeEdge())
        let visit = UUID()
        _ = try await factory.openVisitor(id: visit, owner: entry(role: .owner))
        let receipt = UUID()

        let staged = try factory.retireVisitor(visit, receipt: receipt)
        #expect(!factory.visitorExists(visit))
        #expect(factory.retiredVisitor(id: visit, receipt: receipt) != nil)
        #expect(factory.restoreVisitor(staged))
        #expect(factory.visitorExists(visit))
    }

    @Test("a sticky Visitor marker never recreates a missing visit as empty activity")
    func missingVisitorRestoreFailsClosed() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let factory = factory(root: root, edge: RuntimeEdge())
        let visit = UUID()

        await #expect(throws: PairedProfileActivityRuntimeFactory.OpenError.invalidProfileID) {
            _ = try await factory.openVisitor(
                id: visit, owner: entry(role: .owner), requireExisting: true
            )
        }
        #expect(!factory.visitorExists(visit))
    }

    @Test("invalid path identities and unsupported roles fail before storage or network work")
    func rejectsUnsafeEntries() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let edge = RuntimeEdge()
        var preparations = 0
        let factory = factory(root: root, edge: edge) { _ in preparations += 1 }

        await #expect(throws: PairedProfileActivityRuntimeFactory.OpenError.invalidProfileID) {
            _ = try await factory.open(entry(id: .init(rawValue: "../outside")))
        }
        await #expect(throws: PairedProfileActivityRuntimeFactory.OpenError.unsupportedRole) {
            _ = try await factory.open(entry(role: .adult))
        }
        #expect(preparations == 0)
        #expect(edge.requestCount() == 0)
    }

    private func factory(root: URL, edge: any HTTPClient,
                         prepare: @escaping PairedProfileActivityRuntimeFactory.DirectoryPreparation = { directory in
                             try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                         }) -> PairedProfileActivityRuntimeFactory {
        PairedProfileActivityRuntimeFactory(
            householdDirectory: root, http: edge, edgeURL: edgeURL,
            deviceIdentity: { LibraryDeviceIdentityResolution(id: deviceID) },
            prepareDirectory: prepare
        )
    }

    private func entry(id: ProfileDirectory.ProfileID? = nil,
                       role: ProfileDirectory.Role = .kid) -> ProfileDirectory.Entry {
        ProfileDirectory.Entry(
            id: id ?? profileID, role: role, display: .init(name: "Kids", avatar: "fox"),
            library: .init(keyVersion: 7, key: profileKey),
            policy: .init(maximumAge: 9, unknownRatings: .block), isDeleted: false
        )
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("paired-profile-runtime-\(UUID())",
                                                                      isDirectory: true)
    }

    private func item(_ id: Int, _ title: String) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: title, overview: "",
                  posterPath: "/\(id).jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil)
    }
}

private final class HeaderRecordingHTTP: HTTPClient, @unchecked Sendable {
    private let base: any HTTPClient
    private let versions = Mutex(Set<String>())

    init(base: any HTTPClient) {
        self.base = base
    }

    func wireVersions() -> Set<String> { versions.withLock { $0 } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if let value = request.value(forHTTPHeaderField: "x-den-wire") {
            _ = versions.withLock { $0.insert(value) }
        }
        return try await base.data(for: request)
    }
}
