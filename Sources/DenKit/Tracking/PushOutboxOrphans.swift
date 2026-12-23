import Foundation

/// Pushes bound to an account the provider no longer has (#33).
///
/// A push records the account it is owed to when it is enqueued, and `WatchSync` offers it to a tracker only
/// where that binding equals the tracker's current identity — which is what keeps a write recorded against one
/// account out of another. SIMKL's identity is the fingerprint of its token, so reconnecting it, or the web
/// writing a new key into the shared log, leaves every queued push bound to a fingerprint no live tracker will
/// ever equal: never offered, never acknowledged, never completed, and counted by nothing.
///
/// Retiring them is the safe direction, on the asymmetry `admitRemoval` already relies on: an additive intent
/// is re-derived by current-state reconciliation, while a stale removal replayed into whatever account is
/// connected now destroys data nobody asked to lose. Rebinding to the current identity would do exactly that
/// — the token hash cannot tell "same account, new token" from "different account" — so it is not an option.
///
/// Judged only against providers that HAVE a current identity. A tracker that is merely disconnected reports
/// none, and reading that as a mismatch would retire the whole queue every time SIMKL was offline at launch.
func orphanedPushIndices(_ pending: [PendingPush], identities: [String: String]) -> [Int] {
    guard !identities.isEmpty else { return [] }
    let orphans = pending.indices.filter { index in
        let push = pending[index]
        guard push.completed != true, let bindings = push.accounts, !bindings.isEmpty else { return false }
        // Only the bound providers that are connected get a vote; with none connected, the push abstains.
        let judgeable = bindings.filter { identities[$0.key] != nil }
        guard !judgeable.isEmpty else { return false }
        return !judgeable.contains { provider, bound in identities[provider] == bound }
    }
    if !orphans.isEmpty {
        DenLog.shared.error(.library, "tracker outbox: retiring \(orphans.count) push(es) bound to an account "
            + "no connected tracker has — reconciliation re-derives anything still true")
    }
    return orphans
}
