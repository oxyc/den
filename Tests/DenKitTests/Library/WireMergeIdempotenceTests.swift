import Foundation
import Testing
@testable import DenKit

/// `TitleRow.merge`, `EpisodeRow.merge` and `WireRow.merge` return the left side without crossing the Rust
/// boundary when both sides are already equal — the reconciler re-merges nearly every row against an unchanged
/// copy of itself twice a minute, and each of those was a JSON round trip.
///
/// That shortcut is sound only if the policy itself returns a row untouched when merged with its own equal. So
/// these call `SyncCore` directly rather than the wrappers, which would short-circuit and prove nothing. If the
/// policy ever starts normalising a row on the way through — bumping a schema, dropping fields it does not
/// know — these fail and the shortcut has to go.
@Suite("Wire merge is idempotent in the shared policy")
struct WireMergeIdempotenceTests {
    private func stamp(_ milliseconds: Int64, _ device: String = "tv01") -> WireStamp {
        WireStamp(t: milliseconds, c: 0, d: device)
    }

    @Test("a title row merged with its equal comes back unchanged")
    func test_titleRowIdempotent() throws {
        let row = TitleRow(schema: 2, title: WireTitle(type: .movie, id: 603),
                           status: WireStamped(.watched, at: stamp(1_700_000_000_000)),
                           resume: WireProgress(value: 1, at: stamp(1_700_000_001_000), viewing: 2),
                           reaction: WireStamped(.love, at: stamp(1_700_000_002_000)),
                           deleted: WireStamped(false, at: stamp(1_700_000_003_000)),
                           dismissed: WireStamped(true, at: stamp(1_700_000_004_000)),
                           episodesReset: stamp(1_700_000_005_000), addedAt: 1_600_000_000_000,
                           watchedAt: 1_700_000_006_000)
        #expect(try SyncCore.merge(row, row) == row)
    }

    @Test("an episode row merged with its equal comes back unchanged")
    func test_episodeRowIdempotent() throws {
        let row = EpisodeRow(schema: 2, title: WireTitle(type: .tv, id: 245_441), season: 1, episode: 5,
                             progress: WireProgress(value: 0.4, at: stamp(1_700_000_000_000), viewing: 1))
        #expect(try SyncCore.merge(row, row) == row)
    }

    /// The field nobody here knows about is the one a normalising merge would quietly drop, and the row would
    /// be written back to the log without it.
    @Test("a row carrying fields this build does not know keeps them through a merge with its equal")
    func test_unknownFieldsSurvive() throws {
        let row = EpisodeRow(schema: 2, title: WireTitle(type: .tv, id: 245_441), season: 2, episode: 1,
                             progress: WireProgress(value: 0, at: stamp(1_700_000_000_000), viewing: 0),
                             unknown: ["somethingNewer": .string("kept")])
        #expect(try SyncCore.merge(row, row) == row)
    }
}
