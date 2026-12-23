import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Watchlist mutation authority and recovery")
struct WatchlistMutationOutcomeTests {
    @Test("exact title approval replacement fences a cancellation-ignoring completion")
    func approvalReplacement() async throws {
        let outcome = WatchlistMutationOutcome()
        let gate = WatchlistMutationGate()
        let id = MediaIdentifier(550, .movie)
        let library = LibraryModel(store: InMemoryLibraryStore())
        let resolver = PairedTitleMetadataResolver()
        _ = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 12, unknownRatings: .block), approved: [id]
        )
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let presentation = try #require(library.presentationLease(for: id))
        var writes = 0
        outcome.mount()
        outcome.perform(action: .watchlist, whileCurrent: {
            library.permitsPresentation(presentation)
        }, operation: { canCommit in
            await gate.hold()
            if canCommit() { writes += 1 }
            return false
        })
        await gate.waitUntilEntered()
        _ = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 12, unknownRatings: .block), approved: []
        )
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        await gate.release()
        await outcome.waitUntilSettled()

        #expect(writes == 0)
        #expect(outcome.failure == nil, "a stale refusal does not belong to the replacement authority")
    }

    @Test("page replacement retires the old action and its refusal")
    func pageReplacement() async {
        let outcome = WatchlistMutationOutcome()
        let gate = WatchlistMutationGate()
        var writes = 0
        outcome.mount()
        outcome.perform(action: .seen, whileCurrent: { true }, operation: { canCommit in
            await gate.hold()
            if canCommit() { writes += 1 }
            return false
        })
        await gate.waitUntilEntered()
        outcome.retire()
        outcome.mount()
        await gate.release()
        await outcome.waitUntilSettled()

        #expect(writes == 0)
        #expect(outcome.failure == nil)
    }

    @Test("profile replacement and a newer action retire the old action authority")
    func profileAndActionReplacement() async {
        let outcome = WatchlistMutationOutcome()
        let old = LibraryModel(store: InMemoryLibraryStore())
        var current = old
        let replacement = LibraryModel(store: InMemoryLibraryStore())
        let gate = WatchlistMutationGate()
        var writes: [String] = []
        outcome.mount()
        outcome.perform(action: .seen, whileCurrent: { current === old }, operation: { canCommit in
            await gate.hold()
            if canCommit() { writes.append("old") }
            return true
        })
        await gate.waitUntilEntered()
        current = replacement
        outcome.perform(action: .watchlist, whileCurrent: { current === replacement }, operation: { canCommit in
            if canCommit() { writes.append("replacement") }
            return true
        })
        await outcome.waitUntilSettled()
        await gate.release()
        for _ in 0..<3 { await Task.yield() }

        #expect(writes == ["replacement"])
        #expect(outcome.failure == nil)
    }

    @Test("a current refusal exposes one exact desired-state Retry without duplicate work")
    func retryOnce() async {
        let outcome = WatchlistMutationOutcome()
        var attempts = 0
        outcome.mount()
        outcome.perform(action: .watchlist, whileCurrent: { true }, operation: { canCommit in
            guard canCommit() else { return false }
            attempts += 1
            return attempts == 2
        })
        await outcome.waitUntilSettled()
        #expect(outcome.failure?.action == .watchlist)

        outcome.retry()
        outcome.retry()
        await outcome.waitUntilSettled()

        #expect(attempts == 2)
        #expect(outcome.failure == nil)
    }

    @Test("Retry failure copy keeps the Spanish and Swedish catalog contract")
    func localizedFailureAndRetryCopy() throws {
        struct Expectation {
            let language: String
            let action: WatchlistMutationAction
            let message: String
            let retry: String
        }
        let expected: [Expectation] = [
            .init(language: "es", action: .watchlist,
                  message: "No se pudo actualizar Mi lista. Se sigue mostrando el estado actual.",
                  retry: "Reintentar"),
            .init(language: "sv", action: .watchlist,
                  message: "Det gick inte att uppdatera Min lista. Det aktuella läget visas fortfarande.",
                  retry: "Försök igen"),
            .init(language: "es", action: .seen,
                  message: "No se pudo actualizar Visto. Se sigue mostrando el estado actual.",
                  retry: "Reintentar"),
            .init(language: "sv", action: .seen,
                  message: "Det gick inte att uppdatera Sett. Det aktuella läget visas fortfarande.",
                  retry: "Försök igen"),
        ]
        for expectation in expected {
            let path = try #require(Bundle.main.path(forResource: expectation.language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            #expect(bundle.localizedString(forKey: expectation.action.failureMessageKey,
                                           value: expectation.action.failureMessageKey,
                                           table: "Localizable") == expectation.message)
            #expect(bundle.localizedString(forKey: "Retry", value: "Retry", table: "Localizable")
                    == expectation.retry)
        }
    }
}

private actor WatchlistMutationGate {
    private var entered = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func hold() async {
        entered = true
        entryWaiter?.resume()
        entryWaiter = nil
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiter = $0 }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
