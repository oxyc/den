import AetherEngine
import DenKit
import Foundation
import Testing
import UIKit
@testable import Den

/// A delay nudge or a resync must never reselect the subtitle track — reported from the sofa as
/// "I adjusted the timing and it went back to the wrong subtitle". `subtitleChoice` only ever
/// changes through `applySidecar`/`engine.selectSubtitleTrack`/`engine.clearSubtitle` (see
/// `PlayerHostController+AutoPick.swift`); neither the delay nudge nor `PlayerView.resyncOutcome`
/// calls any of those. The menu must also keep the SAME presented menu tree: replacing
/// `transportBarCustomMenuItems` from inside an action dismisses it even when that action carries
/// `.keepsMenuPresented`.
@MainActor
@Suite("Subtitle selection survives a delay change")
struct SubtitleSelectionStabilityTests {
    private func sub(_ id: String = "os-3444233") -> PlayerHost.ExternalSub {
        PlayerHost.ExternalSub(id: id, language: "en",
                               url: URL(string: "https://subs.example/subtitle/3444233.srt")!)
    }

    private func action(named title: String, in elements: [UIMenuElement]) -> UIAction? {
        for element in elements {
            if let action = element as? UIAction, action.title == title { return action }
            if let menu = element as? UIMenu, let found = action(named: title, in: menu.children) {
                return found
            }
        }
        return nil
    }

    private func timingMenu(in elements: [UIMenuElement]) -> UIMenu? {
        for element in elements {
            if let menu = element as? UIMenu {
                if menu.children.count == 2,
                   menu.children.allSatisfy({ $0 is UIAction }),
                   (menu.children.last as? UIAction)?.attributes.contains(.keepsMenuPresented) == true {
                    return menu
                }
                if let found = timingMenu(in: menu.children) { return found }
            }
        }
        return nil
    }

    private func press(_ type: UIPress.PressType) -> UIPress {
        let press = StubPress()
        press.stubbedType = type
        return press
    }

