import DenKit
import Foundation
import Testing

@Suite("AiringScheduleCache & cached NewEpisodes")
struct AiringScheduleCacheTests {
    private static let dexter = TMDBID(259_909)
    private static let tracker = TMDBID(211_288)

    private func sampleAiring() throws -> SeriesAiring {
        try JSONDecoder().decode(SeriesAiring.self, from: try Fixtures.data("atlas/airing-dexter.json"))
    }

    @Test("persists schedules across launches, merges updates, and drops expired entries")
    func roundTripAndExpiry() throws {
        let suite = "den.test.airing-cache.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let now = Date(timeIntervalSince1970: 1_793_448_000)
        let airing = try sampleAiring()

        #expect(AiringScheduleCache.load(from: defaults, now: now).isEmpty)

        AiringScheduleCache.save([Self.dexter: airing], to: defaults, now: now)
        #expect(AiringScheduleCache.load(from: defaults, now: now.addingTimeInterval(60)) == [Self.dexter: airing])

        // Saving another series merges without losing existing fresh entries and returns the merged cache.
        let returned = AiringScheduleCache.save([Self.tracker: airing], to: defaults, now: now.addingTimeInterval(3600))
        #expect(returned == [Self.dexter: airing, Self.tracker: airing])
        let merged = AiringScheduleCache.load(from: defaults, now: now.addingTimeInterval(7200))
        #expect(merged == [Self.dexter: airing, Self.tracker: airing])

        // Past the 7-day TTL, stale entries expire.
        let eightDaysLater = now.addingTimeInterval(8 * 24 * 60 * 60)
        #expect(AiringScheduleCache.load(from: defaults, now: eightDaysLater).isEmpty)
    }

    @Test("NewEpisodeMonitor.cachedCurrent synchronously reads persisted marks for the exact scope")
    func cachedNewEpisodesSyncRead() async throws {
        let suite = "den.test.new-episodes-cache.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let now = Date(timeIntervalSince1970: 1_793_448_000)
        let scope = "library:test:profile:owner:sources:s1"
        let monitor = NewEpisodeMonitor(suiteName: suite, scope: scope, now: { now })
        let candidate = NewEpisodePolicy.New(
            series: Self.tracker, title: "Tracker",
            coord: EpisodeCoord(season: 4, episode: 9),
            released: EpisodeCoord(season: 4, episode: 9),
            name: nil, service: "CBS"
        )
        _ = await monitor.check([candidate], search: { _, _ in .found })

        let hydrated = NewEpisodeMonitor.cachedCurrent(suiteName: suite, scope: scope)
        #expect(hydrated.count == 1)
        #expect(hydrated.first?.series == Self.tracker)
        #expect(hydrated.first?.coord == EpisodeCoord(season: 4, episode: 9))
        #expect(NewEpisodeMonitor.cachedCurrent(suiteName: suite, scope: "library:test:profile:kid:sources:s1").isEmpty)
    }
}
