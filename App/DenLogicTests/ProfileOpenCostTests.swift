import DenKit
import Foundation
import Testing
@testable import Den

/// What opening a persistent profile costs the main thread, at the size of a watched-a-lot household: 200 series
/// of 20 episodes, every one marked watched and its tracker event still in the journal.
///
/// Timings are printed (`BENCH`), not asserted. What is asserted is the guarantee the off-main open keeps: a read
/// made the moment the profile opens answers from the saved state, never from an empty placeholder.
@MainActor
@Suite("Persistent profile open — main-thread cost", .serialized)
struct ProfileOpenCostTests {
    private static var bench: Bool { ProcessInfo.processInfo.environment["DEN_BENCH"] == "1" }
    private static var seriesCount: Int { bench ? 200 : 50 }
    private static let episodesPerSeries = 20
    private static var iterations: Int { bench ? 3 : 1 }
    private let kidID = "11112222333344445555666677778888"

    @Test("opening a profile leaves the episode read off the main thread")
    // swiftlint:disable:next function_body_length
    func openCost() async throws {
        let name = "profile-open-cost-\(UUID())"
        try await withRetiredSQLiteFixture({
            try SQLiteTestRoot(prefix: name) {
                UserDefaults.standard.removePersistentDomain(forName: name)
                UserDefaults.standard.removePersistentDomain(forName: "\(name).\(kidID)")
            }
        }) { fixture in
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = fixture.root
        let identity: LibraryDeviceIdentityProvider = { LibraryDeviceIdentity.resolution(in: defaults) }
        let storage = try PersistentProfileStorage(
            root: root, defaultsPrefix: name, syncDefaults: defaults, deviceIdentity: identity,
            syncFactory: { entry, library, episodes, statePath, _, syncDefaults, _ in
                LibraryLogSync(library: library, episodes: episodes, http: LogEdge(), statePath: statePath,
                               defaults: syncDefaults, deviceIdentity: identity,
                               fixedLibraryKey: entry.library.key, persistenceNamespace: entry.id.rawValue)
            })
        let entry = try kidEntry()

        let seeded = try storage.open(entry, ownerPolicy: nil)
        fixture.observe(seeded)
        await seeded.episodeProgress.ready()
        let coords = (1...Self.episodesPerSeries).map { (season: 1, episode: $0) }
        for series in 1...Self.seriesCount {
            #expect(seeded.episodeProgress.markEpisodes(series: MediaIdentifier(series, .tv), coords: coords,
                                                        watched: true))
        }
        seeded.deactivateRuntime()
        let expected = Set(seeded.episodeProgress.marks.keys)

        // Before: the episode store opened, read and replayed on the main thread, as the profile open did.
        let profileDefaults = try #require(UserDefaults(suiteName: "\(name).\(kidID)"))
        let tablePath = storage.path(for: entry.id).appendingPathComponent("episodes.sqlite").path
        var before: [Duration] = []
        var after: [Duration] = []
        for _ in 0..<Self.iterations {
            var start = ContinuousClock.now
            let synchronous = EpisodeProgressStore(path: tablePath, defaults: profileDefaults, deviceIdentity: identity)
            fixture.observe(synchronous)
            before.append(start.duration(to: .now))
            #expect(Set(synchronous.marks.keys) == expected)

            // After: the whole profile open, library and sync included, with the episode read handed off.
            start = .now
            let opened = try storage.open(entry, ownerPolicy: nil)
            fixture.observe(opened)
            after.append(start.duration(to: .now))
            // Read at once, without awaiting `ready()`: the answer is the saved state, not the empty placeholder.
            #expect(opened.episodeProgress.isWatched(series: MediaIdentifier(Self.seriesCount, .tv), season: 1,
                                                     episode: Self.episodesPerSeries))
            #expect(Set(opened.episodeProgress.marks.keys) == expected)
            opened.deactivateRuntime()
        }
        #expect(expected.count == Self.seriesCount * Self.episodesPerSeries,
                "the fixture must hold every seeded watched episode")

        print("BENCH profile open (\(expected.count) watched episodes, journal included), main thread, best of \(Self.iterations): "
              + "synchronous episode open \(Self.ms(before.min())) ms; whole profile open now "
              + "\(Self.ms(after.min())) ms")
        }
    }

    private func kidEntry() throws -> ProfileDirectory.Entry {
        let owner = "00112233445566778899aabbccddeeff"
        func entry(_ id: String, role: String, key: String, clock: Int) -> String {
            """
            {"id":"\(id)","role":"\(role)",
             "display":{"value":{"name":"\(role)"},"at":[\(clock),0,"a1b2c3d4e5f60718"]},
             "library":{"value":{"keyVersion":1,"key":"\(key)"},"at":[\(clock),1,"a1b2c3d4e5f60718"]},
             "policy":{"value":{"maximumAge":null,"unknownRatings":"allow"},"at":[\(clock),2,"a1b2c3d4e5f60718"]},
             "deleted":{"value":false,"at":[\(clock),3,"a1b2c3d4e5f60718"]}}
            """
        }
        let json = """
        {"format":4,"kind":"profiles","schema":1,"owner":"\(owner)",
         "migration":{"version":1,"attempt":"0123456789abcdef0123456789abcdef",
          "source":{"generation":7,"head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          "backup":{"id":"backup-7","digest":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
          "ownerProfile":"\(owner)",
          "ownerHead":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},
         "profiles":{
          "\(owner)":\(entry(owner, role: "owner", key: "ERERERERERERERERERERERERERERERERERERERERERE=", clock: 1)),
          "\(kidID)":\(entry(kidID, role: "kid", key: "IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI=", clock: 10))}}
        """
        let directory = try ProfileDirectory.read(JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))
        return try #require(directory.liveEntry(id: ProfileDirectory.ProfileID(rawValue: kidID)))
    }

    private static func ms(_ duration: Duration?) -> String {
        let (seconds, attoseconds) = (duration ?? .zero).components
        return String(format: "%.1f", Double(seconds) * 1_000 + Double(attoseconds) / 1e15)
    }
}
