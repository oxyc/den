import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// A stamp from the future is not believed (den-spec §4; issue #8, N1): it would win every merge for good.
@Suite("Future stamps")
struct FutureStampTests {
    private let now = Date(timeIntervalSince1970: 1_789_000_000)
    private func stamp(_ secondsFromNow: Double, _ device: String = "evil") -> WireStamp {
        WireStamp(t: TitleRow.milliseconds(now.addingTimeInterval(secondsFromNow)), c: 0, d: device)
    }

    @Test("date-to-wire projection saturates every non-representable value")
    func test_millisecondBounds() {
        #expect(TitleRow.milliseconds(TitleRow.date(.max)) == .max)
        #expect(TitleRow.milliseconds(TitleRow.date(.min)) == .min)
        #expect(TitleRow.milliseconds(Date(timeIntervalSince1970: .infinity)) == .max)
        #expect(TitleRow.milliseconds(Date(timeIntervalSince1970: -.infinity)) == .min)
        #expect(TitleRow.milliseconds(Date(timeIntervalSince1970: .nan)) == 0)
    }

    @Test("a stamp over a day ahead reads as the zero stamp; one within the day is kept")
    func test_demotion() {
        let row = TitleRow(schema: 2, title: WireTitle(type: .movie, id: 1),
                           status: WireStamped(.watched, at: stamp(4_000_000_000)),
                           resume: WireProgress(value: 1, at: stamp(3600, "tv01"), viewing: 0),
                           reaction: WireStamped(.love, at: stamp(90_000)), deleted: WireStamped(false, at: stamp(-10)),
                           dismissed: WireStamped(false, at: .zero), episodesReset: stamp(200_000), addedAt: 0,
                           watchedAt: nil)
        guard case .title(let believed) = WireRow.title(row).demotingFutureStamps(now: now) else {
            Issue.record("expected a title row")
            return
        }
        #expect(believed.status.at == .zero)
        #expect(believed.reaction.at == .zero)
        #expect(believed.episodesReset == .zero)
        #expect(believed.resume.at == stamp(3600, "tv01"), "an hour's clock drift is believed")
        #expect(believed.deleted.at == stamp(-10))
    }

    @Test("a row stamped in the future loses to a real edit, and the next write heals it")
    func test_futureRowLosesAndHeals() async throws {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 13, count: 32)))
        let edge = FakeLibraryEdge()
        let bogus = TitleRow(schema: 2, title: WireTitle(type: .movie, id: 603),
                             status: WireStamped(.watchlist, at: WireStamp(t: 4_102_444_800_000, c: 0, d: "evil")),
                             resume: WireProgress(value: 0, at: .zero, viewing: 0), reaction: WireStamped(nil, at: .zero),
                             deleted: WireStamped(false, at: .zero), dismissed: WireStamped(false, at: .zero),
                             episodesReset: nil, addedAt: 0, watchedAt: nil)
        let document = try LibraryDocument.title(bogus, over: nil)
        let sealed = try LibraryWire.seal(.document(document), keys: keys)
        edge.state.withLock { state in
            state.head = 1
            state.token = keys.token
            state.rows[sealed.k] = LibraryLogClient.Entry(k: sealed.k, seq: 1, v: sealed.v)
        }
        let store = InMemoryLibraryStore()
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        let log = try LibraryLog(store: store, client: client, keys: keys,
                                 device: "aaaaaaaaaaaaaaaa", statePath: ":memory:")
        await log.sync()

        let dune = MediaIdentifier(603, .movie)
        try await store.upsert(LibraryStateMachine.markWatched(try #require(await store.item(dune)), at: Date()))
        #expect(await store.item(dune)?.status.value == .watched, "a real edit beats the year-2100 stamp")
        await log.sync()
        let stored = try #require(edge.state.withLock { $0.rows[sealed.k] })
        guard case .row(.document(let healedDocument)) = LibraryWire.openEntry(k: sealed.k, v: stored.v, keys: keys)
        else { Issue.record("the healed title document no longer opens"); return }
        let healed = try #require(healedDocument.titleRow)
        #expect(healed.status.value == .watched)
        #expect(healed.status.at.t < 4_102_444_800_000)
    }
}
