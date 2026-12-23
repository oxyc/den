import Testing
@testable import DenKit

@Suite("Stream display tags")
struct StreamDisplayTagsTests {
    private func meta(_ resolution: Resolution = .unknown, hdr: Bool = false, dv: Bool = false,
                      format: String? = nil) -> StreamMetadata {
        var metadata = StreamMetadata()
        metadata.resolution = resolution
        metadata.isHDR = hdr
        metadata.isDolbyVision = dv
        metadata.hdrFormat = format
        return metadata
    }

    @Test("resolution names")
    func resolutions() {
        #expect(meta(.uhd4k).displayTags == ["4K"])
        #expect(meta(.fullHD1080).displayTags == ["1080p"])
        #expect(meta(.hd720).displayTags == ["720p"])
        #expect(meta(.sd).displayTags == ["SD"])
        #expect(meta().displayTags.isEmpty)
        #expect(meta().resolutionTag == nil)
    }

    @Test("DV and the HDR10 family both show, the precise format winning over generic HDR")
    func hdr() {
        #expect(meta(.uhd4k, hdr: true).displayTags == ["4K", "HDR"])
        #expect(meta(.uhd4k, hdr: true, format: "HDR10+").displayTags == ["4K", "HDR10+"])
        #expect(meta(.uhd4k, dv: true).displayTags == ["4K", "DV"])
        #expect(meta(.uhd4k, hdr: true, dv: true, format: "HDR10").displayTags == ["4K", "DV", "HDR10"])
        #expect(meta(.uhd4k, hdr: true, dv: true).displayTags == ["4K", "DV"])
        #expect(meta(.uhd4k, hdr: true, format: "").displayTags == ["4K", "HDR"])
    }
}
