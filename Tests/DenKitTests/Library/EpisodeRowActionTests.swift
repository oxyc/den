import Foundation
import Testing
@testable import DenKit

/// The first Swift-side exercise of den-core's `episode_mark`: Swift to JSON, across the FFI, into the policy
/// and back. The policy's own conformance cases already hold it to the rule; these hold the wrapper's encoding
/// and decoding to agreeing with it, which is the half that cannot be tested in Rust.
@Suite("Episode row actions come from the shared policy")
struct EpisodeRowActionTests {
    private func row(value: Double, at: WireStamp, seconds: Double? = nil) -> EpisodeRow {
        EpisodeRow(schema: 2, title: WireTitle(type: .tv, id: 1399), season: 1, episode: 2,
                   progress: WireProgress(value: value, at: at, viewing: 0, seconds: seconds))
    }

    @Test("a watched bit with no time adds nothing to a mark that already says watched")
    func test_timelessBitKeepsAWatchedMark() throws {
        let held = (fraction: 1.0, at: Date(timeIntervalSince1970: 1_700_000))
        #expect(try row(value: 1, at: .zero).action(held: held) == .keep)
    }

    /// The bit still has to be recorded, or a series watched only through a tracker would be unknown here.
    @Test("a watched bit with no time is a flag when nothing is held")
    func test_timelessBitIsAFlag() throws {
        #expect(try row(value: 1, at: .zero).action(held: nil) == .flag)
    }

    @Test("value zero is an un-watch and clears what is held")
    func test_zeroClears() throws {
        let at = WireStamp(t: 1_700_000_000_000, c: 0, d: "tv01")
        let held = (fraction: 1.0, at: Date(timeIntervalSince1970: 1))
        #expect(try row(value: 0, at: at).action(held: held) == .clear)
    }

    @Test("a newer stamp replaces what is held, carrying its seconds")
    func test_newerStampReplaces() throws {
        let action = try row(value: 0.5, at: WireStamp(t: 2000, c: 0, d: "tv01"), seconds: 3000)
            .action(held: (fraction: 0.2, at: TitleRow.date(1000)))
        #expect(action == .replace(fraction: 0.5, at: TitleRow.date(2000), seconds: 3000))
    }

    @Test("an older stamp does not displace a newer mark")
    func test_olderStampKeeps() throws {
        let action = try row(value: 0.5, at: WireStamp(t: 1000, c: 0, d: "tv01"))
            .action(held: (fraction: 0.9, at: TitleRow.date(2000)))
        #expect(action == .keep)
    }
}
