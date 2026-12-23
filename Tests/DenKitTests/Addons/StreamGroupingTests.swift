import Testing
import Foundation
@testable import DenKit

@Suite("Stream grouping (VX-06)")
struct StreamGroupingTests {
    private func stream(_ id: String, _ res: Resolution) -> RankedStream {
        var meta = StreamMetadata(); meta.resolution = res
        let s = AddonStream(id: id, url: URL(string: "https://x/\(id)")!, title: id, behaviorHints: .none)
        return RankedStream(stream: s, metadata: meta)
    }

    @Test("groups by tier, highest first, rank order preserved within a tier (AC1)")
    func test_tierThenFlavor() {
        // Deliberately interleaved + out of tier order to prove ordering is by tier, not input position.
        let streams = [stream("a", .fullHD1080), stream("b", .uhd4k), stream("c", .fullHD1080),
                       stream("d", .hd720), stream("e", .uhd4k)]
        let groups = StreamGrouping.byTier(streams) { $0.metadata.resolution }

        #expect(groups.map(\.id) == [.uhd4k, .fullHD1080, .hd720])   // highest first, no empty SD/Other
        #expect(groups[0].items.map(\.id) == ["b", "e"])   // 4K in original rank order
        #expect(groups[1].items.map(\.id) == ["a", "c"])   // 1080p in original rank order
        #expect(StreamGrouping.tierLabel(.uhd4k) == "4K")
        #expect(StreamGrouping.tierLabel(.unknown) == "Other")
    }

    @Test("empty tiers hidden; unknown resolution collects under Other, last (AC3)")
    func test_emptyAndOther() {
        let streams = [stream("x", .unknown), stream("y", .uhd4k), stream("z", .unknown)]
        let groups = StreamGrouping.byTier(streams) { $0.metadata.resolution }

        #expect(groups.map(\.tier) == [.uhd4k, .unknown])   // no 1080p/720p/SD tiers, Other last
        #expect(groups.last?.items.map(\.id) == ["x", "z"])
    }

    @Test("all-one-tier stays a single group; empty input yields no groups")
    func test_edgeCases() {
        let oneTier = [stream("a", .hd720), stream("b", .hd720)]
        let groups = StreamGrouping.byTier(oneTier) { $0.metadata.resolution }
        #expect(groups.count == 1)
        #expect(groups[0].tier == .hd720)
        #expect(StreamGrouping.byTier([RankedStream]()) { $0.metadata.resolution }.isEmpty)
    }
}
