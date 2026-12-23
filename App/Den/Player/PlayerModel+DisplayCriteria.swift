import DenKit
import Foundation

/// Display criteria written at Play (`DisplayCriteriaPreset`): the TV's HDMI switch into Dolby Vision or HDR
/// starts while Den asks for the link and the engine opens the file, instead of after the engine's probe.
///
/// The engine still writes its own criteria after the probe, so a wrong guess (the file is not what the addon
/// said, or a later candidate plays) is overwritten and the engine's criteria win. What this file adds is the
/// other half: until the engine has written, the criteria are Den's, and Den clears them if the load ends
/// first — the engine's `stop()` only resets criteria it wrote itself.
extension PlayerModel {
    func presetDisplayCriteria(for url: URL, index: Int, backend: any PlayerBackend,
                               reuseDelivery: Bool = false) {
        let loadGeneration = generation
        hearthRuntime.displayPresetToken = nil
        if reuseDelivery, hearthDeliveryURLs[url]?.pathExtension.lowercased() == "m3u8" {
            return
        }
        let decision = DisplayCriteriaPreset.decide(metadata: metadata[url],
                                                    cached: !measurementNeedsPreparation.contains(url),
                                                    matchingEnabled: displayPresetter.matchingEnabled)
        telemetryLogger.session.startPhases.criteriaPreset = false
        guard case .preset(let preset) = decision else {
            if case .skip(let reason) = decision {
                log.debug(.player, "display criteria not preset for source \(index): \(reason.rawValue)")
            }
            return
        }
        let presetAt = ContinuousClock.now
        guard let token = displayPresetter.preset(preset) else {
            log.warning(.player, "display criteria not preset for source \(index): no window to write to")
            return
        }
        telemetryLogger.session.startPhases.criteriaPreset = true
        hearthRuntime.displayPresetToken = token
        log.info(.player, "display criteria preset at play: \(preset.summary) (source \(index))")
        let presetter = displayPresetter
        Task {
            await Self.watchPreset(token: token, presetAt: presetAt, backend: backend, presetter: presetter,
                                   loadIsCurrent: { [weak self] in self?.generation == loadGeneration })
        }
    }

    /// Release an active display-criteria preset when preflight delivers an HLS playlist (`.m3u8`),
    /// where `.remoteBypass` reaches `.routed` without overwriting display criteria.
    func clearDisplayCriteriaPresetIfNeeded() {
        guard let token = hearthRuntime.displayPresetToken else { return }
        hearthRuntime.displayPresetToken = nil
        if displayPresetter.release(token) {
            log.info(.player, "display criteria preset cleared: Hearth delivered remote HLS")
        }
    }

    /// Until the backend makes its own criteria decision, or the load ends (a stop, a cancel, another source,
    /// or the player gone), whichever comes first. The first hands the criteria over; the second clears them.
    /// The player may be gone by then, so it logs to the shared log rather than the model's.
    private static func watchPreset(token: Int, presetAt: ContinuousClock.Instant, backend: any PlayerBackend,
                                    presetter: DisplayCriteriaPresetter, loadIsCurrent: () -> Bool) async {
        let log = DenLog.shared
        while true {
            if backend.decidedDisplayCriteria(since: presetAt) {
                presetter.handOver(token)
                log.debug(.player, "display criteria preset handed to the engine after "
                          + "\(Perf.milliseconds(presetAt.duration(to: .now)))ms")
                return
            }
            guard loadIsCurrent() else {
                if presetter.release(token) {
                    log.info(.player, "display criteria preset cleared: the load ended before the engine wrote its own")
                }
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}
