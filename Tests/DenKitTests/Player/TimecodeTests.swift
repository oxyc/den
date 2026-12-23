import Foundation
import Testing
@testable import DenKit

@Suite("Timecode")
struct TimecodeTests {
    @Test("reads m:ss below an hour and h:mm:ss from it")
    func shape() {
        #expect(Timecode.string(0) == "0:00")
        #expect(Timecode.string(9) == "0:09")
        #expect(Timecode.string(754) == "12:34")
        #expect(Timecode.string(3_599) == "59:59")
        #expect(Timecode.string(3_600) == "1:00:00")
        #expect(Timecode.string(3_729) == "1:02:09")
    }

    @Test("rounds to the nearest second")
    func rounding() {
        #expect(Timecode.string(119.6) == "2:00")
        #expect(Timecode.string(245.4) == "4:05")
    }

    @Test("invalid input reads 0:00")
    func invalid() {
        #expect(Timecode.string(-5) == "0:00")
        #expect(Timecode.string(.nan) == "0:00")
        #expect(Timecode.string(.infinity) == "0:00")
    }

    @Test("an episode label is one phrase")
    func episodeLabel() {
        #expect(EpisodeCoord(season: 1, episode: 2).label == "S1 E2")
        #expect(EpisodeCoord.label(season: 12, episode: 10) == "S12 E10")
    }
}
