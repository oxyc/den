import Foundation
import Testing
@testable import DenKit

/// A library den-edge holds no log for and won't start (`403 new_libraries_closed`, `NEW_LIBRARIES=members`): the TV
/// stops writing it, says so, and asks again only after `startRecheck` or once another device has written it.
@Suite("A library den-edge won't start")
struct LibraryStartRefusedTests: LibraryV4Testing {
    @Test("a refused start isn't sent again on every change, is retried after the wait, and ends when the log appears")
    func refusedStartWaits() async throws {
        let edge = FakeLibraryEdge(missing: true)
        edge.state.withLock { $0.batchRefusal = (403, "new_libraries_closed") }
        let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1))])
        let tv = try log(edge, store: store)
        let sent = { edge.state.withLock { ($0.batches, $0.memberRegistrations) } }

        await tv.sync()
        #expect(sent() == (1, 0), "one refused batch, and no membership claimed for a library den-edge doesn't hold")
        #expect(await tv.format.startRefused, "the TV says why nothing it saves leaves it")

        // Every library change schedules a sync, as a TV saving progress does every few seconds.
        for minute in 1...4 {
            let record = try #require(await store.item(dune))
            try await store.upsert(LibraryStateMachine.markWatched(record, at: at(Double(minute * 60))))
            await tv.sync()
        }
        #expect(sent() == (1, 0), "nothing more is sent while the refusal stands")

        // The wait is over: asked once more, and refused once more.
        await tv.backdateStartRefusal(by: LibraryLog.startRecheck)
        await tv.sync()
        #expect(sent() == (2, 0))
        #expect(await tv.format.startRefused)

        // Another device writes the library: the next pull finds it, and this TV writes and registers again.
        edge.state.withLock { $0.batchRefusal = nil }
        inject(try LibraryWire.seal(.document(try title(550)), keys: keys), into: edge)
        await tv.sync()
        #expect(await !tv.format.startRefused)
        #expect(sent().0 > 2, "the kept edits went out")
        #expect(sent().1 == 1, "and its membership was registered")
    }
}

extension LibraryLog {
    /// The refusal as if it had been answered `seconds` earlier.
    func backdateStartRefusal(by seconds: TimeInterval) {
        startRefusedAt = startRefusedAt?.addingTimeInterval(-seconds)
    }
}
