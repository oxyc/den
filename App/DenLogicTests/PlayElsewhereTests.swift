import DenKit
import Foundation
import Testing
@testable import Den

/// tvOS says nothing when the TV switches to another input, so a series left playing on the Apple TV
/// played on to an empty room while its viewer watched on the LG. The TV pauses when the same profile starts playing
/// on another device: it reads that device's position writes from the library it already syncs.
@MainActor
@Suite("Pausing for a play on another device")
struct PlayElsewhereTests {
    private let series = MediaIdentifier(213344, .tv)
    private let film = MediaIdentifier(550, .movie)
    private let profileKey = Data(repeating: 0x11, count: 32)

    @Test("the same profile starting an episode on another device pauses the TV, with a notice")
    func samePlayElsewherePauses() async throws {
        try await withRetiredSQLiteFixture({ try Rig(profileKey: profileKey) }) { rig in
        let player = try await rig.playingTV()
        let watch = RemotePlayPause(device: rig.tv.sync.deviceID, since: Date())
        try await Task.sleep(for: .milliseconds(5))

        let started = ContinuousClock.now
        // The LG starts the next episode and writes its position, as Den Web's player does a minute in.
        rig.lg.episodes.record(series: series, season: 1, episode: 3, fraction: 0.05, timeSeconds: 60)
        await rig.lg.sync.sync()
        // The TV's poll syncs, and the player's next tick reads what it found.
        await rig.tv.sync.sync()
        var tick = watch
        let found = tick.next(rig.tv.sync.remotePlays, now: Date())
        let play = try #require(found, "no play found on the LG")
        #expect(play.device == rig.lg.sync.deviceID)
        #expect(player.model.pauseForPlayElsewhere(on: "LG webOS TV"))
        let took = ContinuousClock.now - started
        print("play elsewhere: the LG's write to the TV pausing took \(took) in process")

        #expect(player.stub.calls.last == "pause")
        guard case .paused = player.model.state else { Issue.record("still \(player.model.state)"); return }
        #expect(player.model.toastMessage == "Paused — playing on LG webOS TV")
        }
    }

    @Test("a film started on another device pauses the TV too")
    func filmElsewherePauses() async throws {
        try await withRetiredSQLiteFixture({ try Rig(profileKey: profileKey) }) { rig in
        var watch = RemotePlayPause(device: rig.tv.sync.deviceID, since: Date())
        try await Task.sleep(for: .milliseconds(5))
        await rig.lg.library.updateProgress(film, to: 0.02, timeSeconds: 60)
        await rig.lg.sync.sync()
        await rig.tv.sync.sync()
        #expect(watch.next(rig.tv.sync.remotePlays, now: Date())?.device == rig.lg.sync.deviceID)
        }
    }

    @Test("another profile playing elsewhere leaves the TV playing")
    func otherProfileDoesNotPause() async throws {
        try await withRetiredSQLiteFixture({ try Rig(profileKey: profileKey) }) { rig in
        // A Kid on the LG: the same den-edge, the Kid's own library.
        let kid = try rig.device(key: Data(repeating: 0x22, count: 32), name: "kid")
        var watch = RemotePlayPause(device: rig.tv.sync.deviceID, since: Date())
        try await Task.sleep(for: .milliseconds(5))
        kid.episodes.record(series: series, season: 1, episode: 3, fraction: 0.05, timeSeconds: 60)
        await kid.sync.sync()
        await rig.tv.sync.sync()
        #expect(rig.tv.sync.remotePlays.plays.isEmpty)
        #expect(watch.next(rig.tv.sync.remotePlays, now: Date()) == nil)
        }
    }

    @Test("this device's own writes, read back, never pause it")
    func ownWritesDoNotPause() async throws {
        try await withRetiredSQLiteFixture({ try Rig(profileKey: profileKey) }) { rig in
        var watch = RemotePlayPause(device: rig.tv.sync.deviceID, since: Date())
        try await Task.sleep(for: .milliseconds(5))
        rig.tv.episodes.record(series: series, season: 1, episode: 2, fraction: 0.4, timeSeconds: 900)
        await rig.tv.sync.sync()
        // The same installation reading the library from nothing: every row it gets back is its own.
        let again = try rig.device(key: profileKey, name: "tv-again", defaults: rig.tv.defaults)
        await again.sync.sync()
        #expect(again.episodes.fraction(series: series, season: 1, episode: 2) > 0, "the row was read back")
        #expect(again.sync.remotePlays.plays.isEmpty)
        #expect(watch.next(again.sync.remotePlays, now: Date()) == nil)
        }
    }

