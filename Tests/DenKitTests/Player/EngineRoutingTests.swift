import Foundation
import Testing
@testable import DenKit

@Suite("Engine routing")
struct EngineRoutingTests {
    // The core table (V2-01): container [× codec] → engine.
    @Test("routes containers to the right engine", arguments: zip(
        [MediaContainer.hls, .mp4, .mov, .m4v, .mkv, .avi, .ts, .webm, .flv, .unknown],
        [EngineKind.avPlayer, .avPlayer, .avPlayer, .avPlayer, .universal, .universal, .universal, .universal, .universal, .universal]))
    func test_route_containers(container: MediaContainer, expected: EngineKind) {
        #expect(PlayerRouter.engine(container: container) == expected)
    }

    @Test("AV1 always routes to the universal engine (no A15 hardware decode), even in MP4")
    func test_route_av1ToUniversal() {
        #expect(PlayerRouter.engine(container: .mp4, codec: .av1) == .universal)
        #expect(PlayerRouter.engine(container: .hls, codec: .av1) == .universal)
    }

    @Test("HEVC in MP4 stays on AVPlayer (true HDR/DV path)")
    func test_route_hevcMP4() {
        #expect(PlayerRouter.engine(container: .mp4, codec: .hevc) == .avPlayer)
    }

    @Test("container detection from extension", arguments: zip(
        ["movie.mkv", "stream.m3u8", "film.mp4", "clip.MOV", "weird.xyz"],
        [MediaContainer.mkv, .hls, .mp4, .mov, .unknown]))
    func test_containerFromExtension(path: String, expected: MediaContainer) {
        #expect(MediaContainer.from(url: URL(string: "https://x/\(path)")!) == expected)
    }

    @Test("routes directly from a URL")
    func test_route_fromURL() {
        #expect(PlayerRouter.engine(for: URL(string: "https://x/a.mkv")!) == .universal)
        #expect(PlayerRouter.engine(for: URL(string: "https://x/a.m3u8")!) == .avPlayer)
    }
}

@Suite("PlayerBackend (fake)")
struct FakePlayerBackendTests {
    @Test("records lifecycle calls + transitions state")
    func test_fake_lifecycle() async {
        let player = FakePlayerBackend(kind: .avPlayer)
        await player.load(url: URL(string: "https://x/a.mp4")!, headers: nil, startAt: 30)
        #expect(player.loaded?.startAt == 30)
        #expect(player.state == .paused)
        player.play()
        #expect(player.state == .playing)
        player.pause()
        #expect(player.state == .paused)
        player.stop()
        #expect(player.state == .idle)
        #expect(player.calls == ["load", "play", "pause", "stop"])
    }

    @Test("synthesized progress ticks reach the stream with correct fraction")
    func test_fake_progressStream() async {
        let player = FakePlayerBackend()
        let stream = player.progress()
        player.emit(time: 50, duration: 100)
        player.emit(time: 95, duration: 100)
        player.finishProgress()

        var fractions: [Double] = []
        for await tick in stream { fractions.append(tick.fraction) }
        #expect(fractions == [0.5, 0.95])
    }

    @Test("track selection is recorded")
    func test_fake_trackSelection() {
        let player = FakePlayerBackend()
        let track = MediaTrack(id: 2, kind: .subtitle, label: "English", languageCode: "en")
        player.selectTrack(track)
        #expect(player.selectedTrackIDs == [2])
    }
}
