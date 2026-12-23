@testable import DenKit
import Foundation
import Testing

@Suite("MovieReleaseMemory — the release a movie was last played from")
struct MovieReleaseMemoryTests {
    private func memory() -> MovieReleaseMemory {
        MovieReleaseMemory(defaults: UserDefaults(suiteName: "movie-release-\(UUID())")!)
    }

    @Test("remembers the latest release per movie")
    func test_recordAndRecall() {
        let store = memory()
        let movie = MediaIdentifier(550, .movie)
        #expect(store.chosenStream(for: movie) == nil)
        store.record("Film.2019.1080p.WEB-DL.x264-GROUP.mkv", for: movie)
        store.record("Film.2019.2160p.WEB-DL.x265-GROUP.mkv", for: movie)
        #expect(store.chosenStream(for: movie) == "Film.2019.2160p.WEB-DL.x265-GROUP.mkv")
        #expect(store.chosenStream(for: MediaIdentifier(551, .movie)) == nil)
    }

    @Test("the oldest movies drop off past the cap")
    func test_capacity() {
        let store = memory()
        for id in 0...MovieReleaseMemory.capacity { store.record("r\(id)", for: MediaIdentifier(id, .movie)) }
        #expect(store.chosenStream(for: MediaIdentifier(0, .movie)) == nil)
        #expect(store.chosenStream(for: MediaIdentifier(MovieReleaseMemory.capacity, .movie)) == "r\(MovieReleaseMemory.capacity)")
    }
}