    @Test("a play that began before the TV's, or a position left long ago, doesn't pause it")
    func olderPlaysDoNotPause() async throws {
        try await withRetiredSQLiteFixture({ try Rig(profileKey: profileKey) }) { rig in
        // Yesterday's position on the LG, and a play there that was already going when the TV started.
        rig.lg.episodes.record(series: MediaIdentifier(1399, .tv), season: 2, episode: 4, fraction: 0.5,
                               timeSeconds: 1500, at: Date(timeIntervalSinceNow: -86_400))
        rig.lg.episodes.record(series: series, season: 1, episode: 3, fraction: 0.05, timeSeconds: 60)
        await rig.lg.sync.sync()
        await rig.tv.sync.sync()
        try await Task.sleep(for: .milliseconds(5))
        var watch = RemotePlayPause(device: rig.tv.sync.deviceID, since: Date())
        #expect(watch.next(rig.tv.sync.remotePlays, now: Date()) == nil)
        // That play goes on writing while the TV plays: still the play from before.
        try await Task.sleep(for: .milliseconds(5))
        rig.lg.episodes.record(series: series, season: 1, episode: 3, fraction: 0.1, timeSeconds: 120)
        await rig.lg.sync.sync()
        await rig.tv.sync.sync()
        #expect(rig.tv.sync.remotePlays.plays[rig.lg.sync.deviceID] != nil, "the LG's writes were read")
        #expect(watch.next(rig.tv.sync.remotePlays, now: Date()) == nil)
        }
    }

    @Test("resumed on the TV, it keeps playing while that play goes on")
    func resumeDoesNotRepause() async throws {
        try await withRetiredSQLiteFixture({ try Rig(profileKey: profileKey) }) { rig in
        let player = try await rig.playingTV()
        var watch = RemotePlayPause(device: rig.tv.sync.deviceID, since: Date())
        try await Task.sleep(for: .milliseconds(5))
        rig.lg.episodes.record(series: series, season: 1, episode: 3, fraction: 0.05, timeSeconds: 60)
        await rig.lg.sync.sync()
        await rig.tv.sync.sync()
        let found = watch.next(rig.tv.sync.remotePlays, now: Date())
        let play = try #require(found)
        #expect(player.model.pauseForPlayElsewhere(on: "LG"))
        // The engine reports what it was told, as AetherEngine does; the model's state poll reads it.
        player.stub.reportedState = .paused

        player.model.togglePlayPause()
        player.stub.reportedState = .playing
        try await Task.sleep(for: .milliseconds(5))
        rig.lg.episodes.record(series: series, season: 1, episode: 3, fraction: 0.1, timeSeconds: 120)
        await rig.lg.sync.sync()
        await rig.tv.sync.sync()
        #expect(rig.tv.sync.remotePlays.plays[play.device]?.last ?? .distantPast > play.last, "the LG wrote again")
        #expect(watch.next(rig.tv.sync.remotePlays, now: Date()) == nil)
        guard case .playing = player.model.state else { Issue.record("paused again: \(player.model.state)"); return }
        }
    }

