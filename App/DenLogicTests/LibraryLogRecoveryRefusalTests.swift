import DenKit
import Foundation
import Testing
@testable import Den

/// den-spec recovery §7: the TV reconciles at launch, once a day, and after a generation change. A refused member
/// proof (`GET /recovery` 403) is an answer: asked again on every sync it was a 403 every few seconds during playback.
@MainActor
@Suite("Library log: a refused recovery proof is asked once")
struct LibraryLogRecoveryRefusalTests {
    private static let syncs = 6

    @Test("after a 403, more syncs ask den-edge no more until the library key changes")
    func test_refusedProofAskedOnce() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-refused-recovery") }) { fixture in
            let edge = LogEdge()
            edge.recoveryStatus = 403
            let keychain = InMemorySecureStore()
            let tv = makeTV(edge, keychain: keychain, root: fixture.root)
            fixture.observe(tv)
            fixture.beforeReleasingOwners = { [tv] in await tv.retireTestFixtureWork() }
            await tv.sync()
            #expect(edge.recoveryRequests == 1, "the launch reconcile asks once")
            for _ in 0..<Self.syncs { await tv.sync() }
            #expect(edge.recoveryRequests == 1, "\(Self.syncs) more syncs after the 403 asked again")

            // Another TV's key reset arrives through the Keychain: a different library key is a different proof.
            _ = keychain.set(Data(repeating: 7, count: 32).base64EncodedString(), for: .libraryKey)
            await tv.sync()
            #expect(edge.recoveryRequests == 2, "the new library's proof was never asked about")
            for _ in 0..<Self.syncs { await tv.sync() }
            #expect(edge.recoveryRequests == 2, "the new proof, refused too, was asked about again")
        }
    }

    @Test("a list den-edge didn't answer still retries on the next sync")
    func test_failureStaysArmed() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "library-failed-recovery") }) { fixture in
            let edge = LogEdge()
            edge.recoveryStatus = 503
            let tv = makeTV(edge, root: fixture.root)
            fixture.observe(tv)
            fixture.beforeReleasingOwners = { [tv] in await tv.retireTestFixtureWork() }
            for _ in 0..<3 { await tv.sync() }
            #expect(edge.recoveryRequests == 3)
        }
    }

    private func makeTV(_ edge: LogEdge, keychain: InMemorySecureStore = InMemorySecureStore(),
                        root: URL) -> LibraryLogSync {
        let statePath = root.appendingPathComponent("log.sqlite").path
        return LibraryLogSync(library: LibraryModel(store: InMemoryLibraryStore()), http: edge,
                              statePath: statePath, secure: keychain,
                              defaults: UserDefaults(suiteName: "library-log-\(UUID())")!)
    }
}
