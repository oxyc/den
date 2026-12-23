import DenKit
import Foundation
import Testing
@testable import Den

/// M4-03 — proves playback drives tracker scrobbles (start/pause/stop). The player never called
/// scrobble before; here a recording double captures what the player emits.
@MainActor
@Suite("PlayerModel scrobble (M4-03)")
struct PlayerScrobbleTests {
    final class RecordingScrobbler: Scrobbling, @unchecked Sendable {
        nonisolated(unsafe) private(set) var actions: [ScrobbleAction] = []
        func scrobble(_ action: ScrobbleAction, progress: Double) async { actions.append(action) }
    }

    final class ControllableBackend: PlayerBackend, @unchecked Sendable {
        var kind: EngineKind { .avPlayer }
        nonisolated(unsafe) var state: PlaybackState = .idle
        func progress() -> AsyncStream<PlaybackProgress> { AsyncStream { _ in } }
        func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool { true }
        func play() { state = .playing }
        func pause() { state = .paused }
        func stop() { state = .idle }
        func seek(to time: TimeInterval) async {}
        var audioTracks: [MediaTrack] { [] }
        var subtitleTracks: [MediaTrack] { [] }
        func selectTrack(_ track: MediaTrack) {}
    }

    @Test("play → pause → resume → stop emits start/pause/start/stop (AC2)")
    func test_player_scrobbles() async {
        let scrobbler = RecordingScrobbler()
        let backend = ControllableBackend()
        let model = PlayerModel(candidates: [URL(string: "https://x/a.mp4")!],
                                scrobbler: scrobbler, makeBackend: { _ in backend })
        await model.start()         // load → play → .start
        model.togglePlayPause()     // playing → pause → .pause
        model.togglePlayPause()     // paused → play → .start
        model.stop()                // → .stop
        // emitScrobble fires async Tasks on the main actor — let them drain.
        for _ in 0..<500 where scrobbler.actions.count < 4 { await Task.yield() }
        #expect(scrobbler.actions == [.start, .pause, .start, .stop])
    }
}