    @Test("writes a gap apart are two plays; writes closer than that are one")
    func playsAreSplitByGaps() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var plays = RemotePlays()
        plays.saw([.init(device: "lg", at: start + 60), .init(device: "lg", at: start)])
        #expect(plays.plays["lg"] == RemotePlays.Play(device: "lg", began: start, last: start + 60,
                                                       moving: false))
        plays.saw([.init(device: "lg", at: start + 30)])
        #expect(plays.plays["lg"]?.last == start + 60, "an older write says nothing new")
        plays.saw([.init(device: "lg", at: start + 60 + RemotePlays.gap + 1)])
        #expect(plays.plays["lg"]?.began == start + 60 + RemotePlays.gap + 1)
    }

    /// The TV playing an episode, on a backend that records what it was told.
    private struct Playing {
        let model: PlayerModel
        let stub: StubBackend
    }

    /// One device of a library: its own store, episode progress, log state and device id, on a shared den-edge.
    @MainActor
    private struct Device {
        let defaults: UserDefaults
        let ownsDefaults: Bool
        let name: String
        let statePath: String
        let library: LibraryModel
        let episodes: EpisodeProgressStore
        let sync: LibraryLogSync

        init(edge: LogEdge, key: Data, root: URL, name: String, defaults shared: UserDefaults? = nil) throws {
            self.name = "play-elsewhere-\(name)-\(UUID())"
            ownsDefaults = shared == nil
            defaults = try shared ?? #require(UserDefaults(suiteName: self.name))
            statePath = root.appendingPathComponent("\(name).sqlite").path
            library = LibraryModel(store: InMemoryLibraryStore())
            episodes = EpisodeProgressStore(defaults: try #require(UserDefaults(suiteName: self.name + "-episodes")))
            sync = LibraryLogSync(library: library, episodes: episodes, http: edge, statePath: statePath,
                                  defaults: defaults, fixedLibraryKey: key, persistenceNamespace: name)
        }

    }

    @MainActor
    private final class DeviceRegistry {
        struct DefaultsDomain {
            let defaults: UserDefaults
            let ownsDefaults: Bool
            let name: String
        }

        let owners = SQLiteFixtureOwners()
        private(set) var defaultsDomains: [DefaultsDomain] = []

        func observe(_ device: Device) {
            let sync = device.sync
            owners.observe(sync) { [sync] in await sync.retireTestFixtureWork() }
            defaultsDomains.append(.init(defaults: device.defaults,
                                         ownsDefaults: device.ownsDefaults,
                                         name: device.name))
        }
    }

    /// The Apple TV and the LG, two devices of one profile's library.
    @MainActor
    private struct Rig: SQLiteBackedTestFixture {
        let edge = LogEdge()
        let root: URL
        let tv: Device
        let lg: Device
        let devices: DeviceRegistry

        init(profileKey: Data) throws {
            let devices = DeviceRegistry()
            self.devices = devices
            root = FileManager.default.temporaryDirectory.appendingPathComponent("play-elsewhere-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            tv = try Device(edge: edge, key: profileKey, root: root, name: "tv")
            lg = try Device(edge: edge, key: profileKey, root: root, name: "lg")
            devices.observe(tv)
            devices.observe(lg)
        }

        func device(key: Data, name: String, defaults: UserDefaults? = nil) throws -> Device {
            let device = try Device(edge: edge, key: key, root: root, name: name, defaults: defaults)
            devices.observe(device)
            return device
        }

        func playingTV() async throws -> Playing {
            let stub = StubBackend(kind: .universal)
            let model = PlayerModel(candidates: [URL(string: "https://x/s01e02.mkv")!], makeBackend: { _ in stub })
            await model.start()
            // The engine reports it is playing, as the player's state poll reads it.
            stub.reportedState = .playing
            model.progress = PlaybackProgress(time: 30, duration: 2600)
            await model.refreshState(generation: model.generation)
            guard case .playing = model.state else { throw PlayError.notPlaying("\(model.state)") }
            return Playing(model: model, stub: stub)
        }

        var sqliteFixtureOwners: [AnyObject] { devices.owners.observed }

        var retireSQLiteFixture: () async -> Void {
            { [owners = devices.owners] in await owners.retire() }
        }

        var removeSQLiteFixture: () throws -> Void {
            let root = root
            let defaultsDomains = devices.defaultsDomains
            return {
                for domain in defaultsDomains {
                    if domain.ownsDefaults {
                        domain.defaults.removePersistentDomain(forName: domain.name)
                    }
                    UserDefaults.standard.removePersistentDomain(forName: domain.name + "-episodes")
                }
                try removeSQLiteFixtureRoot(root)
            }
        }
    }

    private enum PlayError: Error { case notPlaying(String) }
}
