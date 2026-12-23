import DenKit
import Foundation
import Testing
@testable import Den

/// A billboard whose load throws is a failure with a Retry, not an empty billboard.
@MainActor
@Suite("Featured hero load outcome")
struct FeaturedHeroLoadOutcomeTests {
    private struct Offline: Error {}

    @Test("a throwing load is a failure; an empty answer stays a quiet empty")
    func failureIsNotEmpty() async {
        #expect(await FeaturedHero.loadOutcome { throw Offline() } == .failed)
        #expect(await FeaturedHero.loadOutcome { [] } == .loaded([]))
    }

    @Test("a cancelled load is neither a failure nor an answer")
    func cancellationIsQuiet() async {
        #expect(await FeaturedHero.loadOutcome { throw CancellationError() } == .cancelled)
    }
}
