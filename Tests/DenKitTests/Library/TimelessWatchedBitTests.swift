import Foundation
import Testing
@testable import DenKit

/// A watched bit with no time of its own — what a tracker pull writes, and what the log sends back for an
/// episode whose mark was evicted — says only "this was watched". The push stages every episode state on every
/// sync, so a bit that re-derives a row disagreeing with the log's costs a merge across the Rust boundary each
/// time, loses to the log's real stamp, and is never written. On one device that was 492 episodes doing it
/// twice a minute for nothing.
@Suite("A timeless watched bit the log already records")
struct TimelessWatchedBitTests {
    private let series = MediaIdentifier(245_441, .tv)

    private func watchedRow(season: Int, episode: Int, at: Int64) -> EpisodeRow {
        EpisodeRow(schema: 2, title: WireTitle(type: .tv, id: 245_441), season: season, episode: episode,
                   progress: WireProgress(value: 1, at: WireStamp(t: at, c: 0, d: "web"), viewing: 0))
    }

    private func bit(season: Int, episode: Int) -> EpisodeState {
        var state = EpisodeState(series: series, season: season, episode: episode)
        state.progress = 1
        state.progressAt = Date(timeIntervalSince1970: 0)
        return state
    }

    @Test("adds nothing, so the staged row is the row the log already holds")
    func test_bitCannotRestampAWatchedRow() throws {
        let known = watchedRow(season: 1, episode: 3, at: 1_700_000_000_000)
        let row = try EpisodeRow(state: bit(season: 1, episode: 3), device: "tv01", known: known)
        #expect(row == known, "a bit with no time must not restamp a row that already says watched")
    }

    /// The bit still has to reach the log the first time, or a series watched only through a tracker would
    /// never be recorded at all.
    @Test("but the first sighting is still staged")
    func test_bitWithNoKnownRowIsStaged() throws {
        let row = try EpisodeRow(state: bit(season: 1, episode: 4), device: "tv01", known: nil)
        #expect(row?.progress.value == 1)
        #expect(row?.progress.at.t == 0, "stamped at the epoch, which is what 'no time known' means on the wire")
    }

    /// Only a row that already agrees is left alone. One the log records as unwatched still has to learn it.
    @Test("a row the log says is unwatched still takes the bit")
    func test_bitStillLandsOnAnUnwatchedRow() throws {
        let known = EpisodeRow(schema: 2, title: WireTitle(type: .tv, id: 245_441), season: 1, episode: 5,
                               progress: WireProgress(value: 0, at: WireStamp(t: 0, c: 0, d: "web"), viewing: 0))
        let row = try EpisodeRow(state: bit(season: 1, episode: 5), device: "tv01", known: known)
        #expect(row?.progress.value == 1)
    }
}
