import CoreSpotlight
@testable import Den
import XCTest

final class MobileSpotlightPublicationRaceTests: XCTestCase {
    func testPublicationFingerprintCoversEveryVariableSpotlightField() {
        let baseline = spotlightItem(
            id: "den:movie:1", title: "Title", description: "Watchlist",
            keywords: ["Den", "Movie"], url: "den://media?id=1"
        )
        let variants = [
            spotlightItem(id: "den:movie:2", title: "Title", description: "Watchlist",
                          keywords: ["Den", "Movie"], url: "den://media?id=1"),
            spotlightItem(id: "den:movie:1", title: "Other", description: "Watchlist",
                          keywords: ["Den", "Movie"], url: "den://media?id=1"),
            spotlightItem(id: "den:movie:1", title: "Title", description: "Continue watching",
                          keywords: ["Den", "Movie"], url: "den://media?id=1"),
            spotlightItem(id: "den:movie:1", title: "Title", description: "Watchlist",
                          keywords: ["Den", "Series"], url: "den://media?id=1"),
            spotlightItem(id: "den:movie:1", title: "Title", description: "Watchlist",
                          keywords: ["Den", "Movie"], url: "den://media?id=2"),
        ]

        let fingerprint = MobileSpotlightFingerprint.make([baseline])
        XCTAssertTrue(variants.allSatisfy { MobileSpotlightFingerprint.make([$0]) != fingerprint })
        XCTAssertNotEqual(
            MobileSpotlightFingerprint.make([
                spotlightItem(id: "a", title: nil, description: nil, keywords: ["a", "bc"], url: nil),
            ]),
            MobileSpotlightFingerprint.make([
                spotlightItem(id: "a", title: nil, description: nil, keywords: ["ab", "c"], url: nil),
            ]),
            "length prefixes must keep adjacent user-controlled strings unambiguous"
        )
    }

    @MainActor
    func testSuccessfulPublicationRequeuesBehindConflictingHeldPublication() async {
        let fixture = ExternalPublicationFixture()
        defer { fixture.removePersistentDomain() }
        let original = [fixture.record(title: "Original")]
        let conflicting = [fixture.record(title: "Conflicting")]
        await fixture.owner.publish(records: original, language: .english, authority: "profile-a")

        fixture.spotlight.holdNextIndex = true
        let conflictingPublication = Task {
            await fixture.owner.publish(records: conflicting, language: .english, authority: "profile-a")
        }
        await fixture.spotlight.waitForIndexAttempt(2)
        let (restoredStarted, restoredStart) = AsyncStream.makeStream(of: Void.self)
        var restoredStarts = restoredStarted.makeAsyncIterator()
        let restoredPublication = Task {
            restoredStart.yield()
            await fixture.owner.publish(records: original, language: .english, authority: "profile-a")
        }
        _ = await restoredStarts.next()
        restoredStart.finish()

        fixture.spotlight.releaseHeldIndex()
        await conflictingPublication.value
        await restoredPublication.value
        await fixture.owner.synchronize()

        XCTAssertEqual(fixture.spotlight.successfulTitles, [["Original"], ["Conflicting"], ["Original"]])
        XCTAssertEqual(fixture.spotlight.events.suffix(2), ["index-start:Original", "index-finish:Original"],
                       "the latest request must restore the prior value after the conflicting publication finishes")
    }

    @MainActor
    func testBackToBackPublicationsPublishOnlyTheNewest() async {
        let fixture = ExternalPublicationFixture()
        defer { fixture.removePersistentDomain() }
        let older = [fixture.record(title: "Older")]
        let newer = [fixture.record(title: "Newer")]
        let first = Task { await fixture.owner.publish(records: older, language: .english, authority: "profile-a") }
        let second = Task { await fixture.owner.publish(records: newer, language: .english, authority: "profile-a") }
        await first.value
        await second.value
        await fixture.owner.synchronize()

        XCTAssertEqual(fixture.spotlight.successfulTitles, [["Newer"]],
                       "a publication built from older records must not reach Spotlight ahead of a newer one")
        XCTAssertEqual(fixture.store.read()?.items.map(\.title), ["Newer"])
    }

    @MainActor
    func testSuccessfulDeletionInvalidatesPublicationWhenReplacementIndexFails() async {
        let fixture = ExternalPublicationFixture()
        defer { fixture.removePersistentDomain() }
        let original = [fixture.record(title: "Original")]
        await fixture.owner.publish(records: original, language: .english, authority: "profile-a")

        fixture.spotlight.failNextIndex = true
        await fixture.owner.publish(
            records: [fixture.record(title: "Failed replacement")], language: .english, authority: "profile-a"
        )
        await fixture.owner.publish(records: original, language: .english, authority: "profile-a")

        XCTAssertEqual(fixture.spotlight.deleteAttempts, 3,
                       "returning to the old value must not trust state erased by the successful deletion")
        XCTAssertEqual(fixture.spotlight.successfulTitles, [["Original"], ["Original"]])
        XCTAssertEqual(fixture.spotlight.events.suffix(2), ["index-start:Original", "index-finish:Original"])
    }

    private func spotlightItem(id: String, title: String?, description: String?, keywords: [String]?,
                               url: String?) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .movie)
        attributes.title = title
        attributes.contentDescription = description
        attributes.keywords = keywords
        attributes.contentURL = url.flatMap(URL.init(string:))
        return CSSearchableItem(uniqueIdentifier: id, domainIdentifier: "test", attributeSet: attributes)
    }
}