    @Test("a filtered active sidecar keeps the built subtitle menu and its Off recovery")
    func test_filteredActiveSidecarKeepsOff() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        let picked = PlayerHost.ExternalSub(
            id: "os-french", language: "fr",
            url: URL(string: "https://subs.example/subtitle/french.srt")!
        )
        var persistedLanguage: String? = "unchanged"
        host.onSubtitleLanguageChange = { persistedLanguage = $0 }
        host.setSubtitleOptions(external: [picked], allowedLanguages: ["en"], maxPerLanguage: 1)
        #expect(host.transportBarCustomMenuItems.compactMap { $0 as? UIMenu }
            .allSatisfy { $0.title != "Subtitles" },
                "an inactive disallowed language remains absent from the menu")

        // This is the production selection path used by automatic sidecar picking. The custom menu is
        // also the software-rendered path's only subtitle control; there is no separate AVKit fallback.
        host.beginSidecarSelection(picked, candidates: [picked])
        let subtitles = try #require(host.transportBarCustomMenuItems
            .compactMap { $0 as? UIMenu }.first { $0.title == "Subtitles" })
        let off = try #require(action(named: "Off", in: subtitles.children))
        let active = try #require(action(named: "French", in: subtitles.children))
        #expect(active.state == .on, "the filtered active sidecar must be named in the actual built menu")
        #expect(off.state == .off)

        off.performWithSender(nil, target: nil)

        #expect(host.subtitleChoice == .off, "Off must clear the selected sidecar")
        #expect(persistedLanguage == nil, "the explicit Off choice must reach preference persistence")
        #expect(host.transportBarCustomMenuItems.compactMap { $0 as? UIMenu }
            .allSatisfy { $0.title != "Subtitles" },
                "after recovery, the inactive filtered inventory may disappear again")
    }

    // MARK: - Pending explicit language (#902)
    // The auto-pick itself needs an engine in `.playing`, which a unit test cannot produce; these pin the
    // two inputs it decides from — whether the lookup is settled, and whether the viewer already decided.

    @Test("an empty lookup result for the current stream settles the inventory; a stale one does not")
    func test_emptyResultForCurrentStreamSettles() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        host.setSubtitleOptions(external: [], allowedLanguages: [], maxPerLanguage: 3)
        #expect(!host.externalInventorySettled, "no lookup result yet: still pending")
        host.setSubtitleOptions(external: [], sourceStream: 2, currentStream: 3,
                                allowedLanguages: [], maxPerLanguage: 3)
        #expect(!host.externalInventorySettled, "a result for the previous release says nothing about this one")
        host.setSubtitleOptions(external: [], sourceStream: 3, currentStream: 3,
                                allowedLanguages: [], maxPerLanguage: 3)
        #expect(host.externalInventorySettled, "an empty result for this stream is the authoritative end")
    }

    @Test("a skipped lookup is settled from the start")
    func test_skippedLookupIsSettled() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        host.setSubtitleOptions(external: [], lookupSkipped: true, allowedLanguages: [], maxPerLanguage: 3)
        #expect(host.externalInventorySettled)
    }

    @Test("a source switch retires the pending decision")
    func test_sourceSwitchResetsSettledAndLatch() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        host.setSubtitleOptions(external: [], sourceStream: 0, currentStream: 0,
                                allowedLanguages: [], maxPerLanguage: 3)
        host.didAutoPickSubtitle = true
        host.setStreams([.init(id: 0, label: "a"), .init(id: 1, label: "b")], current: 1)
        #expect(!host.externalInventorySettled)
        #expect(!host.didAutoPickSubtitle)
    }

    @Test("a manual subtitle choice latches the auto-pick so a late addon result cannot override it")
    func test_manualChoiceLatchesAutoPick() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        host.setSubtitleOptions(external: [sub()], allowedLanguages: [], maxPerLanguage: 3)
        #expect(!host.didAutoPickSubtitle)
        let subtitles = try #require(host.transportBarCustomMenuItems
            .compactMap { $0 as? UIMenu }.first { $0.title == "Subtitles" })
        let off = try #require(action(named: "Off", in: subtitles.children))
        off.performWithSender(nil, target: nil)
        #expect(host.didAutoPickSubtitle)
        #expect(host.subtitleChoice == .off)
    }

    private final class StubPress: UIPress {
        var stubbedType: UIPress.PressType = .select
        override var type: UIPress.PressType { stubbedType }
    }

    @Test("nudging or resetting the subtitle delay never reselects the track")
    func test_delayChangeKeepsSelectedTrack() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        let picked = sub()
        host.setSubtitleOptions(external: [picked], allowedLanguages: [], maxPerLanguage: 3)
        host.beginSidecarSelection(picked, candidates: [picked])
        #expect(host.subtitleChoice == .external("os-3444233"))

        let presentedRoot = try #require(host.transportBarCustomMenuItems.first)
        let subtitles = try #require(host.transportBarCustomMenuItems
            .compactMap { $0 as? UIMenu }.first { $0.title == "Subtitles" })
        let timing = try #require(subtitles.children.compactMap { $0 as? UIMenu }
            .first { $0.title.hasPrefix("Subtitle timing") })
        #expect(timing.options.contains(.displayInline),
                "timing actions should be expanded directly in the first subtitle menu")
        #expect(timing.children.compactMap { ($0 as? UIAction)?.title }
            == ["Adjust subtitle timing", "Reset timing"])
        host.adjustSubtitleDelay(by: 0.5)

        #expect(host.subtitleDelay == 0.5)
        #expect(host.transportBarCustomMenuItems.first === presentedRoot,
               "a nudge must not replace and dismiss the currently presented menu tree")
        #expect(host.subtitleChoice == .external("os-3444233"),
               "delay \(host.subtitleDelay) reselected the track")

        let reset = try #require(action(named: "Reset timing", in: host.transportBarCustomMenuItems))
        #expect(reset.attributes.contains(.keepsMenuPresented))
        host.resetSubtitleDelay()
        #expect(host.subtitleDelay == 0)
        #expect(host.transportBarCustomMenuItems.first === presentedRoot,
               "Reset must keep the same presented menu tree too")
        #expect(host.subtitleChoice == .external("os-3444233"), "Reset reselected the track")
    }

    @Test("temporary timing mode keeps accepting remote nudges until dismissed")
    func test_subtitleTimingMode() throws {
        // The offset is formatted for the host's locale; pinned so the simulator's region can't decide "-5.0s".
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        locale: Locale(identifier: "en_US"),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        let picked = sub()
        host.setSubtitleOptions(external: [picked], allowedLanguages: [], maxPerLanguage: 3)
        host.beginSidecarSelection(picked, candidates: [picked])

        _ = try #require(action(named: "Adjust subtitle timing", in: host.transportBarCustomMenuItems))
        #expect(PlayerHostController.subtitleTimingDelta(for: .leftArrow) == -0.5)
        #expect(PlayerHostController.subtitleTimingDelta(for: .rightArrow) == 0.5)
        #expect(!PlayerHostController.subtitleTimingAllowsFocusUpdate(for: .left))
        #expect(!PlayerHostController.subtitleTimingAllowsFocusUpdate(for: .right))
        #expect(PlayerHostController.subtitleTimingAllowsFocusUpdate(for: .up))

        let timingBridge = SubtitleTimingBridge()
        timingBridge.controller = host
        host.beginSubtitleTimingAdjustment()
        let repeatedLeft = press(.leftArrow)
        let unrelatedUp = press(.upArrow)
        #expect(host.handleSubtitleTimingPressesChanged([repeatedLeft]).isEmpty,
                "an HDMI-CEC repeat must not reach AVKit and rewind the video")
        #expect(host.handleSubtitleTimingPressesChanged([unrelatedUp]) == [unrelatedUp],
                "timing mode must leave unrelated remote events alone")
        for _ in 0..<10 { host.adjustSubtitleDelay(by: -0.5) }
        #expect(host.subtitleDelay == -5)
        #expect(host.subtitleTimingState.valueLabel.text == "-5.0s")
        #expect(host.subtitleTimingState.panel.superview === host.view)
        #expect(!host.subtitleTimingState.panel.isHidden)
        #expect(host.subtitleChoice == .external("os-3444233"))

        #expect(timingBridge.dismissIfActive(),
                "an HDMI-CEC Back command must close the timing panel through SwiftUI")
        #expect(host.subtitleTimingState.panel.isHidden)
        #expect(host.handleSubtitleTimingPressesChanged([repeatedLeft]) == [repeatedLeft],
                "left/right return to the player after timing mode closes")
        #expect(!timingBridge.dismissIfActive(), "the next Back command should be left for the player")

        let subviewCount = host.subtitleTimingState.panel.subviews.count
        host.beginSubtitleTimingAdjustment()
        #expect(host.subtitleTimingState.panel.subviews.count == subviewCount,
                "reopening timing mode must reuse its glass panel rather than stacking another one")
    }

    @Test("tvOS timing HUD follows profile locale while open and after reopening")
    func test_subtitleTimingProfileLocaleReplacement() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        locale: Locale(identifier: "en_US"),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        host.beginSubtitleTimingAdjustment()

        #expect(host.subtitleTimingState.titleLabel.text == "SUBTITLE TIMING")
        #expect(host.subtitleTimingState.earlierLabel.text == "Earlier")
        #expect(host.subtitleTimingState.laterLabel.text == "Later")
        #expect(host.subtitleTimingState.instructionsLabel.text
            == "0.5 second steps · Select or Menu to finish")
        #expect(host.subtitleTimingState.valueLabel.text == "+0.0s")
        #expect(host.subtitleTimingState.valueLabel.accessibilityLabel == "Subtitle timing")
        #expect(host.subtitleTimingState.valueLabel.accessibilityValue == "+0.0 seconds")

        host.setLocale(Locale(identifier: "es_ES"))
        #expect(host.subtitleTimingState.titleLabel.text == "SINCRONIZACIÓN DE SUBTÍTULOS")
        #expect(host.subtitleTimingState.earlierLabel.text == "Anterior")
        #expect(host.subtitleTimingState.laterLabel.text == "Más tarde")
        #expect(host.subtitleTimingState.instructionsLabel.text
            == "Pasos de 0,5 segundos · Pulsa Seleccionar o Menú para terminar")
        #expect(host.subtitleTimingState.valueLabel.text == "+0,0s")
        #expect(host.subtitleTimingState.valueLabel.accessibilityLabel == "Sincronización de subtítulos")
        #expect(host.subtitleTimingState.valueLabel.accessibilityValue == "+0,0 segundos")
        host.adjustSubtitleDelay(by: 0.5)
        #expect(host.subtitleTimingState.valueLabel.accessibilityValue == "+0,5 segundos",
                "an open HUD must not keep publishing the previous profile's English value")

        host.finishSubtitleTimingAdjustment()
        host.setLocale(Locale(identifier: "sv_SE"))
        host.beginSubtitleTimingAdjustment()
        #expect(host.subtitleTimingState.titleLabel.text == "UNDERTEXTSYNKRONISERING")
        #expect(host.subtitleTimingState.earlierLabel.text == "Tidigare")
        #expect(host.subtitleTimingState.laterLabel.text == "Senare")
        #expect(host.subtitleTimingState.instructionsLabel.text
            == "Steg om 0,5 sekunder · Tryck på Välj eller Meny för att avsluta")
        #expect(host.subtitleTimingState.valueLabel.text == "+0,5s")
        #expect(host.subtitleTimingState.valueLabel.accessibilityLabel == "Undertextsynkronisering")
        #expect(host.subtitleTimingState.valueLabel.accessibilityValue == "+0,5 sekunder",
                "the reused HUD must reopen with the active profile locale")
    }

    @Test("tvOS subtitle-delay menu rebuilds for the live profile locale")
    func test_subtitleDelayMenuProfileLocaleReplacement() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        locale: Locale(identifier: "en_US"),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        let picked = sub()
        host.setSubtitleOptions(external: [picked], allowedLanguages: [], maxPerLanguage: 3)
        host.beginSidecarSelection(picked, candidates: [picked])

        let englishRoot = try #require(host.transportBarCustomMenuItems.first)
        let english = try #require(timingMenu(in: host.transportBarCustomMenuItems))
        #expect(english.title == "Subtitle timing · +0.0s")
        #expect(english.children.compactMap { ($0 as? UIAction)?.title }
            == ["Adjust subtitle timing", "Reset timing"])

        host.setLocale(Locale(identifier: "es_ES"))
        let spanishRoot = try #require(host.transportBarCustomMenuItems.first)
        #expect(spanishRoot !== englishRoot, "a profile-locale change must invalidate the immutable menu snapshot")
        let spanish = try #require(timingMenu(in: host.transportBarCustomMenuItems))
        #expect(spanish.title == "Sincronización de subtítulos · +0,0s")
        #expect(spanish.children.compactMap { ($0 as? UIAction)?.title }
            == ["Ajustar sincronización de subtítulos", "Restablecer sincronización"])

        host.adjustSubtitleDelay(by: 0.5)
        #expect(host.transportBarCustomMenuItems.first === spanishRoot,
                "a timing nudge must keep the currently presented menu tree")
        host.setLocale(Locale(identifier: "sv_SE"))
        let swedish = try #require(timingMenu(in: host.transportBarCustomMenuItems))
        #expect(swedish.title == "Undertextsynkronisering · +0,5s")
        #expect(swedish.children.compactMap { ($0 as? UIAction)?.title }
            == ["Justera undertextsynkronisering", "Återställ synkronisering"])
        #expect(host.subtitleChoice == .external("os-3444233"),
                "menu localization must not replace the selected subtitle")
    }

    /// `PlayerView.resyncOutcome` is a pure function with no reference to the controller at all, so a
    /// success can only ever hand back a URL to route — it cannot itself touch `subtitleChoice`. This
    /// pins that shape: whichever file the resync was asked to align, the outcome still names it.
    @Test("a synced resync outcome still names the file it was asked to resync")
    func test_resyncOutcomeNamesTheSameFile() async {
        struct OKHTTP: HTTPClient {
            func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let picked = sub()
        let outcome = await PlayerView.resyncOutcome(for: picked, against: URL(string: "https://scout.example/p/x")!,
                                                      http: OKHTTP())
        guard case .synced(let url, _, _) = outcome else { Issue.record("expected .synced"); return }
        #expect(url.path.contains("3444233"), "the resynced URL must still be the SAME file the viewer selected")
    }
}

