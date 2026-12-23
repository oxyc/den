import Foundation
import Testing
@testable import DenKit

/// A Stremio addon answers "no sources" and "everything I depend on is down" identically — 200 with an
/// empty list. den-scout separates them in a header; these assert Den reads it and says which.
@Suite("Addon degradation")
struct AddonDegradationTests {
    @Test("messages expose only the neutral failure scope")
    func test_messagesNameTheScope() {
        let service = SourcesNotice.degraded(.service).lowercased()
        #expect(service.contains("source service"))
        #expect(!service.contains("debrid"))
        #expect(!SourcesNotice.degraded(.source).lowercased().contains("indexer"))
    }

    @Test("a timeout blames the slow answer, not the addon being down, because it demonstrably is up")
    func test_timeoutDoesNotBlameTheAddonBeingDown() {
        let slow = SourcesNotice.degraded(.session).lowercased()
        #expect(slow.contains("couldn’t finish"))
        #expect(!slow.contains("check"))
    }

    @Test("a confirmed empty says when an episode airs only before its air date")
    func test_confirmedEmptyAirs() throws {
        let sunday = try #require(TMDBDate.parse("2026-11-01"))
        let notice = try #require(SourcesNotice.confirmedEmpty(airWindow: .near(sunday)))
        #expect(notice == AirWindow.airsNotice(sunday))
        #expect(notice.hasPrefix("Airs "))
        #expect(SourcesNotice.confirmedEmpty(airWindow: .aired) == nil)
    }
}
