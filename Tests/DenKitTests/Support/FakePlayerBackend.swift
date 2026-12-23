import Foundation
import Synchronization
@testable import DenKit

/// Fake `PlayerBackend` (state + spy) for player-driven logic tests (TESTING §1):
/// records calls, lets the test synthesize progress ticks, exposes a settable state.
final class FakePlayerBackend: PlayerBackend, @unchecked Sendable {
    let kind: EngineKind

    private let stateBox = Mutex<PlaybackState>(.idle)
    private let callsBox = Mutex<[String]>([])
    private let loadBox = Mutex<(url: URL, startAt: TimeInterval)?>(nil)
    private let continuationBox = Mutex<AsyncStream<PlaybackProgress>.Continuation?>(nil)

    var audioTracks: [MediaTrack] = []
    var subtitleTracks: [MediaTrack] = []
    /// Drives `load`'s return value so tests can simulate un-openable media (A4).
    private let loadResultBox = Mutex<Bool>(true)
    func setLoadResult(_ ok: Bool) { loadResultBox.withLock { $0 = ok } }

    init(kind: EngineKind = .avPlayer) { self.kind = kind }

    var state: PlaybackState { stateBox.withLock { $0 } }
    var calls: [String] { callsBox.withLock { $0 } }
    var loaded: (url: URL, startAt: TimeInterval)? { loadBox.withLock { $0 } }
    var selectedTrackIDs: [Int] { _selectedTracks.withLock { $0 } }
    private let _selectedTracks = Mutex<[Int]>([])

    private func record(_ call: String) { callsBox.withLock { $0.append(call) } }
    private func setState(_ newState: PlaybackState) { stateBox.withLock { $0 = newState } }

    func progress() -> AsyncStream<PlaybackProgress> {
        AsyncStream { continuation in
            continuationBox.withLock { $0 = continuation }
        }
    }

    /// Test hook: push a progress tick to the stream.
    func emit(time: TimeInterval, duration: TimeInterval) {
        continuationBox.withLock { _ = $0?.yield(PlaybackProgress(time: time, duration: duration)) }
    }

    func finishProgress() {
        continuationBox.withLock { $0?.finish() }
    }

    @discardableResult
    func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool {
        record("load")
        loadBox.withLock { $0 = (url, startAt) }
        setState(.paused)
        return loadResultBox.withLock { $0 }
    }
    func play() { record("play"); setState(.playing) }
    func pause() { record("pause"); setState(.paused) }
    func stop() { record("stop"); setState(.idle) }
    func seek(to time: TimeInterval) async { record("seek:\(Int(time))") }
    func selectTrack(_ track: MediaTrack) {
        record("selectTrack:\(track.id)")
        _selectedTracks.withLock { $0.append(track.id) }
    }
}
