import AVFoundation
import CryptoKit
import DenKit
import Foundation
import Testing
@testable import Den

/// A paused episode, torn down by the background, comes back where it was.
@MainActor
@Suite("Resume after a pause and a teardown")
struct PlayerResumeTests {
    private let series = MediaIdentifier(245640, .tv)
    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 3, count: 32)))

    final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_790_000_000) }

    @Test("a paused player's periodic save is not a library change")
    func test_pausedPeriodicSave_isNoOp() {
        let clock = Clock()
        let store = EpisodeProgressStore(
            defaults: UserDefaults(suiteName: "paused-\(UUID())")!, now: { clock.now })
        var changes = 0
        store.onChange = { changes += 1 }

        store.record(series: series, season: 1, episode: 5, fraction: 0.4, timeSeconds: 720)
        let firstStamp = store.marks[store.key(series, 1, 5)]?.updatedAt
        clock.now += 60
        for _ in 0..<20 {
            store.record(series: series, season: 1, episode: 5, fraction: 0.4, timeSeconds: 720,
                         syncsSoon: false)
        }

        #expect(changes == 1)
        #expect(store.marks[store.key(series, 1, 5)]?.updatedAt == firstStamp,
                "elapsed wall time while paused is not new viewing activity")
    }

    @Test("an explicit paused save restamps unchanged episode progress for remote Resume")
    func test_explicitPauseRefreshesRemoteResumeLease() {
        let clock = Clock()
        let store = EpisodeProgressStore(
            defaults: UserDefaults(suiteName: "paused-explicit-\(UUID())")!, now: { clock.now })
        var changes = 0
        store.onChange = { changes += 1 }
        store.record(series: series, season: 1, episode: 5, fraction: 0.4, timeSeconds: 720,
                     syncsSoon: false)
        let firstStamp = store.marks[store.key(series, 1, 5)]?.updatedAt

        clock.now += 60
        store.record(series: series, season: 1, episode: 5, fraction: 0.4, timeSeconds: 720)

        #expect(changes == 1)
        #expect(store.marks[store.key(series, 1, 5)]?.updatedAt == clock.now)
        #expect(store.marks[store.key(series, 1, 5)]?.updatedAt != firstStamp)
    }

    /// The save while playing came every 3 s. The first still comes on the first tick the position
    /// counts, so a crash just after the start resumes that episode.
    @Test("while playing, the position is saved on the first tick it counts, then every 30 s")
    func test_periodicSaveCadence() {
        var periodic = PlaybackProgressPersistencePolicy.Cadence()
        let start = ContinuousClock.now
        var saves: [Int] = []
        for tick in 1...40 {
            let now = start.advanced(by: PlaybackProgressPersistencePolicy.pollInterval * tick)
            // Before 9 s the position isn't worth keeping (`persistableFraction`), so `persistProgress` saves nothing.
            if periodic.due(at: now), tick * 3 >= 9 {
                periodic.saved(at: now)
                saves.append(tick * 3)
            }
        }
        #expect(saves == [9, 39, 69, 99])
    }

    @Test("a periodic save keeps the position without scheduling a sync; leaving the player still schedules one")
    func test_periodicSave_schedulesNoSync() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "periodic-\(UUID())")!)
        var changes = 0
        store.onChange = { changes += 1 }
        store.record(series: series, season: 1, episode: 5, fraction: 0.4, timeSeconds: 720, syncsSoon: false)
        #expect(changes == 0)
        #expect(store.resumeSeconds(series: series, season: 1, episode: 5) == 720)
        store.record(series: series, season: 1, episode: 5, fraction: 0.45, timeSeconds: 810)
        #expect(changes == 1)
    }

    @Test("an episode played to 1645 s, paused and torn down resumes at 1645 s on a v4 library, not an older save")
    func test_pausedThenTornDown_resumesAtLastPosition() async throws {
        let clock = Clock()
        let defaults = try #require(UserDefaults(suiteName: "resume-\(UUID())"))
        let store = EpisodeProgressStore(defaults: defaults, now: { clock.now })
        let edge = V4Edge()
        let client = LibraryLogClient(http: edge, baseURL: try #require(URL(string: "https://edge.example")), keys: keys)
        let log = try LibraryLog(store: InMemoryLibraryStore(), episodes: EpisodeProgressLogBridge(store: store),
                                 client: client, keys: keys, device: "abcdef0123456789", statePath: ":memory:")

        // An earlier session saved 1069 s, and it reached the library.
        store.record(series: series, season: 1, episode: 5, fraction: 1069.0 / 1799, timeSeconds: 1069)
        await log.sync()

        // This session plays on to 1645 s on a source that never reported its length, then pauses.
        let stub = StubBackend(kind: .universal)
        let model = PlayerModel(candidates: [try #require(URL(string: "https://x/e5.mkv"))], startAt: 1069,
                                makeBackend: { _ in stub })
        model.expectedRuntime = 1800
        model.sourceEverPlayed = true
        model.progress = PlaybackProgress(time: 1645, duration: 0)
        clock.now += 600
        let fraction = try #require(PlayerView.persistableFraction(model, content: .episode),
                                    "a position with no reported length is still saved")
        store.record(series: series, season: 1, episode: 5, fraction: fraction, timeSeconds: model.progress.time)

        // The background tears the player down; the library syncs meanwhile.
        model.stop()
        await log.sync()
        await log.sync()

        #expect(store.resumeSeconds(series: series, season: 1, episode: 5) == 1645)
    }

    @Test("the engine's length falls back to the native item's when the engine never took one")
    func test_durationFallsBackToTheItem() {
        #expect(DenAetherDuration.resolved(engine: 0, item: CMTime(seconds: 1799.334, preferredTimescale: 1000)) == 1799.334)
        #expect(DenAetherDuration.resolved(engine: 1952, item: CMTime(seconds: 1799, preferredTimescale: 1)) == 1952)
        #expect(DenAetherDuration.resolved(engine: 0, item: .indefinite) == 0)
        #expect(DenAetherDuration.resolved(engine: 0, item: nil) == 0)
    }

    @Test("back from the background the paused player is reopened, still paused; a brief inactive reopens nothing")
    func test_returnFromBackground_reopensPaused() async throws {
        let stub = StubBackend(kind: .universal)
        let model = PlayerModel(candidates: [try #require(URL(string: "https://x/e5.mkv"))], makeBackend: { _ in stub })
        await model.start()
        stub.reportedState = .paused

        model.pauseForBackground(background: false)
        await model.returnedToForeground()
        #expect(!stub.calls.contains("reopen"), "nothing was released for an overlay")

        model.pauseForBackground(background: true)
        await model.returnedToForeground()
        #expect(stub.calls.filter { $0 == "reopen" }.count == 1)
        #expect(model.state == .paused)
        #expect(!stub.calls.dropFirst(stub.calls.firstIndex(of: "reopen") ?? 0).contains("play"),
                "coming back is not a request to play")
    }
}