/// The real trigger behind "I adjusted something and the subtitle reverted to the first/auto-picked
/// choice": AetherEngine clears `subtitleCues` (and sets `isLoadingSubtitles`) on EVERY reload of the
/// active sidecar — a health-triggered A/V auto-resync, the manual "Re-sync audio & video", an
/// audio-track switch, a disc reopen — not only when a pick never produced a cue in the first place.
/// The OLD `verifyAutoSidecar` read any empty-cues episode the same way: six seconds of silence meant
/// "this pick failed", so it re-ran the RANKED candidate list from the top — reselecting whichever
/// candidate sorts first, exactly the reported symptom, even though the viewer's chosen track (track
/// B, say) was never actually bad, just reloading. `PlayerHostController.sidecarVerifyAction` is the
/// decision `verifyAutoSidecar` now drives from, pulled out specifically so this distinction — an
/// ALREADY-WORKING pick going quiet vs. one that never worked — is provable without a live engine or
/// a real network fetch.
@MainActor
@Suite("Sidecar verify decision (VX-16)")
struct SidecarVerifyActionTests {
    private typealias Inputs = PlayerHostController.SidecarVerifyInputs
    private let now = Date()
    private let delay: TimeInterval = 6

    /// Defaults to "an established pick, well past the grace window, with siblings available" — each
    /// test overrides only the one or two fields it's actually exercising.
    private func inputs(cuesEmpty: Bool = true, isLoadingSubtitles: Bool = false, pastGrace: Bool = true,
                        armed: Bool = true, everProducedCues: Bool = true, reloadAttempted: Bool = false,
                        hasStrictFallback: Bool = true, hasSparseFallback: Bool = true) -> Inputs {
        Inputs(cuesEmpty: cuesEmpty, isLoadingSubtitles: isLoadingSubtitles,
              appliedAt: armed ? now.addingTimeInterval(pastGrace ? -delay - 1 : -1) : nil, now: now,
              verifyDelay: delay, everProducedCues: everProducedCues, reloadAttempted: reloadAttempted,
              hasStrictFallback: hasStrictFallback, hasSparseFallback: hasSparseFallback)
    }

