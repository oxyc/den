import Foundation
import Testing
@testable import DenKit

@Suite("Tracker events stored with library state")
struct TrackerEventTests {
    private let id = MediaIdentifier(550, .movie)
    private let time = Date(timeIntervalSince1970: 1_789_000_001)

    @Test("seen and unseen have separate journal rows; only the winning command is deliverable")
    func historySurvivesMerge() throws {
        let base = LibraryRecord(id: id, addedAt: time, at: time)
        let initial = TitleRow(record: base, device: "web", known: nil)
        let seen = TitleRow(record: LibraryStateMachine.markWatched(base, at: time.addingTimeInterval(1)),
                            device: "web", known: initial)
        let event = try #require(try TrackerEvent.capture(before: .title(initial), after: .title(seen),
                                                     at: seen.status.at, id: "seen"))
        let unseen = TitleRow(record: LibraryStateMachine.unwatch(base, at: time.addingTimeInterval(2)),
                              device: "tv", known: initial)
        let undo = try #require(try TrackerEvent.capture(before: .title(seen), after: .title(unseen),
                                                    at: unseen.status.at, id: "unseen"))
        let merged = try TitleRow.merge(seen, unseen)
        #expect(merged.status.value == .none)
        #expect(try event.row().name != undo.row().name)
        #expect(try event.pushes(current: .title(merged)).isEmpty)
        #expect(try undo.pushes(current: .title(merged)).map(\.kind) == [.unwatched])
        #expect(try merged == TitleRow.merge(unseen, seen))
    }

    @Test("SQLite saves and reopens the event and state together")
    func durableStateAndEvent() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "tracker-event-\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let base = LibraryRecord(id: id, addedAt: time, at: time)
        let seen = LibraryStateMachine.markWatched(base, at: time.addingTimeInterval(1))
        let before = TitleRow(record: base, device: "tv", known: nil)
        let after = TitleRow(record: seen, device: "tv", known: before)
        let event = try #require(try TrackerEvent.capture(before: .title(before), after: .title(after),
                                                     at: after.status.at, id: "persisted"))
        try await SQLiteLibraryStore(path: url.path).commit(seen, events: [event])
        let reopened = try SQLiteLibraryStore(path: url.path)
        let saved = try #require(await reopened.item(id))
        #expect(saved.status.value == .watched)
        #expect(try await reopened.trackerEvents() == [event])
        #expect(TrackerEvent.from(try event.row()) == event)
    }
}
