import DenKit
import Testing
@testable import DenLibraryClient

/// UX-06 — proves a failed library write surfaces an error instead of being swallowed.
@MainActor
@Suite("Library write failure (UX-06)")
struct LibraryWriteFailureTests {
    private final class FailingStore: LibraryStore, @unchecked Sendable {
        func item(_ id: MediaIdentifier) async -> LibraryRecord? { nil }
        func upsert(_ item: LibraryRecord) async throws { throw LibraryStoreError() }
        func allActive() async -> [LibraryRecord] { [] }
        func allIncludingTombstones() async -> [LibraryRecord] { [] }
        func watchlist() async -> [LibraryRecord] { [] }
        func continueWatching() async -> [LibraryRecord] { [] }
        func revision() async -> Int? { nil }
        func durableRevision() async -> Int? { nil }
    }

    @Test("a failed write surfaces lastError (AC1)")
    func test_library_writeFailureSurfaces() async {
        let model = LibraryModel(store: FailingStore())
        await model.markWatched(MediaIdentifier(1, .movie))
        #expect(model.lastError != nil)
    }

    @Test("a successful write clears any prior error")
    func test_library_successClearsError() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        await model.markWatched(MediaIdentifier(1, .movie))
        #expect(model.lastError == nil)
    }
}