    /// The exact regression: track B was already showing cues, then went quiet (any engine reload —
    /// a health auto-resync, "Re-sync audio & video", an audio-track switch, a disc reopen). The fix
    /// is `reloadSameFile`; the bug this guards against is re-running the ranked list
    /// (`tryNextFallback`), which is what every candidate ranked ABOVE B would be re-tried as —
    /// `hasStrictFallback`/`hasSparseFallback` are both true here (siblings exist) and must be
    /// ignored, which is exactly what distinguishes this from the never-established case below.
    @Test("an established pick going quiet reloads the SAME file, never the ranked list")
    func test_establishedPickReloadsItself() {
        #expect(PlayerHostController.sidecarVerifyAction(inputs()) == .reloadSameFile)
    }

    @Test("an established pick whose own reload also failed gives up, rather than looping forever")
    func test_establishedPickSecondFailureGivesUp() {
        #expect(PlayerHostController.sidecarVerifyAction(inputs(reloadAttempted: true)) == .giveUp)
    }

    @Test("a pick that never produced a cue still runs the ranked fallback chain, strict then sparse")
    func test_neverEstablishedRunsTheRankedChain() {
        #expect(PlayerHostController.sidecarVerifyAction(inputs(everProducedCues: false)) == .tryNextFallback)
        #expect(PlayerHostController.sidecarVerifyAction(
            inputs(everProducedCues: false, hasStrictFallback: false)) == .trySparseFallback)
        #expect(PlayerHostController.sidecarVerifyAction(
            inputs(everProducedCues: false, hasStrictFallback: false, hasSparseFallback: false)) == .giveUp)
    }

    @Test("cues present means nothing to react to, regardless of every other input")
    func test_cuesPresentAlwaysLatches() {
        #expect(PlayerHostController.sidecarVerifyAction(
            inputs(cuesEmpty: false, isLoadingSubtitles: true, everProducedCues: false,
                  reloadAttempted: true)) == .latchEstablished)
    }

    @Test("mid-fetch, or inside the grace window, waits — for both an established and a fresh pick")
    func test_waitsDuringTheGraceWindow() {
        #expect(PlayerHostController.sidecarVerifyAction(inputs(isLoadingSubtitles: true)) == .wait,
               "still decoding — not a verdict yet, even past the raw time delta")
        #expect(PlayerHostController.sidecarVerifyAction(inputs(pastGrace: false)) == .wait)
        #expect(PlayerHostController.sidecarVerifyAction(inputs(armed: false)) == .wait,
               "no window armed yet — never act on the very first empty tick")
    }
}
