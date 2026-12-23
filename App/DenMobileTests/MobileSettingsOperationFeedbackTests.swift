@testable import Den
import Testing

@Suite("Mobile Settings failure feedback")
@MainActor
struct MobileSettingsOperationFeedbackTests {
    private final class Authority {}

    @Test("only a still-current authoritative mismatch is a known write failure")
    func knownFailureDistinguishesAuthoritativeOutcome() {
        var genuinelyApplied: Bool? = true
        #expect(!MobilePreferenceDraft.finish(
            &genuinelyApplied, requested: true, saved: false, authoritative: true
        ))
        #expect(genuinelyApplied == nil)

        var unavailable: Bool? = true
        #expect(MobilePreferenceDraft.finish(
            &unavailable, requested: true, saved: false, authoritative: nil
        ))
        #expect(unavailable == nil)

        var rejected: Bool? = true
        #expect(MobilePreferenceDraft.finish(
            &rejected, requested: true, saved: false, authoritative: false
        ))
        #expect(rejected == nil)

        var superseded: Bool? = false
        #expect(!MobilePreferenceDraft.finish(
            &superseded, requested: true, saved: false, authoritative: false
        ))
        #expect(superseded == false)
    }

    @Test("a known failure exposes the exact retry and success clears it")
    func failureThenRetrySuccess() {
        let authority = Authority()
        let feedback = MobileSettingsOperationFeedback()
        let scope = MobileSettingsOperationFeedback.Scope(
            library: ObjectIdentifier(authority), authority: "generation:owner"
        )
        feedback.activate(scope)
        var retries = 0
        let failed = feedback.begin(operation: "preference.autoSkip", scope: scope) { retries += 1 }
        feedback.finish(failed, saved: false, currentScope: scope, message: "failed") { retries += 100 }
        #expect(feedback.failure?.message == "failed")

        feedback.retry()
        #expect(retries == 1)
        let retried = feedback.begin(operation: "preference.autoSkip", scope: scope) { retries += 1 }
        feedback.finish(retried, saved: true, currentScope: scope, message: "failed") { retries += 1 }
        #expect(feedback.failure == nil)
    }

    @Test("an older failure cannot replace a newer success for the same operation")
    func staleFailureAfterNewerSuccess() {
        let authority = Authority()
        let feedback = MobileSettingsOperationFeedback()
        let scope = MobileSettingsOperationFeedback.Scope(
            library: ObjectIdentifier(authority), authority: "generation:owner"
        )
        feedback.activate(scope)
        let old = feedback.begin(operation: "server.disconnect", scope: scope) {}
        let newest = feedback.begin(operation: "server.disconnect", scope: scope) {}
        feedback.finish(newest, saved: true, currentScope: scope, message: "failed") {}
        feedback.finish(old, saved: false, currentScope: scope, message: "stale") {}
        #expect(feedback.failure == nil)
    }

    @Test("a disconnect already resolved as absent does not invent a failure")
    func genuineAbsenceIsSettled() {
        let authority = Authority()
        let feedback = MobileSettingsOperationFeedback()
        let scope = MobileSettingsOperationFeedback.Scope(
            library: ObjectIdentifier(authority), authority: "generation:owner"
        )
        feedback.activate(scope)
        let ticket = feedback.begin(operation: "server.disconnect", scope: scope) {}
        feedback.finish(ticket, saved: true, currentScope: scope, message: "must not appear") {}
        #expect(feedback.failure == nil)
    }

    @Test("profile replacement and navigation dismissal fence pending failures")
    func authorityAndNavigationFence() {
        let authority = Authority()
        let owner = MobileSettingsOperationFeedback.Scope(
            library: ObjectIdentifier(authority), authority: "generation:owner"
        )
        let kid = MobileSettingsOperationFeedback.Scope(
            library: ObjectIdentifier(authority), authority: "replacement:kid"
        )
        let reauthorizedOwner = MobileSettingsOperationFeedback.Scope(
            library: ObjectIdentifier(authority), authority: "replacement:owner"
        )
        let feedback = MobileSettingsOperationFeedback()
        feedback.activate(owner)
        let reauthorized = feedback.begin(operation: "tracker.disconnect", scope: owner) {}
        feedback.activate(reauthorizedOwner)
        feedback.finish(
            reauthorized, saved: false, currentScope: reauthorizedOwner, message: "stale generation"
        ) {}
        #expect(feedback.failure == nil)

        let replaced = feedback.begin(operation: "tracker.disconnect", scope: reauthorizedOwner) {}
        feedback.activate(kid)
        feedback.finish(replaced, saved: false, currentScope: kid, message: "stale profile") {}
        #expect(feedback.failure == nil)

        let dismissed = feedback.begin(operation: "tracker.disconnect", scope: kid) {}
        feedback.deactivate()
        feedback.finish(dismissed, saved: false, currentScope: kid, message: "stale screen") {}
        #expect(feedback.failure == nil)
    }
}
