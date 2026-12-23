import CoreSpotlight
@testable import Den
import DenKit
import DenLibraryClient
import Foundation

@MainActor
final class ExternalPublicationFixture {
    let spotlight = RecordingMobileSpotlightIndex()
    let timeline = RecordingMobileWidgetTimelineReloader()
    let store: MobileWidgetSnapshotStore
    private(set) var owner: MobileContentPublicationOwner
    private let suiteName = "MobileSystemIntegrationTests.\(UUID().uuidString)"
    private var nextRecordID = 1

    init() {
        store = MobileWidgetSnapshotStore(suiteName: suiteName)
        owner = MobileContentPublicationOwner(
            spotlight: spotlight, widgetStore: store, timelineReloader: timeline
        )
    }

    func record(title: String) -> LibraryRecord {
        defer { nextRecordID += 1 }
        return LibraryRecord(
            id: MediaIdentifier(nextRecordID, .movie), status: .watchlist,
            addedAt: Date(timeIntervalSince1970: 1), title: title, at: Date(timeIntervalSince1970: 1)
        )
    }

    func removePersistentDomain() {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
    }

    func relaunchOwner() {
        owner = MobileContentPublicationOwner(
            spotlight: spotlight, widgetStore: store, timelineReloader: timeline
        )
    }
}

@MainActor
final class RecordingMobileWidgetTimelineReloader: MobileWidgetTimelineReloading {
    private(set) var reloadCount = 0

    func reloadContentTimeline() {
        reloadCount += 1
    }
}

@MainActor
final class RecordingMobileSpotlightIndex: MobileSpotlightIndexing {
    private(set) var events: [String] = []
    private(set) var successfulTitles: [[String]] = []
    private(set) var deleteAttempts = 0
    var deleteFailuresRemaining = 0
    var failNextIndex = false
    var holdNextDelete = false
    var holdNextIndex = false
    private var indexAttempts = 0
    private var heldDelete: CheckedContinuation<Void, Never>?
    private var heldIndex: CheckedContinuation<Void, Never>?

    func deleteLibraryItems() async throws {
        deleteAttempts += 1
        events.append("delete")
        if holdNextDelete {
            holdNextDelete = false
            await withCheckedContinuation { heldDelete = $0 }
        }
        if deleteFailuresRemaining > 0 {
            deleteFailuresRemaining -= 1
            events.append("delete-fail")
            throw NSError(domain: "MobileSystemIntegrationTests", code: 1)
        }
    }

    func indexLibraryItems(_ items: [CSSearchableItem]) async throws {
        let titles = items.compactMap { $0.attributeSet.title }
        indexAttempts += 1
        events.append("index-start:\(titles.joined(separator: ","))")
        if holdNextIndex {
            holdNextIndex = false
            await withCheckedContinuation { heldIndex = $0 }
        }
        if failNextIndex {
            failNextIndex = false
            throw NSError(domain: "MobileSystemIntegrationTests", code: 1)
        }
        successfulTitles.append(titles)
        events.append("index-finish:\(titles.joined(separator: ","))")
    }

    func waitForIndexAttempt(_ expectedAttempts: Int = 1) async {
        while indexAttempts < expectedAttempts { await Task.yield() }
    }

    func waitForDeleteAttempt(_ expectedAttempts: Int) async {
        while deleteAttempts < expectedAttempts { await Task.yield() }
    }

    func releaseHeldDelete() {
        heldDelete?.resume()
        heldDelete = nil
    }

    func releaseHeldIndex() {
        heldIndex?.resume()
        heldIndex = nil
    }
}
