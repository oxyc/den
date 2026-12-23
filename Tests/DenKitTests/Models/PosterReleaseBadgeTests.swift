import Foundation
import Testing
@testable import DenKit

@Suite("Poster release badge")
struct PosterReleaseBadgeTests {
    private func item(_ type: MediaType, _ date: String) -> MediaItem {
        MediaItem(
            identifier: MediaIdentifier(1, type), title: "Upcoming", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: TMDBDate.parse(date)
        )
    }

    @Test("the badge is a compact date and its accessibility label explains it")
    func compactDate() throws {
        let now = try #require(TMDBDate.parse("2026-09-19"))
        let locale = Locale(identifier: "en_US")

        #expect(PosterReleaseBadge.of(item(.movie, "2026-10-03"), now: now, locale: locale)
            == PosterReleaseBadge(text: "Oct 3", accessibilityLabel: "Releases Oct 3, 2026"))
        #expect(PosterReleaseBadge.of(item(.tv, "2026-10-03"), now: now, locale: locale)?.accessibilityLabel
            == "Airs Oct 3, 2026")
    }

    @Test("release day is no longer upcoming")
    func releaseDay() throws {
        let now = try #require(TMDBDate.parse("2026-10-03"))
        #expect(PosterReleaseBadge.of(item(.movie, "2026-10-03"), now: now, timeZone: .gmt) == nil)
    }

    @Test("release day follows the viewer's calendar rather than UTC")
    func localReleaseDay() throws {
        let release = item(.movie, "2026-10-03")
        let formatter = ISO8601DateFormatter()
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))

        // It is already Oct 3 in Tokyo even though UTC is still Oct 2.
        let tokyoMorning = try #require(formatter.date(from: "2026-10-02T16:00:00Z"))
        #expect(PosterReleaseBadge.of(release, now: tokyoMorning, timeZone: tokyo) == nil)

        // It is still Oct 2 in Los Angeles even though UTC has reached Oct 3, and the badge still says Oct 3
        // (the nominal release day), not the previous day the viewer's zone would give.
        let losAngelesEvening = try #require(formatter.date(from: "2026-10-03T01:00:00Z"))
        #expect(PosterReleaseBadge.of(release, now: losAngelesEvening,
                                      locale: Locale(identifier: "en_US"), timeZone: losAngeles)?.text == "Oct 3")
    }

    /// The badge and the "don't ask the addons about an unreleased film" decision are one rule, so the badge is
    /// absent exactly when the film is asked about, in every zone the apps can run in.
    @Test("the badge and the film's availability ask agree in every zone")
    func badgeAndAskAgree() throws {
        let release = item(.movie, "2026-10-03")
        let formatter = ISO8601DateFormatter()
        let instants = ["2026-10-02T04:00:00Z", "2026-10-02T16:00:00Z", "2026-10-03T01:00:00Z",
                        "2026-10-03T12:00:00Z", "2026-10-04T03:00:00Z"]
        for zoneID in ["Asia/Tokyo", "America/Los_Angeles", "Europe/Helsinki", "UTC"] {
            let zone = try #require(TimeZone(identifier: zoneID))
            for instant in instants {
                let now = try #require(formatter.date(from: instant))
                let hasBadge = PosterReleaseBadge.of(release, now: now, timeZone: zone) != nil
                let releaseDate = try #require(release.releaseDate)
                #expect(hasBadge == AirWindow.isFutureRelease(releaseDate, now: now, timeZone: zone))
                #expect(hasBadge == (AirWindow.of(airDate: releaseDate, now: now, timeZone: zone) != .aired))
            }
        }
    }
}
