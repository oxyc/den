import Foundation
import Testing
@testable import DenKit

/// Delivery's read of the held documents (`pending_targets_v4`) is kept until something it read changes: a document,
/// the delivery facts, or the time a stamp or play more than a day ahead becomes believable (den-core's
/// `reconsider_at`). A clock stepped back is never answered from a read made later.
@Suite("Delivery's pending targets over the held documents")
struct LibraryHeldPendingTests: LibraryV4Testing {
    private func asked(_ body: () async -> Void) async -> [String: Int] {
        let tally = SyncCoreTally()
        await SyncCoreTally.$current.withValue(tally) { await body() }
        return tally.byOp
    }

    @Test("a play more than a day ahead is read again once it is believed, and a clock stepped back asks again")
    func futurePlayIsReadAgainWhenBelieved() async throws {
        let edge = FakeLibraryEdge()
        let tv = try await currentLibrary(edge, store: InMemoryLibraryStore())
        // Another device's film, its one play two days past the time asked about: not believed until a day before it.
        let now = at(2_000_000)
        let play = now.addingTimeInterval(2 * 86_400)
        let film = try title(4242, extra: [
            "status": .object(["value": .string("watched"),
                               "at": .array([.number(1_789_000_000_000), .number(0), .string("0123456789abcdef")])]),
            "watch": .object(["imported": .bool(false), "cleared": .null,
                              "plays": .object(["0": .number(Double(TitleRow.milliseconds(play)))])]),
        ])
        inject(try LibraryWire.seal(.document(film), keys: keys, write: true), into: edge)
        await tv.sync()

        func held(_ seconds: TimeInterval) async -> [String: Int] {
            await asked { _ = await tv.heldRemovals(provider: "simkl", account: "42", now: now + seconds) }
        }
        let query = LibrarySyncCostTests.pendingQuery
        #expect(await held(0) == query)
        #expect(await held(3_600).isEmpty, "nothing held changes reading for an hour")
        #expect(await held(86_401) == query, "the play is within a day now, so the answer is read again")
        #expect(await held(86_000) == query, "a clock stepped back is not answered from a later read")
    }
}
