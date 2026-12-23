import DenKit
import Testing
@testable import Den

@Suite("Contextual row headings")
struct ContextHeadingTests {
    private func item(_ id: Int, _ type: MediaType = .movie) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, type), title: "Title \(id)", overview: "",
                  posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }

    @Test("arrival reconstruction keeps a row's owned flag")
    func arrivalsPreserveOwned() {
        let original = MediaRow(id: "new-releases", title: "New Releases", items: [item(1)], owned: true)
        let merged = HomeReleases.merged(into: [original], arrivals: [item(2)])

        #expect(merged.first?.owned == true)
    }

    @Test("a detail page's person rows are named for the person")
    @MainActor
    func relatedPeopleAreNamed() async throws {
        let model = DetailModel(id: MediaIdentifier(1, .movie), discovery: MockDiscovery())
        await model.load()

        let director = try #require(model.relatedRows.first { $0.id == "director-600" })
        #expect(director.title == "More from Mock Mann")

        let actor = try #require(model.relatedRows.first { $0.id == "actor-500" })
        #expect(actor.title == "Starring Mock Cast 0")
    }
}
