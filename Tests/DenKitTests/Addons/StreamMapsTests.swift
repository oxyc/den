import Foundation
import Testing
@testable import DenKit

/// The per-URL maps a `[RankedStream]` projects into `PlayRoute`. They are the only route by which
/// the player learns anything about the stream it is playing, so a field dropped here is a field the
/// player silently does without.
@Suite("Ranked stream maps")
struct StreamMapsTests {
    private func stream(
        id: String = "s1",
        url: String = "https://cdn.example/play/opaque-token",
        title: String = "4K • REMUX • Atmos • 55 GB",
        filename: String? = nil,
        proxyHeaders: [String: String]? = nil
    ) -> AddonStream {
        AddonStream(
            id: id, url: URL(string: url)!, title: title,
            behaviorHints: BehaviorHints(
                bingeGroup: nil, notWebReady: false, proxyHeaders: proxyHeaders,
                countryAllowlist: nil, videoHash: nil, videoSize: nil, filename: filename),
            serverMetadata: nil)
    }

    private func ranked(_ stream: AddonStream, _ metadata: StreamMetadata = StreamMetadata()) -> RankedStream {
        RankedStream(stream: stream, metadata: metadata)
    }

    @Test("the release name reaches the player through the metadata map")
    func test_metadataMap_carriesFilename() {
        let name = "Movie.2024.2160p.UHD.BluRay.REMUX.HDR.HEVC-GRP.mkv"
        let map = [ranked(stream(filename: name))].streamMetadataMap
        #expect(map[URL(string: "https://cdn.example/play/opaque-token")!]?.filename == name)
    }

    @Test("a stream with no filename leaves it nil rather than borrowing the display title")
    func test_metadataMap_noFilename() {
        let map = [ranked(stream())].streamMetadataMap
        // The title is a composed picker label; passing it off as a release name is what the
        // subtitle provider used to be given.
        #expect(map[URL(string: "https://cdn.example/play/opaque-token")!]?.filename == nil)
    }

    @Test("an addon-supplied metadata filename is not overwritten by the hint")
    func test_metadataMap_prefersExistingMetadata() {
        var metadata = StreamMetadata()
        metadata.filename = "from-attributes.mkv"
        let map = [ranked(stream(filename: "from-hints.mkv"), metadata)].streamMetadataMap
        #expect(map[URL(string: "https://cdn.example/play/opaque-token")!]?.filename == "from-attributes.mkv")
    }

    @Test("duplicate URLs keep the first entry across every map")
    func test_maps_firstWinsOnDuplicateURL() {
        let first = ranked(stream(id: "a", title: "first", filename: "first.mkv",
                                  proxyHeaders: ["X": "1"]))
        let second = ranked(stream(id: "b", title: "second", filename: "second.mkv",
                                   proxyHeaders: ["X": "2"]))
        let url = URL(string: "https://cdn.example/play/opaque-token")!
        #expect([first, second].streamMetadataMap[url]?.filename == "first.mkv")
        #expect([first, second].streamLabelMap[url] == "first")
        #expect([first, second].proxyHeaderMap[url]?["X"] == "1")
    }

    @Test("streams without proxy headers are absent from the header map, not present-and-empty")
    func test_proxyHeaderMap_omitsAbsent() {
        #expect([ranked(stream())].proxyHeaderMap.isEmpty)
    }
}
