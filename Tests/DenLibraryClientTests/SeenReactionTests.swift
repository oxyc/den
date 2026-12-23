import DenKit
import Foundation
import Testing
@testable import DenLibraryClient

/// Regression: "Seen" (watched status) and the love/like/dislike reaction are independent axes —
/// marking seen then loving must not revert the seen state (they used to share the reaction field).
@MainActor
@Suite("Seen vs reaction")
struct SeenReactionTests {
    private func item(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "M\(id)", overview: "",
                  posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    @Test("marking seen then loving keeps both")
    func test_seenAndReactionIndependent() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let m = item(1)
        await model.toggleWatched(m)
        #expect(model.isWatched(m.identifier))
        await model.react(m, .love)
        #expect(model.isWatched(m.identifier), "still seen after loving")
        #expect(model.reaction(for: m.identifier) == .love)
        await model.toggleWatched(m)   // unmark seen
        #expect(!model.isWatched(m.identifier))
        #expect(model.reaction(for: m.identifier) == .love, "reaction survives unmarking seen")
    }

    @Test("desired state evaluates a tombstone as visibly unseen and without a reaction")
    func desiredStateResurrectsTombstones() async {
        let timestamp = Date(timeIntervalSince1970: 609)
        let seen = item(10)
        var deletedSeen = LibraryRecord(
            id: seen.identifier, status: .watched, addedAt: timestamp, title: seen.title, at: timestamp
        )
        deletedSeen.isDeleted = Stamped(true, at: timestamp.addingTimeInterval(1))
        let rated = item(11)
        var deletedReaction = LibraryRecord(
            id: rated.identifier, addedAt: timestamp, title: rated.title, at: timestamp
        )
        deletedReaction.reaction = Stamped(.love, at: timestamp)
        deletedReaction.isDeleted = Stamped(true, at: timestamp.addingTimeInterval(1))
        let store = InMemoryLibraryStore([deletedSeen, deletedReaction])
        let model = LibraryModel(store: store)
        await model.refresh()

        #expect(await model.setWatched(seen, watched: false))
        #expect(await store.item(seen.identifier)?.isActive == false)
        #expect(await model.setWatched(seen, watched: true))
        #expect(await store.item(seen.identifier)?.isActive == true)
        #expect(await store.item(seen.identifier)?.status.value == .watched)

        #expect(await model.react(rated, .love))
        #expect(await store.item(rated.identifier)?.isActive == true)
        #expect(await store.item(rated.identifier)?.reaction.value == .love)
    }
}
