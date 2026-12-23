import Foundation
import Testing
@testable import DenKit

/// A local edit den-core writes nothing for must cost one `apply_write`, not one per sync: the TV keeps its newer stamp,
/// so without a memory of den-core's answer every push would ask again (den-spec wire/library-v4.md §8).
@Suite("Library v4 writes settle once the state does")
struct LibraryV4FilmWriteTests: LibraryV4Testing {
    private func titleDocument(_ edge: FakeLibraryEdge, _ id: MediaIdentifier) throws -> LibraryDocument? {
        let k = LibraryWire.hex(LibraryWire.rowMac("title:movie:\(id.id.rawValue)", keys: keys))
        guard let entry = edge.state.withLock({ $0.rows[k] }),
              case .row(.document(let document)) = LibraryWire.openEntry(k: k, v: entry.v, keys: keys) else { return nil }
        return document
    }

    @Test("marking a film watched that another device already marked asks den-core once, then quiet syncs cost nothing")
    func declinedFilmMarkIsAskedOnce() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let (storeA, storeB) = (InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist, addedAt: at(0),
                                                                    at: at(1))]), InMemoryLibraryStore())
        let tvA = try log(edge, store: storeA)
        let tvB = try log(edge, store: storeB, device: "bbbbbbbbbbbbbbbb")
        await tvA.sync()
        await tvB.sync()
        try await storeA.upsert(LibraryStateMachine.markWatched(try #require(await storeA.item(dune)), at: at(10)))
        await tvA.sync()
        await tvB.sync()
        let watch = try #require(try titleDocument(edge, dune)?.body["watch"])
        // B marks it watched again, later. Its resume moves to the new time (written), but the film is watched
        // already, so for the mark den-core writes nothing.
        try await storeB.upsert(LibraryStateMachine.markWatched(try #require(await storeB.item(dune)), at: at(21)))
        let settling = SyncCoreTally()
        await SyncCoreTally.$current.withValue(settling) {
            await tvB.sync()
            await tvB.sync()
        }
        #expect(settling.byOp["columns_apply_batch"] == 2, "the resume, then the mark: \(settling.byOp)")

        let writes = edge.state.withLock(\.writes)
        let quiet = SyncCoreTally()
        await SyncCoreTally.$current.withValue(quiet) {
            for _ in 0..<5 { await tvB.sync() }
        }
        #expect(quiet.byOp["columns_apply_batch"] == nil && quiet.byOp["doc_merge"] == nil, "\(quiet.byOp)")
        #expect(edge.state.withLock(\.writes) == writes, "nothing to write")
        let document = try #require(try titleDocument(edge, dune))
        #expect(document.body["status"]?.object?["value"] == .string("watched"))
        #expect(document.body["watch"] == watch, "A's viewing is the film's one play")
        #expect(await storeB.item(dune)?.status.value == .watched)
    }

    @Test("a season document settles when playback stops: quiet syncs stage nothing and ask den-core nothing")
    func seasonSettlesAfterPlayback() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let episodes = FakeEpisodes()
        let tv = try log(edge, episodes: episodes)
        await tv.sync()
        for (tick, value) in [(30.0, 0.1), (60, 0.2), (90, 0.3)] {
            await episodes.set(EpisodeState(series: severance, season: 1, episode: 4, progress: value,
                                            progressAt: at(tick), seconds: tick))
            await tv.sync()
        }
        let writes = edge.state.withLock(\.writes)
        let tally = SyncCoreTally()
        await SyncCoreTally.$current.withValue(tally) {
            for _ in 0..<6 { await tv.sync() }
        }
        #expect(tally.byOp["columns_apply_batch"] == nil && tally.byOp["doc_merge"] == nil, "\(tally.byOp)")
        #expect(edge.state.withLock(\.writes) == writes)
        let season = try #require(await tv.known.values.compactMap { $0.row.document }
            .first { $0.name == "season:tv:95396:1" })
        #expect(season.body["episodes"]?.object?["4"]?.object?["progress"]?.object?["value"] == .number(0.3))
    }
}
