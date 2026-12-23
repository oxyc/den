import Foundation
import Testing
@testable import DenKit

@MainActor
@Suite("Cinema-recording availability")
struct CinemaRecordingAvailabilityTests {
    private actor Answers {
        var result: StreamAvailabilityState = .unavailableFor(.onlyCinemaRecordings)
        var requests = 0

        func answer() -> StreamAvailabilityState {
            requests += 1
            return result
        }

        func replace(with result: StreamAvailabilityState) { self.result = result }
    }

    @Test("the typed reason uses the bounded unavailable cache and survives relaunch")
    func durability() async {
        #expect(StreamAvailabilityState(.onlyCinemaRecordings)
                == .unavailableFor(.onlyCinemaRecordings))
        let clock = TestTimeSource()
        let cache = DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("title-availability-cinema-\(UUID().uuidString)"), time: clock)
        let id = MediaIdentifier(550, .movie)
        let answers = Answers()
        let first = TitleAvailability(cache: cache, time: clock) { _, _ in await answers.answer() }
        #expect(await first.availabilityState(id) == .unavailableFor(.onlyCinemaRecordings))

        await answers.replace(with: .available)
        let relaunched = TitleAvailability(cache: cache, time: clock) { _, _ in await answers.answer() }
        #expect(await relaunched.availabilityState(id) == .unavailableFor(.onlyCinemaRecordings))
        #expect(await answers.requests == 1, "relaunch reuses the durable reason without another request")

        clock.advance(by: TitleAvailability.unavailableTTL)
        #expect(await relaunched.availabilityState(id) == .available)
        #expect(await answers.requests == 2, "the reason expires with the existing unavailable verdict")
    }
}
