import AVFoundation
import Foundation
import Testing
@testable import DenKit

/// Integration: a real `AVPlayer` plays a local ffmpeg fixture and advances time
/// (TESTING §8 — "AVPlayer reaches-time", automatable). Serialized; bounded by an
/// explicit timeout so a stall fails fast instead of hanging.
@Suite("AVPlayer integration", .serialized)
struct AVPlayerIntegrationTests {
    /// Await the first progress tick past `threshold`, or `false` after `timeout`.
    private func reachesTime(_ backend: AVPlayerBackend, past threshold: TimeInterval,
                             timeout: Duration) async -> Bool {
        let stream = backend.progress()
        backend.play()
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await tick in stream where tick.time > threshold { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    @Test("plays a local MP4 and advances time")
    func test_avplayer_reachesTimeMP4() async throws {
        let url = try Fixtures.url("media/sample.mp4")
        let backend = AVPlayerBackend()
        await backend.load(url: url, headers: nil, startAt: 0)
        let reached = await reachesTime(backend, past: 0.4, timeout: .seconds(5))
        let health = backend.telemetry()
        backend.stop()
        #expect(reached, "AVPlayer should advance past 0.4s on the MP4 fixture")
        #expect(health?.engine == "AVPlayer")
        #expect(health?.softwareDecode == nil, "AVFoundation does not expose its decode route")
        #expect(health?.underruns.map { $0 >= 0 } ?? true)
        #expect(health?.droppedFrames.map { $0 >= 0 } ?? true)
    }

    @Test("natural completion is observable exactly once")
    func test_avplayer_naturalCompletion() async throws {
        let backend = AVPlayerBackend()
        let url = try Fixtures.url("media/sample.mp4")
        // Start half a second before the end: playing the whole fixture in real time raced the
        // wall-clock deadline below whenever the machine was loaded (a parallel UI test run).
        let duration = try await AVURLAsset(url: url).load(.duration).seconds
        #expect(await backend.load(url: url, headers: nil, startAt: max(0, duration - 0.5)))
        backend.play()
        let ended = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    if backend.state == .ended { return true }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(6))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
        #expect(ended)
        #expect(backend.completionGeneration == 1)
        #expect(backend.state == .ended)
        #expect(backend.completionGeneration == 1, "polling ended state must not manufacture another completion")
        backend.stop()
        #expect(backend.state == .idle)
    }

    // NOTE: HLS playback needs an http(s) origin — AVPlayer does not reliably play an
    // HLS playlist from a `file://` URL headless. The offline HLS fixture is committed
    // for the sim/device track; here we assert the *routing* picks AVPlayer for HLS
    // (the reaches-time proof is the MP4 above). Real HLS playback = sim/device QA.
    @Test("HLS routes to AVPlayer")
    func test_hlsRoutesToAVPlayer() {
        #expect(PlayerRouter.engine(for: URL(string: "https://x/stream.m3u8")!) == .avPlayer)
    }

    @Test("header transport wraps URLs and rewrites absolute HLS children")
    func headerTransportURLs() throws {
        let original = try #require(URL(string: "https://media.example/show/master.m3u8?token=secret"))
        let wrapped = try #require(AVHeaderResourceLoader.wrapping(original))
        #expect(wrapped.scheme == "den-https")
        #expect(AVHeaderResourceLoader.unwrapping(wrapped) == original)
        let playlist = Data("#EXTM3U\nhttps://cdn.example/video.ts\n#EXT-X-KEY:METHOD=AES-128,URI=\"http://lan/key\"\n".utf8)
        let rewritten = String(decoding: AVHeaderResourceLoader.rewritePlaylist(playlist), as: UTF8.self)
        #expect(rewritten.contains("den-https://cdn.example/video.ts"))
        #expect(rewritten.contains("URI=\"den-http://lan/key\""))
    }

    @Test("seeking to a start position loads near that time")
    func test_avplayer_startAtSeek() async throws {
        let url = try Fixtures.url("media/sample.mp4")
        let backend = AVPlayerBackend()
        await backend.load(url: url, headers: nil, startAt: 1.5)
        let current = backend.player.currentTime().seconds
        #expect(current >= 1.0, "startAt should seek near 1.5s (got \(current))")
        backend.stop()
    }

    @Test("kind is avPlayer")
    func test_avplayer_kind() {
        #expect(AVPlayerBackend().kind == .avPlayer)
    }

    /// Regression: stop() finishes the progress stream, whose onTermination handler also locks
    /// the continuation mutex — finishing inside the lock re-entered it (os_unfair_lock recursive
    /// abort) during a takedown→fallback. stop() after progress() must not crash.
    @Test("stop() after progress() doesn't recurse the continuation lock")
    func test_stopAfterProgressNoRecursiveLock() {
        let backend = AVPlayerBackend()
        _ = backend.progress()   // installs the continuation + onTermination handler
        backend.stop()           // finish() runs onTermination → must not re-enter the Mutex
    }
}
