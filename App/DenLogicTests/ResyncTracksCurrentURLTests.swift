import AetherEngine
import DenKit
import Foundation
import Testing
@testable import Den

/// The resync race the owner actually hits: "Re-sync with audio" used to route the engine directly
/// from `PlayerView`, bypassing the controller's `currentSidecarURL` bookkeeping — so if cues went
/// empty again after a successful resync to file B, `reloadCurrentSidecar` would reload the
/// PRE-resync URL (computed fresh from `sub.url`), silently undoing the resync. `onResync` now hands
/// the controller a completion closure; `applyResyncedSidecar` is what that completion calls, and it
/// is the only thing that may update `currentSidecarURL` outside `applySidecar` itself.
@MainActor
@Suite("Resync updates the tracked sidecar URL (no stale same-file reload)")
struct ResyncTracksCurrentURLTests {
    private func sub(_ id: String = "os-3444233") -> PlayerHost.ExternalSub {
        PlayerHost.ExternalSub(id: id, language: "en",
                               url: URL(string: "https://subs.example/subtitle/3444233.srt")!)
    }

    @Test("a restored resync starts at its measured timing baseline")
    func test_restoredResyncShowsItsBaseline() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        let restored = PlayerHost.ExternalSub(
            id: "os-3444233", language: "en",
            url: URL(string: "https://subs.example/subtitle/3444233.srt?resync=fresh&resync_key=abc")!,
            resyncedOffset: -5.88
        )

        host.beginSidecarSelection(restored, candidates: [restored])

        #expect(host.currentSidecarURL == restored.url)
        #expect(host.subtitleTimingOffset == -5.88)
        host.adjustSubtitleDelay(by: 0.5)
        #expect(host.subtitleTimingOffset == -5.38)
        host.resetSubtitleDelay()
        #expect(host.subtitleTimingOffset == -5.88)
    }

    /// Resync to URL B, then simulate cues going empty again (any engine-internal reload) — the
    /// same-file reload must target B, not the pre-resync URL `sub.url` would recompute to.
    @Test("a same-file reload after a successful resync targets the RESYNCED URL, not the pre-resync one")
    func test_reloadAfterResyncTargetsTheResyncedURL() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        let picked = sub()
        host.beginSidecarSelection(picked, candidates: [picked])
        host.subtitleTrace.sequence = 91
        host.subtitleTrace.seen = ["old"]
        #expect(host.currentSidecarURL == picked.url, "the plain pick is the tracked URL before any resync")
        host.subtitleDelay = -5

        let resyncedURL = URL(string: "https://subs.example/subtitle/3444233.srt?resync=abc&sparse=1")!
        host.applyResyncedSidecar(.init(url: resyncedURL, offset: -5.88), for: picked)
        #expect(host.subtitleTrace.sequence == 0 && host.subtitleTrace.seen.isEmpty,
                "the actual resync route must own a fresh diagnostic generation")
        #expect(host.subtitleChoice == .external(picked.id), "resync must not change WHICH track is selected")
        #expect(host.currentSidecarURL == resyncedURL, "resync must update the tracked URL to the resynced one")
        #expect(host.subtitleDelay == 0, "the aligned file must not keep the old file's -5s correction")
        #expect(host.subtitleTimingOffset == -5.88, "the measured correction should remain visible")

        host.adjustSubtitleDelay(by: 0.5)
        #expect(host.subtitleDelay == 0.5, "manual tuning is a residual applied after server alignment")
        #expect(host.subtitleTimingOffset == -5.38, "tuning should continue from the measured baseline")
        host.resetSubtitleDelay()
        #expect(host.subtitleDelay == 0)
        #expect(host.subtitleTimingOffset == -5.88, "Reset should return to the resynced baseline")

        // Cues going empty again (the engine clears them on every reload) is simulated by the viewer
        // already having seen cues for the resynced file, then this episode of emptiness starting —
        // exactly `verifyAutoSidecar`'s own precondition for calling `reloadCurrentSidecar`.
        host.sidecarEverProducedCues = true
        host.subtitleTrace.sequence = 92
        host.subtitleTrace.seen = ["resynced"]
        host.reloadCurrentSidecar(picked)
        #expect(host.subtitleTrace.sequence == 0 && host.subtitleTrace.seen.isEmpty,
                "the actual reload route must own a fresh diagnostic generation")
        #expect(host.currentSidecarURL == resyncedURL,
               "the same-file reload must still be using the resynced URL, not falling back to sub.url")
    }

    /// A resync result that arrives after the viewer has already moved to a DIFFERENT track must not
    /// reroute that new pick — `applyResyncedSidecar` checks `subtitleChoice` before acting.
    @Test("a stale resync result is ignored once the viewer has picked a different track")
    func test_staleResyncResultIsIgnored() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        let trackA = sub("os-A")
        let trackB = sub("os-B")
        // This test exercises the stale-result guard, not sidecar fetching. Seed the later pick directly
        // so the fixture cannot leave real AetherEngine HTTPS fetch/cancellation work behind.
        host.subtitleChoice = .external(trackB.id)
        host.currentSidecarURL = trackB.url
        host.subtitleDelay = -5
        #expect(host.currentSidecarURL == trackB.url)

        // A's resync, started before the switch, finally resolves.
        host.applyResyncedSidecar(.init(
            url: URL(string: "https://subs.example/subtitle/A.srt?resync=late")!, offset: -5.88
        ), for: trackA)
        #expect(host.subtitleChoice == .external("os-B"), "the viewer's later pick must survive")
        #expect(host.currentSidecarURL == trackB.url, "a stale resync for A must not reroute B's URL")
        #expect(host.subtitleDelay == -5, "a stale result must not reset the current track's manual correction")
    }

    @Test("a failed resync keeps the manual correction")
    func test_failedResyncKeepsDelay() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        let picked = sub()
        host.beginSidecarSelection(picked, candidates: [picked])
        host.subtitleDelay = -5

        host.applyResyncedSidecar(nil, for: picked)

        #expect(host.subtitleDelay == -5, "failure leaves the still-active original subtitle unchanged")
        #expect(host.currentSidecarURL == picked.url)
    }

    @Test("dead-sidecar production fallback resets the diagnostic generation")
    func test_deadSidecarFallbackResetsDiagnostics() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        let picked = sub("PRIVATE-SIDECAR-ID")
        host.beginSidecarSelection(picked, candidates: [picked])
        host.subtitleTrace.sequence = 93
        host.subtitleTrace.seen = ["private-old-generation"]

        host.reactToDeadEstablishedSidecar()

        #expect(host.subtitleChoice == .off)
        #expect(host.subtitleTrace.sequence == 0 && host.subtitleTrace.seen.isEmpty)
    }
}
