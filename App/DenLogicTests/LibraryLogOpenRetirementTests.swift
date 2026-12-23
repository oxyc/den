import CryptoKit
import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Persistent library-log opening authority")
struct LibraryLogOpenRetirementTests {
    @MainActor
    private struct Rig {
        let fixture: SQLiteTestRoot
        let edge = LogEdge()
        let gate = FixedOpenGate()
        let defaults: UserDefaults
        let library = LibraryModel(store: InMemoryLibraryStore())
        let key: Data
        let namespace: String
        let sync: LibraryLogSync

        init(fixture: SQLiteTestRoot, keyByte: UInt8, namespace: String) throws {
            self.fixture = fixture
            key = Data(repeating: keyByte, count: 32)
            self.namespace = namespace
            defaults = try #require(UserDefaults(suiteName: "fixed-open-\(UUID())"))
            let identity: LibraryDeviceIdentityProvider = {
                LibraryDeviceIdentityResolution(id: "a1b2c3d4e5f60718")
            }
            let edge = self.edge
            let gate = self.gate
            sync = LibraryLogSync(
                library: library, http: edge,
                statePath: fixture.root.appending(path: "fixed-\(UUID()).sqlite").path,
                defaults: defaults, deviceIdentity: identity, fixedLibraryKey: key,
                persistenceNamespace: namespace,
                fixedRuntimeOpening: { library, key, statePath, trackerFeed in
                    let runtime = try await RemoteLibrarySync.open(
                        library: library, http: edge, edgeURL: DenEdge.baseURL(), libraryKey: key,
                        deviceIdentity: identity, statePath: statePath, trackerFeed: trackerFeed,
                        initiallyActive: false
                    )
                    return await gate.hold(runtime)
                }
            )
            fixture.observe(sync) { [sync] in await sync.retireTestFixtureWork() }
        }

        var libraryID: String {
            LibraryWire.Keys(libraryKey: SymmetricKey(data: key)).id
        }
    }

    @MainActor
    private final class FixedOpenGate {
        private var calls = 0
        private var enteredWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
        private var releases: [Int: CheckedContinuation<Void, Never>] = [:]
        private var callers = 0
        private var callerWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

        func hold(_ runtime: RemoteLibrarySync) async -> RemoteLibrarySync {
            calls += 1
            let call = calls
            let ready = enteredWaiters.filter { $0.0 <= calls }
            enteredWaiters.removeAll { $0.0 <= calls }
            ready.forEach { $0.1.resume() }
            await withCheckedContinuation { releases[call] = $0 }
            return runtime
        }

        func waitForCall(_ count: Int) async {
            if calls >= count { return }
            await withCheckedContinuation { enteredWaiters.append((count, $0)) }
        }

        func release(_ call: Int) {
            releases.removeValue(forKey: call)?.resume()
        }

        func callerStarted() {
            callers += 1
            let ready = callerWaiters.filter { $0.0 <= callers }
            callerWaiters.removeAll { $0.0 <= callers }
            ready.forEach { $0.1.resume() }
        }

        func waitForCaller(_ count: Int) async {
            if callers >= count { return }
            await withCheckedContinuation { callerWaiters.append((count, $0)) }
        }

        var callCount: Int { calls }
    }

    @Test("completion after retirement never installs I/O or reactivates writes")
    func retirementFence() async throws {
        try await withRetiredSQLiteFixture(
            { try SQLiteTestRoot(prefix: "fixed-open-retirement") },
            operation: { fixture in
                let rig = try Rig(
                    fixture: fixture, keyByte: 0x52,
                    namespace: "00112233445566778899aabbccddeeff"
                )
                let opening = Task { await rig.sync.openLog() }
                await rig.gate.waitForCall(1)
                rig.sync.setProfileRuntimeActive(false)
                rig.library.setRuntimeActive(false)
                rig.gate.release(1)

                #expect(await opening.value == nil)
                #expect(rig.defaults.string(
                    forKey: "den.libraryLog.libraryID.profile.\(rig.namespace)"
                ) == nil, "a retired open performs no cursor/defaults installation")
                #expect(!rig.edge.exists(rig.libraryID), "opening alone performs no retired transport")
                await rig.library.addToWatchlist(MediaItem(
                    identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
                    posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
                ))
                #expect(rig.library.watchlist.isEmpty,
                        "the late runtime never reopens the retired model write fence")
            }
        )
    }

    @Test("a stale same-key completion cannot clear or replace the current generation's shared open")
    func replacementFence() async throws {
        try await withRetiredSQLiteFixture(
            { try SQLiteTestRoot(prefix: "fixed-open-replacement") },
            operation: { fixture in
                let rig = try Rig(
                    fixture: fixture, keyByte: 0x53,
                    namespace: "11223344556677889900aabbccddeeff"
                )
                let stale = Task { await rig.sync.openLog() }
                await rig.gate.waitForCall(1)
                rig.sync.setProfileRuntimeActive(false)
                rig.library.setRuntimeActive(false)
                rig.sync.setProfileRuntimeActive(true)
                rig.library.setRuntimeActive(true)

                let currentA = Task { await rig.sync.openLog() }
                await rig.gate.waitForCall(2)
                let currentB = Task {
                    rig.gate.callerStarted()
                    return await rig.sync.openLog()
                }
                await rig.gate.waitForCaller(1)
                #expect(rig.gate.callCount == 2, "current callers share one same-key open")

                rig.gate.release(1)
                #expect(await stale.value == nil)
                let currentC = Task {
                    rig.gate.callerStarted()
                    return await rig.sync.openLog()
                }
                await rig.gate.waitForCaller(2)
                #expect(rig.gate.callCount == 2, "the stale defer cannot clear the replacement opening")

                rig.gate.release(2)
                let accepted = try #require(await currentA.value)
                let sharedB = await currentB.value
                let sharedC = await currentC.value
                #expect(sharedB === accepted && sharedC === accepted)

                await rig.library.addToWatchlist(MediaItem(
                    identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
                    posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
                ))
                await rig.sync.sync()
                #expect(rig.edge.exists(rig.libraryID),
                        "the accepted generation preserves fixed-key transport behavior")
            }
        )
    }
}
