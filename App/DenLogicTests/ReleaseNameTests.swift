import Testing
@testable import Den

/// The release-file summary shown on a source row: quality, source, codec and the release group.
@Suite("Release name summary")
struct ReleaseNameTests {
    @Test("a name ending on a dotted codec after WEB-DL has no group")
    func dottedTailIsNotAGroup() {
        #expect(ReleaseName.summary("Show.S01E02.1080p.WEB-DL.H.264.mp4") == "1080p · WEB-DL · H.264")
    }

    @Test("a scene group after the final hyphen is kept")
    func sceneGroupIsKept() {
        #expect(ReleaseName.summary("Show.S01E02.1080p.WEB-DL.H.264-NTb.mkv") == "1080p · WEB-DL · H.264 · NTb")
    }
}
