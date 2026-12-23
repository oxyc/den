import Foundation
import Testing
@testable import DenKit

@Suite("Spoken title match")
struct SpokenTitleMatchTests {
    private func item(_ id: Int, _ title: String) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: title, overview: "",
                  posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    @Test("a title spoken without its accent or case is that title, not the first result")
    func ignoresAccentsAndCase() {
        let results = [item(1, "Amelia"), item(2, "Amélie")]
        #expect(SpokenTitleMatch.best(" amelie ", in: results)?.identifier == MediaIdentifier(2, .movie))
    }

    @Test("with no exact title the first result is the match; with no results there is none")
    func fallsBackToTheFirstResult() {
        #expect(SpokenTitleMatch.best("alien", in: [item(1, "Aliens"), item(2, "Alien 3")])?.title == "Aliens")
        #expect(SpokenTitleMatch.best("alien", in: []) == nil)
    }
}
