/// DenKit — the platform-agnostic core of Den.
///
/// Everything testable lives here so it runs headless under `swift test` on macOS:
/// clients, decoders, the ranker, the reco pipeline, view-models, state machines.
/// No UIKit / TVUIKit / focus-engine APIs — those belong to the app target.
///
/// See `docs/architecture.md` ("Components").
public enum DenKit {
    /// Marketing/semantic version of the core, surfaced in Diagnostics (CC-04).
    public static let version = "0.1.0"

    /// Trivial readiness probe used by the M0-00 harness test to prove the
    /// headless `swift test` inner loop is wired up end-to-end.
    public static func ping() -> String { "den-ok" }
}
