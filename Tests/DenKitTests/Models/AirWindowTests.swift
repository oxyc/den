import Foundation
import Testing
@testable import DenKit

@Suite("Air window: which episodes are asked for sources")
struct AirWindowTests {
    private let helsinki = TimeZone(identifier: "Europe/Helsinki")!
    private let losAngeles = TimeZone(identifier: "America/Los_Angeles")!

    /// The viewer's "now": midday Oct 30 2026 in Helsinki (UTC+2), early morning in Los Angeles.
    private var now: Date { ISO8601DateFormatter().date(from: "2026-10-30T10:00:00Z")! }

    private func window(_ day: String, in zone: TimeZone? = nil) -> AirWindow {
        AirWindow.of(airDate: TMDBDate.parse(day), now: now, timeZone: zone ?? helsinki)
    }

    @Test("6 and 7 calendar days ahead are near; 8 is upcoming")
    func test_boundary() {
        let six = TMDBDate.parse("2026-11-05")!, seven = TMDBDate.parse("2026-11-06")!
        let eight = TMDBDate.parse("2026-11-07")!
        #expect(window("2026-11-05") == .near(six))
        #expect(window("2026-11-06") == .near(seven))
        #expect(window("2026-11-07") == .upcoming(eight))
        #expect(window("2026-11-06").resolves)
        #expect(!window("2026-11-07").resolves)
    }

    @Test("the broadcaster's Sunday two days out resolves")
    func test_nearSunday() {
        #expect(window("2026-11-01").resolves)
        #expect(window("2026-11-01").airsOn == TMDBDate.parse("2026-11-01"))
    }

    @Test("today, the past and no date count as aired")
    func test_aired() {
        #expect(window("2026-10-30") == .aired)
        #expect(window("2025-01-01") == .aired)
        #expect(AirWindow.of(airDate: nil, now: now) == .aired)
        #expect(AirWindow.aired.airsOn == nil)
        #expect(AirWindow.aired.resolves)
    }

    @Test("days are calendar days: a midnight-UTC date doesn't shift with the viewer's offset")
    func test_calendarDays() {
        // 23:30 UTC on Oct 30 is already Oct 31 in Helsinki but still Oct 30 in Los Angeles; each counts
        // from their own date, and the air date's day is the one TMDB wrote.
        let late = ISO8601DateFormatter().date(from: "2026-10-30T23:30:00Z")!
        let nov6 = TMDBDate.parse("2026-11-06")!, nov7 = TMDBDate.parse("2026-11-07")!
        #expect(AirWindow.daysUntil(nov6, now: late, timeZone: helsinki) == 6)
        #expect(AirWindow.daysUntil(nov6, now: late, timeZone: losAngeles) == 7)
        #expect(AirWindow.of(airDate: nov7, now: late, timeZone: helsinki) == .near(nov7))
        #expect(AirWindow.of(airDate: nov7, now: late, timeZone: losAngeles) == .upcoming(nov7))    }

    @Test("an episode reads its own air date")
    func test_episode() {
        let episode = Episode(id: TMDBID(1), episodeNumber: 1, seasonNumber: 2, name: "", overview: "",
                              stillPath: nil, airDate: TMDBDate.parse("2026-11-01"), runtime: nil, voteAverage: 0)
        #expect(episode.airWindow(now: now, timeZone: helsinki) == .near(TMDBDate.parse("2026-11-01")!))
    }
}
